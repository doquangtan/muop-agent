//! Hẹn giờ gửi tin nhắn vào một conversation.
//!
//! Lịch lưu trong bảng `scheduled_sends`, nên còn sau khi server khởi động lại (`resume_all`).
//! Mỗi lịch có một task nền ngủ tới `run_at`, rồi "nhận" lịch bằng `store::delete_scheduled_send`:
//! hủy và gửi tranh nhau trên cùng một dòng DB, bên nào xóa được trước thì thắng.
//! Nếu conversation đang có lượt chạy, lịch chờ và thử lại sau `BUSY_RECHECK` (không gửi chồng lượt).
//! Mọi thay đổi phát `schedule:update`; kết quả lúc gửi phát `schedule:result`.

use crate::chat::AppState;
use crate::infra::store;
use crate::models::{ChatSendRequest, ScheduleSendRequest, ScheduledSendDto};
use chrono::{DateTime, Duration as ChronoDuration, Utc};
use serde_json::json;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

/// Tối đa 7 ngày sau khi hẹn
pub const MAX_DELAY_SECS: i64 = 7 * 24 * 3600;
/// Giới hạn độ dài nội dung hẹn giờ (khớp với nội dung gửi lại)
pub const PROMPT_MAX_CHARS: usize = 8000;
/// Khoảng thử lại khi conversation đang có lượt chạy
const BUSY_RECHECK: Duration = Duration::from_secs(10);

static NEXT_SEQ: AtomicU64 = AtomicU64::new(1);

/// Kiểm tra yêu cầu và trả về thông báo lỗi tiếng Việt. Thời điểm gửi chưa được tính ở đây.
pub fn validate(req: &ScheduleSendRequest) -> Result<(), String> {
    if req.conversation_id.trim().is_empty() {
        return Err("Chọn conversation trước khi hẹn giờ gửi".to_string());
    }
    if req.prompt.trim().is_empty() {
        return Err("Nội dung hẹn giờ đang trống".to_string());
    }
    if req.prompt.trim().chars().count() > PROMPT_MAX_CHARS {
        return Err(format!("Nội dung hẹn giờ tối đa {PROMPT_MAX_CHARS} ký tự"));
    }
    if !(1..=MAX_DELAY_SECS).contains(&req.delay_seconds) {
        return Err("Thời gian hẹn phải từ 1 giây đến 7 ngày".to_string());
    }
    Ok(())
}

fn new_id(now: DateTime<Utc>) -> String {
    let seq = NEXT_SEQ.fetch_add(1, Ordering::SeqCst);
    format!(
        "sched-{}-{seq}",
        now.timestamp_nanos_opt().unwrap_or_default()
    )
}

/// Đặt lịch gửi. Trả về lịch đã lưu; lỗi là thông báo tiếng Việt cho người dùng.
pub fn schedule(state: &AppState, req: ScheduleSendRequest) -> Result<ScheduledSendDto, String> {
    validate(&req)?;
    let now = Utc::now();
    let run_at = now + ChronoDuration::seconds(req.delay_seconds);
    let dto = ScheduledSendDto {
        id: new_id(now),
        conversation_id: req.conversation_id.trim().to_string(),
        project_path: req.project_path.trim().to_string(),
        model: req.model.trim().to_string(),
        agent_name: req.agent_name.trim().to_string(),
        prompt: req.prompt.trim().to_string(),
        run_at: run_at.to_rfc3339(),
        created_at: now.to_rfc3339(),
    };
    if !store::insert_scheduled_send(&dto) {
        return Err("Không lưu được lịch hẹn giờ".to_string());
    }
    spawn_wait(state.clone(), dto.id.clone(), run_at);
    emit_update(state, &dto.conversation_id);
    Ok(dto)
}

/// Hủy lịch đã hẹn. `false` nếu lịch không còn (đã gửi hoặc đã hủy).
pub fn cancel(state: &AppState, id: &str) -> bool {
    let Some(dto) = store::get_scheduled_send(id.trim()) else {
        return false;
    };
    let removed = store::delete_scheduled_send(id.trim());
    if removed {
        emit_update(state, &dto.conversation_id);
    }
    removed
}

/// Nạp lại các lịch còn chờ khi server khởi động. Lịch đã quá giờ thì gửi ngay.
pub fn resume_all(state: &AppState) {
    for dto in store::list_scheduled_sends() {
        let run_at = DateTime::parse_from_rfc3339(&dto.run_at)
            .map(|t| t.with_timezone(&Utc))
            .unwrap_or_else(|_| Utc::now());
        spawn_wait(state.clone(), dto.id.clone(), run_at);
    }
}

fn spawn_wait(state: AppState, id: String, run_at: DateTime<Utc>) {
    tokio::spawn(async move {
        wait_and_fire(state, id, run_at).await;
    });
}

async fn wait_and_fire(state: AppState, id: String, run_at: DateTime<Utc>) {
    let wait = (run_at - Utc::now()).to_std().unwrap_or_default();
    if !wait.is_zero() {
        tokio::time::sleep(wait).await;
    }
    loop {
        // Đã hủy thì không còn dòng: dừng
        let Some(dto) = store::get_scheduled_send(&id) else {
            return;
        };
        if turn_running(&state, &dto.conversation_id) {
            tokio::time::sleep(BUSY_RECHECK).await;
            continue;
        }
        // Nhận lịch: nếu hủy đã xóa dòng trước thì không gửi
        if !store::delete_scheduled_send(&id) {
            return;
        }
        fire(state, dto).await;
        return;
    }
}

fn turn_running(state: &AppState, conversation_id: &str) -> bool {
    state
        .active_streams
        .lock()
        .ok()
        // Chỉ còn tác vụ nền (dev server...) thì vẫn gửi được: tin xếp hàng thay vì chờ mãi
        .and_then(|map| {
            map.get(conversation_id)
                .map(|s| s.is_running && s.active_step_type != "background_wait")
        })
        .unwrap_or(false)
}

async fn fire(state: AppState, dto: ScheduledSendDto) {
    emit_update(&state, &dto.conversation_id);
    let req = ChatSendRequest {
        prompt: dto.prompt.clone(),
        project_path: dto.project_path.clone(),
        conversation_id: dto.conversation_id.clone(),
        agent_name: dto.agent_name.clone(),
        model: dto.model.clone(),
        images: Vec::new(),
        remote_project: None,
        client_message_id: None,
        pm_mode: false,
        agy_account_id: None,
    };
    let res = super::handoff::send_routed(state.clone(), req).await;
    state.broadcast_session_update(&res.conversation_id);
    state.emit_to_conversation(
        &dto.conversation_id,
        "schedule:result",
        json!({
            "id": dto.id,
            "conversationId": dto.conversation_id,
            "ok": res.ok,
            "error": res.error,
        }),
    );
}

/// Danh sách lịch còn chờ, dùng cho `schedule:update`
pub fn list() -> Vec<ScheduledSendDto> {
    store::list_scheduled_sends()
}

fn emit_update(state: &AppState, cid: &str) {
    state.emit_interaction_update(cid, "schedule:update", list);
}

#[cfg(test)]
mod tests {
    use super::*;

    fn valid() -> ScheduleSendRequest {
        ScheduleSendRequest {
            conversation_id: "conv-1".into(),
            project_path: "/tmp".into(),
            model: String::new(),
            agent_name: String::new(),
            prompt: "làm tiếp".into(),
            delay_seconds: 60,
        }
    }

    #[test]
    fn validate_accepts_a_normal_request() {
        assert!(validate(&valid()).is_ok());
    }

    #[test]
    fn validate_rejects_bad_fields() {
        let no_conv = ScheduleSendRequest {
            conversation_id: "  ".into(),
            ..valid()
        };
        assert!(validate(&no_conv).is_err());

        let empty = ScheduleSendRequest {
            prompt: "   ".into(),
            ..valid()
        };
        assert!(validate(&empty).is_err());

        let zero = ScheduleSendRequest {
            delay_seconds: 0,
            ..valid()
        };
        assert!(validate(&zero).is_err());

        let too_far = ScheduleSendRequest {
            delay_seconds: MAX_DELAY_SECS + 1,
            ..valid()
        };
        assert!(validate(&too_far).is_err());

        let long = ScheduleSendRequest {
            prompt: "x".repeat(PROMPT_MAX_CHARS + 1),
            ..valid()
        };
        assert!(validate(&long).is_err());
    }

    #[test]
    fn ids_are_unique() {
        let now = Utc::now();
        assert_ne!(new_id(now), new_id(now));
    }
}
