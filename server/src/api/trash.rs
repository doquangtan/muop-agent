//! Thùng rác: liệt kê, khôi phục và xóa vĩnh viễn conversation/project đã ẩn.
//!
//! `restore` chỉ bỏ dòng ẩn trong SQLite. `purge` XÓA FILE THẬT trên máy chủ (transcript agy/Claude,
//! thư mục project) và không hoàn tác được. Client phải xác nhận trước khi gọi.

use crate::api::deletion::{drop_pending_work, is_turn_running};
use crate::chat::AppState;
use crate::infra::store;
use crate::models::ConversationSession;
use crate::scanner;
use crate::trash;
use axum::{
    extract::State,
    http::StatusCode,
    response::{IntoResponse, Response},
    Json,
};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::path::{Path, PathBuf};

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TrashConversationDto {
    pub id: String,
    pub title: String,
    pub project_name: String,
    pub project_path: String,
    pub source: String,
    pub hidden_at: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TrashProjectDto {
    pub name: String,
    pub project_path: String,
    pub session_count: i64,
    pub hidden_at: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrashActionRequest {
    /// `conversation` hoặc `project`
    pub kind: String,
    /// conversation id, hoặc tên project
    pub id: String,
}

fn fail(status: StatusCode, msg: &str) -> Response {
    (status, Json(json!({ "ok": false, "error": msg }))).into_response()
}

/// `GET /api/trash`: conversation và project đã ẩn, kèm metadata lúc ẩn
pub async fn handle_trash_list() -> Response {
    let (conversations, projects) = tokio::task::spawn_blocking(|| {
        let conversations: Vec<TrashConversationDto> = store::list_hidden_conversations()
            .into_iter()
            .map(|r| TrashConversationDto {
                id: r.conversation_id,
                title: r.info.title,
                project_name: r.info.project_name,
                project_path: r.info.project_path,
                source: r.info.source,
                hidden_at: r.hidden_at,
            })
            .collect();
        let projects: Vec<TrashProjectDto> = store::list_hidden_projects()
            .into_iter()
            .map(|r| TrashProjectDto {
                name: r.name,
                project_path: r.project_path,
                session_count: r.session_count,
                hidden_at: r.hidden_at,
            })
            .collect();
        (conversations, projects)
    })
    .await
    .unwrap_or_default();
    Json(json!({ "ok": true, "conversations": conversations, "projects": projects }))
        .into_response()
}

/// `POST /api/trash/restore` `{kind, id}`: đưa conversation/project trở lại danh sách
pub async fn handle_trash_restore(
    State(state): State<AppState>,
    Json(req): Json<TrashActionRequest>,
) -> Response {
    let id = req.id.trim().to_string();
    let restored = match req.kind.as_str() {
        "conversation" if trash::is_safe_conversation_id(&id) => store::unhide_conversation(&id),
        "project" if trash::is_safe_project_name(&id) => store::unhide_project(&id),
        _ => return fail(StatusCode::BAD_REQUEST, "Loại hoặc mã không hợp lệ"),
    };
    if !restored {
        return fail(
            StatusCode::INTERNAL_SERVER_ERROR,
            "Không ghi được vào cơ sở dữ liệu",
        );
    }
    let st = state.clone();
    let _ = tokio::task::spawn_blocking(move || st.broadcast_lists_after_change()).await;
    (
        StatusCode::OK,
        Json(json!({ "ok": true, "message": "Đã khôi phục" })),
    )
        .into_response()
}

/// `POST /api/trash/purge` `{kind, id}`: xóa vĩnh viễn file trên máy chủ
pub async fn handle_trash_purge(
    State(state): State<AppState>,
    Json(req): Json<TrashActionRequest>,
) -> Response {
    let id = req.id.trim().to_string();
    let kind = req.kind.clone();
    let st = state.clone();
    let outcome = tokio::task::spawn_blocking(move || match kind.as_str() {
        "conversation" => purge_conversation(&st, &id),
        "project" => purge_project(&st, &id),
        _ => Err((StatusCode::BAD_REQUEST, "Loại không hợp lệ".to_string())),
    })
    .await
    .unwrap_or_else(|_| Err((StatusCode::INTERNAL_SERVER_ERROR, "Lỗi nội bộ".to_string())));

    match outcome {
        Ok(message) => (
            StatusCode::OK,
            Json(json!({ "ok": true, "message": message })),
        )
            .into_response(),
        Err((status, msg)) => fail(status, &msg),
    }
}

fn agy_conversations_dir() -> PathBuf {
    crate::infra::paths::antigravity_dir().join("conversations")
}

fn purge_conversation(state: &AppState, cid: &str) -> Result<String, (StatusCode, String)> {
    if !trash::is_safe_conversation_id(cid) {
        return Err((
            StatusCode::BAD_REQUEST,
            "Conversation id không hợp lệ".into(),
        ));
    }
    let streams = state
        .active_streams
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();
    if is_turn_running(&streams, cid) {
        return Err((
            StatusCode::CONFLICT,
            "Conversation đang có lượt chạy. Hãy dừng lượt trước khi xóa.".into(),
        ));
    }
    drop_pending_work(state, cid);
    trash::purge_conversation_in(
        cid,
        &scanner::brain_root(),
        &agy_conversations_dir(),
        &crate::claude::code::projects_dir(),
    )
    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
    store::unhide_conversation(cid);
    state.broadcast_lists_after_change();
    Ok("Đã xóa vĩnh viễn conversation".into())
}

fn purge_project(state: &AppState, name: &str) -> Result<String, (StatusCode, String)> {
    if !trash::is_safe_project_name(name) {
        return Err((StatusCode::BAD_REQUEST, "Tên project không hợp lệ".into()));
    }
    let streams = state
        .active_streams
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();
    // Mọi conversation của project, kể cả đã ẩn lẻ
    let sessions: Vec<ConversationSession> =
        scanner::scan_all_sessions_unfiltered(&streams, None, 500)
            .into_iter()
            .filter(|s| s.project_name == name)
            .collect();
    if sessions
        .iter()
        .any(|s| s.status == "running" || is_turn_running(&streams, &s.id))
    {
        return Err((
            StatusCode::CONFLICT,
            "Project đang có lượt chạy. Hãy dừng lượt trước khi xóa.".into(),
        ));
    }

    // Thư mục project nằm trong thư mục project đã chọn, không phải điểm mount, không phải symlink
    let root = crate::setup::workspace_root();
    let dir = match &root {
        Some(root) => {
            let candidate = root.join(name);
            let is_mount = crate::fsmount::is_mount_path(&candidate.to_string_lossy());
            trash::project_dir_for_purge(root, name, is_mount)
                .map_err(|e| (StatusCode::CONFLICT, e))?
        }
        None => None,
    };
    // Conversation có thư mục nằm ngoài thư mục project: không xóa được an toàn, từ chối
    let outside = sessions.iter().any(|s| {
        let p = Path::new(&s.project_path);
        !s.project_path.is_empty() && p.exists() && !root.as_ref().is_some_and(|r| p.starts_with(r))
    });
    if outside {
        return Err((
            StatusCode::CONFLICT,
            "Project nằm ngoài thư mục project đã chọn nên không xóa vĩnh viễn được".into(),
        ));
    }

    // Xóa conversation trước; lỗi thì dừng, chưa xóa thư mục
    for s in &sessions {
        if !trash::is_safe_conversation_id(&s.id) {
            continue;
        }
        drop_pending_work(state, &s.id);
        trash::purge_conversation_in(
            &s.id,
            &scanner::brain_root(),
            &agy_conversations_dir(),
            &crate::claude::code::projects_dir(),
        )
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
        store::unhide_conversation(&s.id);
    }
    if let Some(dir) = dir {
        trash::remove_path(&dir).map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
    }
    store::unhide_project(name);
    state.broadcast_lists_after_change();
    Ok("Đã xóa vĩnh viễn project".into())
}
