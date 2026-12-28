//! Xóa conversation và project khỏi muop.
//!
//! Chỉ ẩn trong SQLite của muop (`hidden_conversations`, `hidden_projects`). Transcript gốc của
//! agy/Claude và thư mục project trên đĩa KHÔNG bị xóa, nên thao tác có thể hoàn tác bằng cách
//! xóa dòng trong bảng ẩn. Không xóa đĩa vì không hoàn tác được.

use crate::chat::{retry, schedule, AppState};
use crate::infra::store::{self, HiddenConversationInfo};
use crate::models::{ChatTurnStreamState, ConversationSession};
use crate::scanner;
use axum::{
    extract::State,
    http::StatusCode,
    response::{IntoResponse, Response},
    Json,
};
use serde::Deserialize;
use serde_json::json;
use std::collections::{HashMap, HashSet};

/// Số ngày không tương tác mặc định để coi conversation là cũ (1 tháng ≈ 30 ngày).
pub const DEFAULT_CLEAN_OLDER_THAN_DAYS: i64 = 30;
const MAX_CLEAN_OLDER_THAN_DAYS: i64 = 3650;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeleteConversationRequest {
    pub conversation_id: String,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct CleanOldConversationsRequest {
    /// Số ngày không tương tác tối thiểu trước khi chuyển vào Thùng rác (mặc định 30).
    pub older_than_days: Option<i64>,
    /// Chỉ đếm số conversation sẽ dọn, không ẩn thật.
    #[serde(default)]
    pub dry_run: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeleteProjectRequest {
    pub name: String,
}

fn fail(status: StatusCode, msg: &str) -> Response {
    (status, Json(json!({ "ok": false, "error": msg }))).into_response()
}

/// Conversation có lượt đang chạy (stream đang chạy hoặc tiến trình còn ghi trong `running_turns`)
pub(crate) fn is_turn_running(streams: &HashMap<String, ChatTurnStreamState>, cid: &str) -> bool {
    streams
        .values()
        .any(|s| s.is_running && s.conversation_id == cid)
        || store::list_running_turns()
            .iter()
            .any(|r| r.conversation_id == cid)
}

/// Hủy lịch gửi tin và lịch gửi lại còn chờ của conversation, để không tự tạo lại nó sau khi xóa
pub(crate) fn drop_pending_work(state: &AppState, cid: &str) {
    let _ = retry::cancel(state, cid);
    for s in schedule::list()
        .into_iter()
        .filter(|s| s.conversation_id == cid)
    {
        let _ = schedule::cancel(state, &s.id);
    }
}

/// Lưu metadata lúc ẩn: ưu tiên đọc đúng gốc tài khoản sandbox (nếu có liên kết).
/// Khi file transcript không còn trên đĩa nhưng vẫn còn liên kết tài khoản, giữ `source` để thùng rác và purge nhận đúng provider.
fn hidden_info_for_conversation(
    cid: &str,
    streams: &HashMap<String, ChatTurnStreamState>,
) -> HiddenConversationInfo {
    if let Some(found) = scanner::get_single_session_with_account(cid, streams) {
        return HiddenConversationInfo {
            title: found.session.title,
            project_name: found.session.project_name,
            project_path: found.session.project_path,
            source: found.session.source,
        };
    }
    let source = store::get_conversation_cli_account(cid)
        .map(|r| r.provider)
        .or_else(|| store::get_conversation_agy_account(cid).map(|_| "agy".to_string()))
        .unwrap_or_default();
    HiddenConversationInfo {
        source,
        ..Default::default()
    }
}

/// `POST /api/conversation/delete` `{conversationId}`
pub async fn handle_conversation_delete(
    State(state): State<AppState>,
    Json(req): Json<DeleteConversationRequest>,
) -> Response {
    let cid = req.conversation_id.trim().to_string();
    if cid.is_empty() {
        return fail(StatusCode::BAD_REQUEST, "Thiếu conversationId");
    }
    let st = state.clone();
    let outcome = tokio::task::spawn_blocking(move || {
        let streams = st
            .active_streams
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        // Cả chuỗi (root và mọi thành viên bàn giao) bị xóa cùng nhau: thành viên không được ẩn
        // riêng lẻ, nếu không chúng biến mất khỏi danh sách mà vẫn nằm ngoài thùng rác.
        let members = crate::chat::thread::chain_conversation_ids(&cid);
        if members.iter().any(|m| is_turn_running(&streams, m)) {
            return Err((
                StatusCode::CONFLICT,
                "Conversation đang có lượt chạy. Hãy dừng lượt trước khi xóa.",
            ));
        }
        for m in &members {
            drop_pending_work(&st, m);
            crate::delegation::on_parent_deleted(&st, m, false);
        }
        for m in &members {
            // Lưu metadata lúc ẩn để thùng rác hiển thị được sau này (không gỡ liên kết tài khoản khi xóa mềm)
            let info = hidden_info_for_conversation(m, &streams);
            if !store::hide_conversation(m, &info) {
                return Err((
                    StatusCode::INTERNAL_SERVER_ERROR,
                    "Không ghi được vào cơ sở dữ liệu",
                ));
            }
        }
        st.broadcast_lists_after_change();
        Ok(())
    })
    .await
    .unwrap_or(Err((StatusCode::INTERNAL_SERVER_ERROR, "Lỗi nội bộ")));

    match outcome {
        Ok(()) => (
            StatusCode::OK,
            Json(json!({ "ok": true, "message": "Đã xóa conversation" })),
        )
            .into_response(),
        Err((status, msg)) => fail(status, msg),
    }
}

/// `POST /api/project/delete` `{name}`: ẩn project và mọi conversation thuộc project đó.
/// Thư mục project trên đĩa không bị xóa.
pub async fn handle_project_delete(
    State(state): State<AppState>,
    Json(req): Json<DeleteProjectRequest>,
) -> Response {
    let name = req.name.trim().to_string();
    if name.is_empty() || name == "." || name == ".." || name.contains('/') || name.contains('\\') {
        return fail(StatusCode::BAD_REQUEST, "Tên project không hợp lệ");
    }
    let st = state.clone();
    let outcome = tokio::task::spawn_blocking(move || {
        let streams = st
            .active_streams
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        let sessions = scanner::scan_all_sessions(&streams, None, 500);
        let in_project: Vec<&ConversationSession> =
            sessions.iter().filter(|s| s.project_name == name).collect();
        let on_disk = crate::setup::workspace_root()
            .map(|root| root.join(&name).is_dir())
            .unwrap_or(false);
        if in_project.is_empty() && !on_disk {
            return Err((StatusCode::NOT_FOUND, "Không tìm thấy project"));
        }
        if in_project
            .iter()
            .any(|s| s.status == "running" || is_turn_running(&streams, &s.id))
        {
            return Err((
                StatusCode::CONFLICT,
                "Project đang có lượt chạy. Hãy dừng lượt trước khi xóa.",
            ));
        }
        for s in &in_project {
            drop_pending_work(&st, &s.id);
        }
        let project_path = in_project
            .first()
            .map(|s| s.project_path.clone())
            .or_else(|| {
                crate::setup::workspace_root().map(|r| r.join(&name).to_string_lossy().to_string())
            })
            .unwrap_or_default();
        if !store::hide_project(&name, &project_path, in_project.len() as i64) {
            return Err((
                StatusCode::INTERNAL_SERVER_ERROR,
                "Không ghi được vào cơ sở dữ liệu",
            ));
        }
        st.broadcast_lists_after_change();
        Ok(())
    })
    .await
    .unwrap_or(Err((StatusCode::INTERNAL_SERVER_ERROR, "Lỗi nội bộ")));

    match outcome {
        Ok(()) => (
            StatusCode::OK,
            Json(json!({ "ok": true, "message": "Đã xóa project" })),
        )
            .into_response(),
        Err((status, msg)) => fail(status, msg),
    }
}

/// Lọc các conversation quá `older_than_days` ngày không tương tác, không ghim, không đang chạy
/// và không có lịch gửi đang chờ.
fn select_stale_conversations<'a>(
    sessions: &'a [ConversationSession],
    pinned_ids: &HashSet<String>,
    scheduled_ids: &HashSet<String>,
    now: chrono::DateTime<chrono::Utc>,
    older_than_days: i64,
    is_running: impl Fn(&str) -> bool,
    chain_members: impl Fn(&str) -> Vec<String>,
) -> Vec<&'a ConversationSession> {
    let cutoff = now - chrono::Duration::days(older_than_days);
    sessions
        .iter()
        .filter(|s| {
            if s.status == "running" {
                return false;
            }
            let Ok(updated_at) = chrono::DateTime::parse_from_rfc3339(&s.updated_at) else {
                return false;
            };
            if updated_at.with_timezone(&chrono::Utc) >= cutoff {
                return false;
            }
            let members = chain_members(&s.id);
            if pinned_ids.contains(&s.id) || members.iter().any(|m| pinned_ids.contains(m)) {
                return false;
            }
            if scheduled_ids.contains(&s.id) || members.iter().any(|m| scheduled_ids.contains(m)) {
                return false;
            }
            if is_running(&s.id) || members.iter().any(|m| is_running(m)) {
                return false;
            }
            true
        })
        .collect()
}

/// `POST /api/conversation/clean` `{olderThanDays?, dryRun?}`:
/// Chuyển các conversation quá 1 tháng (mặc định 30 ngày) không tương tác và không ghim vào Thùng rác.
/// Không xóa file gốc trên đĩa; có thể khôi phục trong Thùng rác.
pub async fn handle_conversation_clean(
    State(state): State<AppState>,
    req: Option<Json<CleanOldConversationsRequest>>,
) -> Response {
    let req = req.map(|Json(r)| r).unwrap_or_default();
    let days = req.older_than_days.unwrap_or(DEFAULT_CLEAN_OLDER_THAN_DAYS);
    if !(1..=MAX_CLEAN_OLDER_THAN_DAYS).contains(&days) {
        return fail(
            StatusCode::BAD_REQUEST,
            "Số ngày không hợp lệ (cần từ 1 đến 3650)",
        );
    }
    let dry_run = req.dry_run;
    let st = state.clone();
    let outcome = tokio::task::spawn_blocking(move || {
        let streams = st
            .active_streams
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        let sessions = scanner::scan_all_sessions(&streams, None, 5000);
        let pinned_ids = store::pinned_conversation_ids();
        let scheduled_ids: HashSet<String> = schedule::list()
            .into_iter()
            .map(|s| s.conversation_id)
            .collect();
        let now = chrono::Utc::now();
        let stale = select_stale_conversations(
            &sessions,
            &pinned_ids,
            &scheduled_ids,
            now,
            days,
            |cid| is_turn_running(&streams, cid),
            crate::chat::thread::chain_conversation_ids,
        );

        let cleaned_ids: Vec<String> = stale.iter().map(|s| s.id.clone()).collect();
        if dry_run {
            return Ok(cleaned_ids);
        }

        let mut moved_ids = Vec::with_capacity(stale.len());
        for s in stale {
            let members = crate::chat::thread::chain_conversation_ids(&s.id);
            for m in &members {
                drop_pending_work(&st, m);
                crate::delegation::on_parent_deleted(&st, m, false);
            }
            for m in &members {
                let info = if m == &s.id {
                    HiddenConversationInfo {
                        title: s.title.clone(),
                        project_name: s.project_name.clone(),
                        project_path: s.project_path.clone(),
                        source: s.source.clone(),
                    }
                } else {
                    scanner::get_single_session_with_account(m, &streams)
                        .map(|found| HiddenConversationInfo {
                            title: found.session.title,
                            project_name: found.session.project_name,
                            project_path: found.session.project_path,
                            source: found.session.source,
                        })
                        .unwrap_or_else(|| HiddenConversationInfo {
                            title: s.title.clone(),
                            project_name: s.project_name.clone(),
                            project_path: s.project_path.clone(),
                            source: s.source.clone(),
                        })
                };
                if !store::hide_conversation(m, &info) {
                    if !moved_ids.is_empty() {
                        st.broadcast_lists_after_change();
                    }
                    return Err((
                        StatusCode::INTERNAL_SERVER_ERROR,
                        "Không ghi được vào cơ sở dữ liệu",
                    ));
                }
            }
            moved_ids.push(s.id.clone());
        }
        if !moved_ids.is_empty() {
            st.broadcast_lists_after_change();
        }
        Ok(moved_ids)
    })
    .await
    .unwrap_or(Err((StatusCode::INTERNAL_SERVER_ERROR, "Lỗi nội bộ")));

    match outcome {
        Ok(cleaned_ids) => {
            let count = cleaned_ids.len();
            let message = if count == 0 {
                format!("Không có conversation nào quá {days} ngày không ghim cần dọn")
            } else if dry_run {
                format!("Tìm thấy {count} conversation quá {days} ngày không ghim có thể dọn")
            } else {
                format!("Đã chuyển {count} conversation quá {days} ngày vào Thùng rác")
            };
            (
                StatusCode::OK,
                Json(json!({
                    "ok": true,
                    "cleanedCount": count,
                    "cleanedIds": cleaned_ids,
                    "olderThanDays": days,
                    "dryRun": dry_run,
                    "message": message,
                })),
            )
                .into_response()
        }
        Err((status, msg)) => fail(status, msg),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fake_session(id: &str, updated_at: &str, status: &str) -> ConversationSession {
        ConversationSession {
            id: id.to_string(),
            title: format!("Title {id}"),
            project_name: "muop-agent".to_string(),
            project_path: "/tmp/muop-agent".to_string(),
            created_at: updated_at.to_string(),
            updated_at: updated_at.to_string(),
            status: status.to_string(),
            current_phase: "completed".to_string(),
            steps: Vec::new(),
            subagent_lanes: Vec::new(),
            total_input_tokens: 0,
            total_output_tokens: 0,
            total_cache_tokens: 0,
            files_touched: Vec::new(),
            commands_run: Vec::new(),
            is_simulated: false,
            pending_plans: Vec::new(),
            git_sync_status: None,
            is_interrupted: false,
            interrupted_reason: None,
            custom_agents: Vec::new(),
            available_agents: Vec::new(),
            has_parallel_flow: false,
            source: "claude-cli".to_string(),
            context_tokens: 0,
            context_model: String::new(),
            selected_model: String::new(),
            pinned: false,
            merged_members: Vec::new(),
            lanes_loaded: false,
        }
    }

    #[test]
    fn select_stale_skips_recent_pinned_running_scheduled_and_invalid() {
        let now = chrono::DateTime::parse_from_rfc3339("2026-12-24T00:00:00Z")
            .unwrap()
            .with_timezone(&chrono::Utc);
        let sessions = vec![
            fake_session("stale-ok", "2026-11-20T00:00:00Z", "completed"),
            fake_session("boundary-30d", "2026-11-24T00:00:00Z", "completed"),
            fake_session("recent", "2026-12-10T00:00:00Z", "completed"),
            fake_session("pinned-root", "2026-10-01T00:00:00Z", "completed"),
            fake_session("pinned-chain", "2026-10-01T00:00:00Z", "completed"),
            fake_session("running-status", "2026-10-01T00:00:00Z", "running"),
            fake_session("running-chain", "2026-10-01T00:00:00Z", "completed"),
            fake_session("scheduled", "2026-10-01T00:00:00Z", "completed"),
            fake_session("bad-date", "not-a-timestamp", "completed"),
        ];
        let pinned: HashSet<String> = ["pinned-root", "pinned-child"]
            .into_iter()
            .map(String::from)
            .collect();
        let scheduled: HashSet<String> = ["scheduled"].into_iter().map(String::from).collect();
        let selected = select_stale_conversations(
            &sessions,
            &pinned,
            &scheduled,
            now,
            DEFAULT_CLEAN_OLDER_THAN_DAYS,
            |cid| cid == "running-child",
            |cid| match cid {
                "pinned-chain" => vec!["pinned-chain".into(), "pinned-child".into()],
                "running-chain" => vec!["running-chain".into(), "running-child".into()],
                other => vec![other.into()],
            },
        );
        let ids: Vec<&str> = selected.iter().map(|s| s.id.as_str()).collect();
        assert_eq!(ids, vec!["stale-ok"]);
    }
}
