//! Thùng rác: liệt kê, khôi phục và xóa vĩnh viễn conversation/project đã ẩn.
//!
//! `restore` chỉ bỏ dòng ẩn trong SQLite. `purge` XÓA FILE THẬT trên máy chủ (transcript agy/Claude/Codex,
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
use std::path::PathBuf;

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
        let hidden = store::hidden_conversation_ids();
        let conversations: Vec<TrashConversationDto> = store::list_hidden_conversations()
            .into_iter()
            .filter(|r| {
                let root = crate::chat::thread::root_of(&r.conversation_id);
                trash_entry_visible(&r.conversation_id, &root, |id| hidden.contains(id))
            })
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
        "conversation" if trash::is_safe_conversation_id(&id) => {
            // Khôi phục cả chuỗi: mọi thành viên bị ẩn cùng lúc khi xóa
            let members = crate::chat::thread::chain_conversation_ids(&id);
            members
                .iter()
                .fold(true, |ok, m| store::unhide_conversation(m) && ok)
        }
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

/// Kết quả xóa vĩnh viễn tất cả: số mục đã xóa và lý do từng mục không xóa được
#[derive(Default)]
struct PurgeAllReport {
    purged: usize,
    failed: Vec<String>,
}

/// Tóm tắt kết quả thành thông điệp: `Ok` khi không mục nào lỗi, `Err` kèm lý do đầu tiên khi còn mục lỗi.
fn purge_all_outcome(report: &PurgeAllReport) -> Result<String, String> {
    match report.failed.first() {
        None if report.purged == 0 => Ok("Thùng rác trống".into()),
        None => Ok(format!("Đã xóa vĩnh viễn {} mục", report.purged)),
        Some(first) => Err(format!(
            "Đã xóa {} mục, còn {} mục chưa xóa được. Lỗi đầu tiên: {first}",
            report.purged,
            report.failed.len()
        )),
    }
}

/// Xóa vĩnh viễn mọi mục trong thùng rác: project trước (kéo theo conversation của project), rồi conversation
/// còn lại. Dùng đúng logic xóa lẻ nên các kiểm tra an toàn (đang chạy, ngoài thư mục project...) vẫn áp dụng.
/// Mục lỗi được giữ lại và báo, không dừng cả lô.
fn purge_all(state: &AppState) -> PurgeAllReport {
    let mut report = PurgeAllReport::default();
    for p in store::list_hidden_projects() {
        match purge_project(state, &p.name) {
            Ok(_) => report.purged += 1,
            Err((_, msg)) => report.failed.push(format!("project {}: {msg}", p.name)),
        }
    }
    // Lấy sau khi xóa project: conversation đã xóa cùng project không còn ở thùng rác nữa
    for c in store::list_hidden_conversations() {
        // Thành viên của chuỗi đã xóa cùng root ở lượt trước: không còn bị ẩn thì bỏ qua
        if !store::hidden_conversation_ids().contains(&c.conversation_id) {
            continue;
        }
        match purge_conversation(state, &c.conversation_id) {
            Ok(_) => report.purged += 1,
            Err((_, msg)) => report
                .failed
                .push(format!("conversation {}: {msg}", c.conversation_id)),
        }
    }
    report
}

/// `POST /api/trash/purge-all`: xóa vĩnh viễn mọi mục trong thùng rác (XÓA FILE THẬT trên máy chủ)
pub async fn handle_trash_purge_all(State(state): State<AppState>) -> Response {
    let st = state.clone();
    let report = tokio::task::spawn_blocking(move || purge_all(&st))
        .await
        .unwrap_or_else(|_| PurgeAllReport {
            purged: 0,
            failed: vec!["lỗi nội bộ khi xóa".into()],
        });
    match purge_all_outcome(&report) {
        Ok(message) => (
            StatusCode::OK,
            Json(json!({ "ok": true, "message": message })),
        )
            .into_response(),
        Err(msg) => fail(StatusCode::CONFLICT, &msg),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_trash_is_success_with_message() {
        let report = PurgeAllReport::default();
        assert_eq!(purge_all_outcome(&report).unwrap(), "Thùng rác trống");
    }

    #[test]
    fn all_purged_reports_count() {
        let report = PurgeAllReport {
            purged: 3,
            failed: Vec::new(),
        };
        assert_eq!(
            purge_all_outcome(&report).unwrap(),
            "Đã xóa vĩnh viễn 3 mục"
        );
    }

    #[test]
    fn partial_failure_keeps_count_and_first_reason() {
        let report = PurgeAllReport {
            purged: 2,
            failed: vec![
                "project demo: Project đang có lượt chạy".into(),
                "conversation c1: lỗi khác".into(),
            ],
        };
        let err = purge_all_outcome(&report).unwrap_err();
        assert!(err.contains("Đã xóa 2 mục, còn 2 mục"), "{err}");
        assert!(
            err.contains("project demo: Project đang có lượt chạy"),
            "{err}"
        );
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
    // Xóa cả chuỗi (root và mọi thành viên bàn giao), vì chúng bị ẩn cùng nhau khi xóa
    let root = crate::chat::thread::root_of(cid);
    let members = crate::chat::thread::chain_conversation_ids(cid);
    if members.iter().any(|m| is_turn_running(&streams, m)) {
        return Err((
            StatusCode::CONFLICT,
            "Conversation đang có lượt chạy. Hãy dừng lượt trước khi xóa.".into(),
        ));
    }
    for m in &members {
        if !trash::is_safe_conversation_id(m) {
            return Err((
                StatusCode::BAD_REQUEST,
                "Conversation id không hợp lệ".into(),
            ));
        }
        drop_pending_work(state, m);
        trash::purge_conversation_in(
            m,
            &scanner::brain_root(),
            &agy_conversations_dir(),
            &crate::claude::code::projects_dir(),
            &scanner::codex_rollout::codex_home(),
        )
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
        // Conversation của tài khoản sandbox nằm ở gốc `.gemini/antigravity` riêng của tài khoản đó:
        // xóa ở mọi gốc agy, nếu không file còn nguyên và conversation hiện lại ngay sau khi bỏ ẩn
        for dir in scanner::agy_antigravity_dirs() {
            trash::purge_agy_root(&dir, m).map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
        }
        let _ = store::clear_conversation_agy_account(m);
    }
    for m in &members {
        store::unhide_conversation(m);
    }
    // Chỉ dọn PM khi đã xóa thành công cả chuỗi. Thành viên có thể còn
    // trạng thái riêng từ trước khi bàn giao, không có trong task/plan của root.
    crate::delegation::on_parent_deleted(state, &root, true);
    for member in members.iter().filter(|id| *id != &root) {
        crate::delegation::on_parent_deleted(state, member, true);
    }
    if members.len() > 1 {
        store::thread_delete(&root);
    }
    state.broadcast_lists_after_change();
    Ok("Đã xóa vĩnh viễn conversation".into())
}

/// Mục thùng rác của một conversation có hiện ra không. Thành viên của chuỗi chỉ hiện khi root không
/// nằm trong thùng rác (khi root ở đó, cả chuỗi hiện dưới một mục là root).
pub(crate) fn trash_entry_visible(
    conversation_id: &str,
    root: &str,
    is_hidden: impl Fn(&str) -> bool,
) -> bool {
    conversation_id == root || !is_hidden(root)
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

    // Thư mục project đã chọn (`root/<tên>`) không phải symlink thì được xóa cùng conversation.
    // Thư mục project của conversation nằm ngoài root không bị xóa theo (chỉ xóa transcript).
    let root = crate::setup::workspace_root();
    let dir = match &root {
        Some(root) => {
            trash::project_dir_for_purge(root, name).map_err(|e| (StatusCode::CONFLICT, e))?
        }
        None => None,
    };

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
            &scanner::codex_rollout::codex_home(),
        )
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
        crate::delegation::on_parent_deleted(state, &s.id, true);
        store::unhide_conversation(&s.id);
    }
    if let Some(dir) = dir {
        trash::remove_path(&dir).map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
    }
    store::unhide_project(name);
    state.broadcast_lists_after_change();
    Ok("Đã xóa vĩnh viễn project".into())
}

#[cfg(test)]
mod chain_trash_tests {
    use super::trash_entry_visible;

    #[test]
    fn root_is_listed_and_members_hide_with_it() {
        // Root và thành viên cùng bị ẩn: chỉ root hiện trong thùng rác
        let hidden = ["root", "member"];
        let is_hidden = |id: &str| hidden.contains(&id);
        assert!(trash_entry_visible("root", "root", is_hidden));
        assert!(!trash_entry_visible("member", "root", is_hidden));
    }

    #[test]
    fn member_is_listed_when_its_root_is_not_in_trash() {
        // Không có root trong thùng rác (ví dụ root đã khôi phục): thành viên vẫn có mục riêng để không mất
        let hidden = ["member"];
        assert!(trash_entry_visible("member", "root", |id| hidden.contains(&id)));
    }

    #[test]
    fn standalone_conversation_is_always_listed() {
        assert!(trash_entry_visible("solo", "solo", |_| true));
    }
}
