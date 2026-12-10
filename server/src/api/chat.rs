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

pub async fn handle_chat_send(
    State(state): State<AppState>,
    Json(req): Json<ChatSendRequest>,
) -> impl IntoResponse {
    let result = chat::start_chat_turn(state.clone(), req).await;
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
