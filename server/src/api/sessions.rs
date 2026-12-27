use crate::chat::AppState;
use crate::scanner;
use axum::{
    extract::{Query, State},
    http::StatusCode,
    response::IntoResponse,
    Json,
};
use serde_json::json;
use std::collections::HashMap;

/// Tóm tắt toàn bộ conversation (không kèm steps): `GET /api/sessions`
pub async fn handle_sessions_list(State(state): State<AppState>) -> impl IntoResponse {
    let mut streams = state
        .active_streams
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();
    streams.extend(crate::bridge::active_peer_streams());
    let list = tokio::task::spawn_blocking(move || {
        // Dùng bản quét kèm tài khoản: `agyAccountId` đúng theo gốc agy (Main rỗng, sandbox `sb-...`)
        let sessions = scanner::scan_all_sessions_with_accounts(&streams, None, 500);
        scanner::summarize_scanned_sessions(&sessions, &crate::chat::thread::root_streams(&streams))
    })
    .await
    .unwrap_or_default();
    Json(json!({ "sessions": list }))
}

pub async fn handle_session_detail(
    State(state): State<AppState>,
    Query(params): Query<HashMap<String, String>>,
) -> impl IntoResponse {
    let session_id = match params.get("id").map(|s| s.trim()).filter(|s| !s.is_empty()) {
        Some(id) => id.to_string(),
        None => {
            return (
                StatusCode::BAD_REQUEST,
                Json(serde_json::json!({"error": "Missing session id"})),
            );
        }
    };

    // Phải truyền stream hiện tại: không có nó, lượt đang chạy (agy/claude) bị hiện là gián đoạn
    let mut streams = state
        .active_streams
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();
    streams.extend(crate::bridge::active_peer_streams());
    let sess = tokio::task::spawn_blocking(move || {
        // Conversation đã xóa (ẩn) không còn tồn tại với muop
        if crate::infra::store::hidden_conversation_ids().contains(&session_id) {
            return None;
        }
        crate::chat::thread::session_view(&session_id, &streams)
    })
    .await
    .ok()
    .flatten();
    if let Some(sess) = sess {
        let enriched = crate::bridge::enrich_local_session_live(sess).await;
        let account_id = enriched.id.clone();
        let is_agy = enriched.source == "agy";
        let mut body = serde_json::to_value(&enriched).unwrap_or_default();
        // `ConversationSession` chưa có trường này: chèn `agyAccountId` vào JSON chi tiết (rỗng = Main)
        let account = if is_agy {
            tokio::task::spawn_blocking(move || scanner::agy_session_account_id(&account_id))
                .await
                .unwrap_or_default()
        } else {
            String::new()
        };
        if let Some(obj) = body.as_object_mut() {
            obj.insert("agyAccountId".to_string(), json!(account));
        }
        (StatusCode::OK, Json(body))
    } else {
        (
            StatusCode::NOT_FOUND,
            Json(serde_json::json!({"error": "Session not found"})),
        )
    }
}

pub async fn handle_session_steps(
    Query(params): Query<HashMap<String, String>>,
) -> impl IntoResponse {
    let session_id = match params.get("id").map(|s| s.trim()).filter(|s| !s.is_empty()) {
        Some(id) => id,
        None => {
            return (
                StatusCode::BAD_REQUEST,
                Json(serde_json::json!({"error": "Missing session id"})),
            );
        }
    };

    let before_step = params
        .get("before_step")
        .or_else(|| params.get("beforeStep"))
        .or_else(|| params.get("before_step_index"))
        .and_then(|s| s.parse::<usize>().ok());

    let limit = params
        .get("limit")
        .and_then(|s| s.parse::<usize>().ok())
        .unwrap_or(50)
        .clamp(1, 200);

    // Mốc thời gian (`before_at`): dùng cho conversation thuộc chuỗi nhiều thành viên (xem thread::steps_page)
    let before_at = params
        .get("before_at")
        .or_else(|| params.get("beforeAt"))
        .cloned();

    let sid = session_id.to_string();
    let before_id = params
        .get("beforeStepId")
        .or_else(|| params.get("before_step_id"))
        .cloned();
    let page = tokio::task::spawn_blocking(move || {
        let root = crate::conversation_sync::root_id(&sid);
        if root.is_empty() || crate::infra::store::hidden_conversation_ids().contains(&sid) {
            return None;
        }
        match crate::conversation_sync::history(
            &root,
            before_id.as_deref(),
            before_at.as_deref(),
            before_step,
            limit,
        ) {
            Ok(Some(page)) => Some(page),
            Ok(None) if before_id.is_none() => {
                crate::chat::thread::steps_page(&sid, before_at.as_deref(), before_step, limit)
                    .and_then(|p| serde_json::to_value(p).ok())
            }
            _ => None,
        }
    })
    .await
    .ok()
    .flatten();
    if let Some(page) = page {
        (StatusCode::OK, Json(page))
    } else {
        (
            StatusCode::NOT_FOUND,
            Json(serde_json::json!({"error": "Không tải được lịch sử hội thoại."})),
        )
    }
}

/// Lịch sử chia sẻ theo trang, đi từ `from_step` tới tin mới nhất: `GET /api/session/share`
/// Tham số: `id`, `from_step` (mặc định 0), `page` (mặc định 0), `limit` (mặc định 50, tối đa 100).
pub async fn handle_session_share(
    Query(params): Query<HashMap<String, String>>,
) -> impl IntoResponse {
    let session_id = match params.get("id").map(|s| s.trim()).filter(|s| !s.is_empty()) {
        Some(id) => id.to_string(),
        None => {
            return (
                StatusCode::BAD_REQUEST,
                Json(serde_json::json!({"error": "Missing session id"})),
            );
        }
    };
    let num = |keys: &[&str], default: usize| {
        keys.iter()
            .find_map(|k| params.get(*k))
            .and_then(|s| s.parse::<usize>().ok())
            .unwrap_or(default)
    };
    let from_step = num(&["from_step", "fromStep"], 0);
    let page = num(&["page"], 0);
    let limit = num(&["limit"], 50).clamp(1, 100);

    let result = tokio::task::spawn_blocking(move || {
        scanner::get_session_share_page(&session_id, from_step, page, limit)
    })
    .await
    .ok()
    .flatten();
    match result {
        Some(page) => (
            StatusCode::OK,
            Json(serde_json::to_value(&page).unwrap_or_default()),
        ),
        None => (
            StatusCode::NOT_FOUND,
            Json(serde_json::json!({"error": "Session not found"})),
        ),
    }
}

/// Trạng thái ghim của một conversation: `GET /api/conversation/pin?id=`
pub async fn handle_conversation_pin_get(
    Query(params): Query<HashMap<String, String>>,
) -> impl IntoResponse {
    let cid = params
        .get("id")
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    if cid.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"error": "Missing conversation id"})),
        );
    }
    let pinned = crate::infra::store::pinned_conversation_ids().contains(&cid);
    (
        StatusCode::OK,
        Json(json!({"conversationId": cid, "pinned": pinned})),
    )
}

/// Ghim hoặc bỏ ghim conversation: `POST /api/conversation/pin` `{conversationId, pinned}`.
/// Trạng thái lưu trong SQLite của máy chủ; phát lại `sessions:list` để mọi client đồng bộ.
pub async fn handle_conversation_pin_set(
    State(state): State<AppState>,
    Json(req): Json<crate::models::ConversationPinRequest>,
) -> impl IntoResponse {
    let cid = req.conversation_id.trim().to_string();
    if cid.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": "Thiếu conversationId"})),
        );
    }
    let pinned = req.pinned;
    let saved = crate::infra::store::set_conversation_pinned(&cid, pinned);
    if !saved {
        return (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({"ok": false, "error": "Không ghi được vào cơ sở dữ liệu"})),
        );
    }
    let st = state.clone();
    let _ = tokio::task::spawn_blocking(move || st.broadcast_lists_after_change()).await;
    (
        StatusCode::OK,
        Json(json!({"ok": true, "conversationId": cid, "pinned": pinned})),
    )
}

/// Phân rã cửa sổ ngữ cảnh: `GET /api/session/context?id=<cid>[&refresh=true]`.
/// Lỗi nghiệp vụ trả HTTP 200 với `ok: false` và `error` để client hiển thị.
pub async fn handle_session_context(
    State(state): State<AppState>,
    Query(params): Query<HashMap<String, String>>,
) -> impl IntoResponse {
    let Some(id) = params
        .get("id")
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
    else {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": "Thiếu id conversation"})),
        );
    };
    let force = params
        .get("refresh")
        .is_some_and(|v| v == "true" || v == "1");
    let streams = state
        .active_streams
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();
    let result = tokio::task::spawn_blocking(move || {
        if crate::infra::store::hidden_conversation_ids().contains(&id) {
            return crate::context_usage::ContextBreakdown::failure(&id, "Conversation đã bị xóa");
        }
        crate::context_usage::compute(&id, &streams, force)
    })
    .await
    .unwrap_or_else(|_| {
        crate::context_usage::ContextBreakdown::failure("", "Không tính được context (lỗi nội bộ)")
    });
    (StatusCode::OK, Json(json!(result)))
}
