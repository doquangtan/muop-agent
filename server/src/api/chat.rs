use crate::chat;
use crate::chat::AppState;
use crate::models::*;
use axum::{
    extract::{Query, State},
    http::{header, StatusCode},
    response::IntoResponse,
    Json,
};
use serde_json::json;
use std::collections::HashMap;

/// Ảnh đính kèm của một bước người dùng, dùng để hiển thị trong bong bóng chat.
/// - `?path=<file>`: ảnh agy đã lưu trong thư mục uploads (chỉ đọc trong thư mục đó)
/// - `?cid=<session>&uuid=<dòng user>&i=<n>`: ảnh base64 trong transcript Claude
pub async fn handle_chat_attachment(Query(q): Query<HashMap<String, String>>) -> impl IntoResponse {
    let result = tokio::task::spawn_blocking(move || -> Result<(Vec<u8>, String), String> {
        if let Some(path) = q.get("path") {
            let (bytes, mime) = crate::chat::attachments::read_uploaded_image(path)?;
            return Ok((bytes, mime.to_string()));
        }
        let cid = q.get("cid").map(String::as_str).unwrap_or("");
        let uuid = q.get("uuid").map(String::as_str).unwrap_or("");
        let valid = |s: &str| {
            !s.is_empty()
                && s.chars()
                    .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
        };
        if !valid(cid) || !valid(uuid) {
            return Err("thiếu hoặc sai conversation/uuid".to_string());
        }
        let index: usize = q
            .get("i")
            .and_then(|i| i.parse().ok())
            .ok_or_else(|| "thiếu chỉ số ảnh".to_string())?;
        let file = crate::claude::code::find_session_file(cid)
            .ok_or_else(|| "không tìm thấy conversation".to_string())?;
        crate::chat::attachments::read_transcript_image(&file, uuid, index)
    })
    .await;

    match result {
        Ok(Ok((bytes, mime))) => ([(header::CONTENT_TYPE, mime)], bytes).into_response(),
        Ok(Err(error)) => (
            StatusCode::NOT_FOUND,
            Json(json!({"ok": false, "error": error})),
        )
            .into_response(),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({"ok": false, "error": format!("{e}")})),
        )
            .into_response(),
    }
}

/// Gửi lượt sang provider khác với conversation đang mở (agy ↔ Claude) bằng cơ chế bàn giao:
/// `POST /api/chat/handoff`. Trả về conversation đích để giao diện chuyển sang đó.
pub async fn handle_chat_handoff(
    State(state): State<AppState>,
    Json(req): Json<crate::chat::handoff::HandoffRequest>,
) -> impl IntoResponse {
    let result = crate::chat::handoff::handoff(state.clone(), req).await;
    let status = if result.ok {
        StatusCode::OK
    } else {
        StatusCode::BAD_REQUEST
    };
    (status, Json(result))
}

pub async fn handle_chat_send(
    State(state): State<AppState>,
    Json(req): Json<ChatSendRequest>,
) -> impl IntoResponse {
    let result = crate::chat::handoff::send_routed(state.clone(), req).await;
    // Phát cập nhật session chạy nền: quét session nặng không được làm chậm câu trả lời gửi tin
    {
        let st = state.clone();
        let cid = result.conversation_id.clone();
        tokio::task::spawn_blocking(move || {
            st.broadcast_session_update(&cid);
            st.emit_session_files_to_room(&cid);
        });
    }
    let status = if result.ok {
        StatusCode::OK
    } else {
        StatusCode::BAD_REQUEST
    };
    (status, Json(result))
}

/// Xác nhận hẹn gửi lại lượt bị giới hạn: `POST /api/chat/retry/confirm` `{conversationId, autoRetry}`.
/// `autoRetry` bật tự động cho các lần sau. 409 nếu không còn quyết định nào đang chờ.
pub async fn handle_chat_retry_confirm(
    State(state): State<AppState>,
    Json(req): Json<RetryConfirmRequest>,
) -> impl IntoResponse {
    let cid = req.conversation_id.trim();
    if cid.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": "Thiếu conversationId"})),
        );
    }
    match crate::chat::retry::confirm(&state, cid, req.auto_retry).await {
        Ok(pending) => (
            StatusCode::OK,
            Json(json!({
                "ok": true,
                "conversationId": cid,
                "autoRetry": req.auto_retry,
                "pending": pending,
            })),
        ),
        Err(error) => (
            StatusCode::CONFLICT,
            Json(json!({"ok": false, "conversationId": cid, "error": error})),
        ),
    }
}

/// Bỏ qua quyết định chờ xác nhận: `POST /api/chat/retry/dismiss` `{conversationId}`.
pub async fn handle_chat_retry_dismiss(
    State(state): State<AppState>,
    Json(req): Json<RetryConversationRequest>,
) -> impl IntoResponse {
    let cid = req.conversation_id.trim();
    if cid.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": "Thiếu conversationId"})),
        );
    }
    let dismissed = crate::chat::retry::dismiss(&state, cid);
    (
        StatusCode::OK,
        Json(json!({"ok": true, "dismissed": dismissed, "conversationId": cid})),
    )
}

/// Hủy lịch tự gửi lại sau rate limit của một conversation
pub async fn handle_chat_retry_cancel(
    State(state): State<AppState>,
    Json(req): Json<RetryConversationRequest>,
) -> impl IntoResponse {
    let cid = req.conversation_id.trim();
    if cid.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": "Thiếu conversationId"})),
        );
    }
    let cancelled = crate::chat::retry::cancel(&state, cid);
    // Trả lại trạng thái sau khi hủy để app thoát đếm ngược đúng lúc server xác nhận
    let pending = crate::chat::retry::pending_for(cid);
    (
        StatusCode::OK,
        Json(json!({
            "ok": true,
            "cancelled": cancelled,
            "conversationId": cid,
            "pending": pending,
        })),
    )
}

/// Hẹn giờ gửi tin nhắn: `POST /api/chat/schedule` `{conversationId, projectPath, model, agentName, prompt, delaySeconds}`.
/// Phản hồi `{ok, scheduled}`; lỗi trả 400 kèm `error`.
pub async fn handle_chat_schedule_create(
    State(state): State<AppState>,
    Json(req): Json<ScheduleSendRequest>,
) -> impl IntoResponse {
    match crate::chat::schedule::schedule(&state, req) {
        Ok(dto) => (StatusCode::OK, Json(json!({"ok": true, "scheduled": dto}))),
        Err(error) => (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": error})),
        ),
    }
}

/// Hủy lịch hẹn giờ gửi: `POST /api/chat/schedule/cancel` `{id}`. `cancelled: false` nếu lịch đã gửi hoặc đã hủy.
pub async fn handle_chat_schedule_cancel(
    State(state): State<AppState>,
    Json(req): Json<ScheduleCancelRequest>,
) -> impl IntoResponse {
    let id = req.id.trim();
    if id.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": "Thiếu id lịch hẹn giờ"})),
        );
    }
    let cancelled = crate::chat::schedule::cancel(&state, id);
    (
        StatusCode::OK,
        Json(json!({"ok": true, "cancelled": cancelled, "id": id})),
    )
}

/// Gửi ngay lịch tự gửi lại đang chờ, không đợi hết giờ: `POST /api/chat/retry/send-now` `{conversationId}`.
/// `sent: false` (HTTP 409) khi không có lịch nào đang chờ, ví dụ lịch đang đọc quota hoặc đã gửi xong.
pub async fn handle_chat_retry_send_now(
    State(state): State<AppState>,
    Json(req): Json<RetryConversationRequest>,
) -> impl IntoResponse {
    let cid = req.conversation_id.trim();
    if cid.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "sent": false, "error": "Thiếu conversationId"})),
        );
    }
    if crate::chat::retry::send_now(&state, cid) {
        (
            StatusCode::OK,
            Json(json!({"ok": true, "sent": true, "conversationId": cid})),
        )
    } else {
        (
            StatusCode::CONFLICT,
            Json(json!({
                "ok": false,
                "sent": false,
                "conversationId": cid,
                "error": "Không có lịch tự gửi lại đang chờ (đang tính giờ hoặc đã gửi)",
            })),
        )
    }
}

/// Cấu hình tự gửi lại của conversation: `GET /api/chat/retry/config?id=<cid>` (mặc định nếu chưa đặt)
pub async fn handle_chat_retry_config_get(
    Query(q): Query<HashMap<String, String>>,
) -> impl IntoResponse {
    let cid = q
        .get("id")
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    if cid.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": "Thiếu conversationId"})),
        );
    }
    let config =
        crate::infra::store::conversation_retry_config(&cid).unwrap_or_else(|| RetryConfigDto {
            conversation_id: cid.clone(),
            ..RetryConfigDto::default()
        });
    (StatusCode::OK, Json(json!({"ok": true, "config": config})))
}

/// Trạng thái gửi lại của một conversation, app đọc khi mở conversation:
/// `GET /api/chat/retry/state?id=` → `{ok, pending, decision, schedules}`.
/// `pending`/`decision` là null khi không có; `schedules` là các tin đã hẹn giờ còn chờ.
pub async fn handle_chat_retry_state_get(
    Query(q): Query<HashMap<String, String>>,
) -> impl IntoResponse {
    let cid = q
        .get("id")
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    if cid.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": "Thiếu conversationId"})),
        );
    }
    let pending = crate::chat::retry::pending_for(&cid);
    let decision = crate::chat::retry::decision_for(&cid);
    let schedules: Vec<crate::models::ScheduledSendDto> =
        crate::infra::store::list_scheduled_sends()
            .into_iter()
            .filter(|s| s.conversation_id == cid)
            .collect();
    (
        StatusCode::OK,
        Json(json!({
            "ok": true,
            "pending": pending,
            "decision": decision,
            "schedules": schedules,
        })),
    )
}

/// Lưu cấu hình tự gửi lại: `POST /api/chat/retry/config`. Áp dụng ngay cho lịch đang chờ của conversation.
pub async fn handle_chat_retry_config_save(
    State(state): State<AppState>,
    Json(mut cfg): Json<RetryConfigDto>,
) -> impl IntoResponse {
    cfg.conversation_id = cfg.conversation_id.trim().to_string();
    cfg.prompt = cfg.prompt.trim().to_string();
    if cfg.conversation_id.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": "Thiếu conversationId"})),
        );
    }
    if let Err(error) = crate::chat::retry::validate(&cfg) {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": error})),
        );
    }
    if !crate::infra::store::set_conversation_retry_config(&cfg) {
        return (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({"ok": false, "error": "Không lưu được cấu hình tự gửi lại"})),
        );
    }
    crate::chat::retry::apply_config(&state, &cfg);
    (StatusCode::OK, Json(json!({"ok": true, "config": cfg})))
}

/// Trả lời yêu cầu quyền dùng tool của Claude (`can_use_tool`): `behavior` là `allow` hoặc `deny`
#[derive(Debug, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChatPermissionRequest {
    pub conversation_id: String,
    pub request_id: String,
    pub behavior: String,
    #[serde(default)]
    pub message: String,
}

/// Quyết định cho kế hoạch đang chờ duyệt (`ExitPlanMode`) của Claude: `approve`, `feedback` (ở lại plan
/// mode, `feedback` là góp ý) hoặc `cancel`. Trả lời trong cùng tiến trình, không mở lượt mới.
#[derive(Debug, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChatPlanAnswerRequest {
    pub conversation_id: String,
    pub request_id: String,
    pub decision: String,
    #[serde(default)]
    pub feedback: String,
}

pub async fn handle_chat_plan_answer(
    State(state): State<AppState>,
    Json(req): Json<ChatPlanAnswerRequest>,
) -> impl IntoResponse {
    use crate::chat::PlanAnswer;
    let answer = match req.decision.trim() {
        "approve" => PlanAnswer::Approve,
        "feedback" => PlanAnswer::Stay(req.feedback.trim().to_string()),
        "cancel" => PlanAnswer::Cancel,
        _ => {
            return Json(
                json!({"ok": false, "error": "decision phải là approve, feedback hoặc cancel"}),
            );
        }
    };
    match crate::chat::answer_claude_plan(
        &state,
        req.conversation_id.trim(),
        req.request_id.trim(),
        answer,
    )
    .await
    {
        Ok(()) => Json(json!({"ok": true, "error": ""})),
        Err(error) => Json(json!({"ok": false, "error": error})),
    }
}

pub async fn handle_chat_permission(
    State(state): State<AppState>,
    Json(req): Json<ChatPermissionRequest>,
) -> impl IntoResponse {
    let allow = match req.behavior.trim() {
        "allow" => true,
        "deny" => false,
        _ => {
            return Json(json!({"ok": false, "error": "behavior phải là allow hoặc deny"}));
        }
    };
    let reason = if req.message.trim().is_empty() {
        "Người dùng không cho phép dùng tool này."
    } else {
        req.message.trim()
    };
    match crate::chat::answer_claude_permission(
        &state,
        req.conversation_id.trim(),
        req.request_id.trim(),
        allow,
        reason,
    )
    .await
    {
        Ok(()) => Json(json!({"ok": true, "error": ""})),
        Err(error) => Json(json!({"ok": false, "error": error})),
    }
}

/// Chế độ quyền theo provider: `claude` (lưu trên máy chủ, đổi được) hoặc `agy` (preset toàn cục của hub,
/// chỉ đọc ở đây: đổi nó ảnh hưởng cả Antigravity IDE)
#[derive(Debug, serde::Deserialize)]
pub struct PermissionModeQuery {
    #[serde(default)]
    pub provider: String,
}

#[derive(Debug, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PermissionModeRequest {
    pub provider: String,
    pub mode: String,
}

pub async fn handle_permission_mode_get(Query(q): Query<PermissionModeQuery>) -> impl IntoResponse {
    match q.provider.trim() {
        "claude" => {
            let mode = if crate::chat::claude_full_access() {
                crate::chat::CLAUDE_PERMISSION_FULL
            } else {
                crate::chat::CLAUDE_PERMISSION_ASK
            };
            Json(
                json!({"ok": true, "provider": "claude", "mode": mode, "editable": true, "error": ""}),
            )
        }
        "agy" => {
            let hub = crate::agy_account::hub_client();
            let reply = tokio::task::spawn_blocking(move || {
                hub.ok_or_else(|| "Chưa đăng nhập agy hoặc hub chưa chạy".to_string())
                    .and_then(|c| {
                        c.call(
                            "GetPermissionSettings",
                            &json!({}),
                            std::time::Duration::from_secs(10),
                        )
                    })
            })
            .await
            .unwrap_or_else(|e| Err(e.to_string()));
            match reply {
                Ok(v) => {
                    let preset = v
                        .get("globalPreset")
                        .and_then(|x| x.as_str())
                        .unwrap_or("AGENT_PERMISSION_PRESET_UNSPECIFIED")
                        .to_string();
                    let mode = if crate::chat::agy_preset_is_full(&preset) {
                        crate::chat::CLAUDE_PERMISSION_FULL
                    } else {
                        crate::chat::CLAUDE_PERMISSION_ASK
                    };
                    Json(
                        json!({"ok": true, "provider": "agy", "mode": mode, "preset": preset, "editable": true, "error": ""}),
                    )
                }
                Err(error) => Json(
                    json!({"ok": false, "provider": "agy", "mode": "", "editable": false, "error": error}),
                ),
            }
        }
        // Quyền Codex đọc từ cấu hình Codex dùng chung (cũng là cấu hình của extension VS Code)
        "codex" => match crate::chat::codex_permission_read().await {
            Ok(full) => {
                let mode = if full {
                    crate::chat::CLAUDE_PERMISSION_FULL
                } else {
                    crate::chat::CLAUDE_PERMISSION_ASK
                };
                Json(
                    json!({"ok": true, "provider": "codex", "mode": mode, "editable": true, "error": ""}),
                )
            }
            Err(error) => Json(
                json!({"ok": false, "provider": "codex", "mode": "", "editable": false, "error": error}),
            ),
        },
        _ => Json(json!({"ok": false, "error": "provider phải là claude, agy hoặc codex"})),
    }
}

pub async fn handle_permission_mode_set(
    State(state): State<AppState>,
    Json(req): Json<PermissionModeRequest>,
) -> impl IntoResponse {
    let full = match req.mode.trim() {
        crate::chat::CLAUDE_PERMISSION_FULL => true,
        crate::chat::CLAUDE_PERMISSION_ASK => false,
        _ => {
            return Json(json!({"ok": false, "error": "mode phải là ask hoặc full"}));
        }
    };
    let provider = req.provider.trim().to_string();
    let mode = if full {
        crate::chat::CLAUDE_PERMISSION_FULL
    } else {
        crate::chat::CLAUDE_PERMISSION_ASK
    };
    match provider.as_str() {
        "claude" => {
            if !crate::chat::set_claude_full_access(full) {
                return Json(json!({"ok": false, "error": "Không lưu được chế độ quyền"}));
            }
            Json(json!({"ok": true, "provider": "claude", "mode": mode, "error": ""}))
        }
        // Quyền agy là preset toàn cục của hub: đặt trên hub đang chạy (dùng chung với Antigravity IDE)
        "agy" => match tokio::task::spawn_blocking(move || crate::chat::agy_set_preset(full)).await
        {
            Ok(Ok(())) => Json(json!({"ok": true, "provider": "agy", "mode": mode, "error": ""})),
            Ok(Err(error)) => Json(json!({"ok": false, "provider": "agy", "error": error})),
            Err(e) => Json(json!({"ok": false, "provider": "agy", "error": e.to_string()})),
        },
        "codex" => match crate::chat::codex_permission_write(full).await {
            Ok(()) => {
                // Đổi sang toàn quyền thì duyệt luôn các yêu cầu đang treo của lượt Codex đang chạy
                if full {
                    crate::chat::allow_pending_codex_approvals(&state);
                }
                Json(json!({"ok": true, "provider": "codex", "mode": mode, "error": ""}))
            }
            Err(error) => Json(json!({"ok": false, "provider": "codex", "error": error})),
        },
        _ => Json(json!({"ok": false, "error": "provider phải là claude, agy hoặc codex"})),
    }
}

pub async fn handle_chat_stop(
    State(state): State<AppState>,
    Json(req): Json<ChatStopRequest>,
) -> impl IntoResponse {
    let local_stopped = chat::stop_chat_turn(&state, &req.conversation_id);
    let peer_stopped = crate::bridge::stop_linked_continuations(&req.conversation_id).await;
    Json(json!({
        "ok": true,
        "stopped": local_stopped || peer_stopped,
    }))
}
