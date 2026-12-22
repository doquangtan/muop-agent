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
use std::collections::HashMap;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeleteConversationRequest {
    pub conversation_id: String,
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
            // Lưu metadata lúc ẩn để thùng rác hiển thị được sau này
            let info = scanner::get_single_session_with_streams(m, &streams)
                .map(|s| HiddenConversationInfo {
                    title: s.title,
                    project_name: s.project_name,
                    project_path: s.project_path,
                    source: s.source,
                })
                .unwrap_or_default();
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
