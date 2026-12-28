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
use std::collections::HashMap;
use std::path::PathBuf;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TrashConversationDto {
    pub id: String,
    pub title: String,
    pub project_name: String,
    pub project_path: String,
    pub source: String,
    pub hidden_at: String,
    /// Mã tài khoản sandbox (`sb-...`); rỗng (bị bỏ qua khi JSON) cho tài khoản chính Main.
    #[serde(skip_serializing_if = "String::is_empty")]
    pub account_id: String,
    /// Nhãn tài khoản sandbox để UI hiển thị kèm conversation trong thùng rác.
    #[serde(skip_serializing_if = "String::is_empty")]
    pub account_label: String,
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

fn resolve_trash_account(
    linked_cli: Option<(&str, &str)>,
    linked_agy: Option<&str>,
    cli_labels: &HashMap<(String, String), String>,
    agy_labels: &HashMap<String, String>,
) -> (String, String) {
    if let Some((provider, account_id)) = linked_cli {
        let acc = account_id.trim();
        if !acc.is_empty() {
            let label = cli_labels
                .get(&(provider.to_string(), acc.to_string()))
                .cloned()
                .unwrap_or_default();
            return (acc.to_string(), label);
        }
    }
    if let Some(acc) = linked_agy.map(str::trim).filter(|a| !a.is_empty()) {
        let label = agy_labels.get(acc).cloned().unwrap_or_default();
        return (acc.to_string(), label);
    }
    (String::new(), String::new())
}

fn load_cli_account_labels() -> HashMap<(String, String), String> {
    let mut map = HashMap::new();
    for provider in ["claude-cli", "codex"] {
        if let Ok(rows) = store::list_cli_sandbox_accounts(provider) {
            for r in rows {
                map.insert((r.provider, r.id), r.label);
            }
        }
    }
    map
}

fn load_agy_account_labels() -> HashMap<String, String> {
    store::list_agy_sandbox_accounts()
        .unwrap_or_default()
        .into_iter()
        .map(|r| (r.id, r.label))
        .collect()
}

/// `GET /api/trash`: conversation và project đã ẩn, kèm metadata lúc ẩn và tài khoản sandbox (nếu có)
pub async fn handle_trash_list() -> Response {
    let (conversations, projects) = tokio::task::spawn_blocking(|| {
        let hidden = store::hidden_conversation_ids();
        let cli_labels = load_cli_account_labels();
        let agy_labels = load_agy_account_labels();
        let conversations: Vec<TrashConversationDto> = store::list_hidden_conversations()
            .into_iter()
            .filter(|r| {
                let root = crate::chat::thread::root_of(&r.conversation_id);
                trash_entry_visible(&r.conversation_id, &root, |id| hidden.contains(id))
            })
            .map(|r| {
                let linked_cli = store::get_conversation_cli_account(&r.conversation_id);
                let linked_agy = if linked_cli.is_none() {
                    store::get_conversation_agy_account(&r.conversation_id)
                } else {
                    None
                };
                let (account_id, account_label) = resolve_trash_account(
                    linked_cli
                        .as_ref()
                        .map(|c| (c.provider.as_str(), c.account_id.as_str())),
                    linked_agy.as_deref(),
                    &cli_labels,
                    &agy_labels,
                );
                let source = if r.info.source.is_empty() {
                    linked_cli
                        .map(|c| c.provider)
                        .or_else(|| linked_agy.map(|_| "agy".to_string()))
                        .unwrap_or_default()
                } else {
                    r.info.source
                };
                TrashConversationDto {
                    id: r.conversation_id,
                    title: r.info.title,
                    project_name: r.info.project_name,
                    project_path: r.info.project_path,
                    source,
                    hidden_at: r.hidden_at,
                    account_id,
                    account_label,
                }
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

/// Đích cần xóa khi purge một conversation để không xóa nhầm bản trùng id ở Main hay tài khoản khác.
#[derive(Debug, Clone, PartialEq, Eq)]
enum PurgeTarget {
    CliSandbox {
        kind: crate::cli_sandbox::CliKind,
        account_id: String,
    },
    AgySandbox {
        account_id: String,
    },
    CliMain {
        kind: crate::cli_sandbox::CliKind,
    },
    AgyAny,
    UnknownMainAndAgy,
}

fn plan_purge_target(
    linked_cli: Option<(&str, &str)>,
    linked_agy: Option<&str>,
    source_hint: Option<&str>,
) -> PurgeTarget {
    if let Some((provider, account_id)) = linked_cli {
        let acc = account_id.trim();
        if !acc.is_empty() {
            if let Some(kind) = crate::cli_sandbox::CliKind::from_provider_key(provider) {
                return PurgeTarget::CliSandbox {
                    kind,
                    account_id: acc.to_string(),
                };
            }
        }
    }
    if let Some(acc) = linked_agy
        .map(str::trim)
        .filter(|a| !a.is_empty() && *a != "main")
    {
        return PurgeTarget::AgySandbox {
            account_id: acc.to_string(),
        };
    }
    match source_hint.map(str::trim) {
        Some("claude-cli") => PurgeTarget::CliMain {
            kind: crate::cli_sandbox::CliKind::Claude,
        },
        Some("codex") => PurgeTarget::CliMain {
            kind: crate::cli_sandbox::CliKind::Codex,
        },
        Some("agy") => PurgeTarget::AgyAny,
        _ => PurgeTarget::UnknownMainAndAgy,
    }
}

struct PurgeEnv {
    claude_roots: Vec<crate::scanner::CliRoot>,
    codex_roots: Vec<crate::scanner::CliRoot>,
    claude_main_projects: PathBuf,
    codex_main_home: PathBuf,
    agy_main_brain: PathBuf,
    agy_main_conversations: PathBuf,
    agy_all_dirs: Vec<PathBuf>,
    agy_sandbox_dir: Box<dyn Fn(&str) -> Result<PathBuf, String>>,
    index_db_path: PathBuf,
}

impl PurgeEnv {
    fn from_system() -> Self {
        Self {
            claude_roots: scanner::cli_roots(crate::cli_sandbox::CliKind::Claude),
            codex_roots: scanner::cli_roots(crate::cli_sandbox::CliKind::Codex),
            claude_main_projects: crate::claude::code::projects_dir(),
            codex_main_home: scanner::codex_rollout::codex_home(),
            agy_main_brain: scanner::brain_root(),
            agy_main_conversations: agy_conversations_dir(),
            agy_all_dirs: scanner::agy_antigravity_dirs(),
            agy_sandbox_dir: Box::new(|id| {
                crate::agy_account::AccountKey::Sandbox(id.to_string()).antigravity_dir()
            }),
            index_db_path: crate::infra::paths::db_path(),
        }
    }
}

/// Xóa dữ liệu trên đĩa, chỉ mục SQLite và liên kết tài khoản cho đúng MỘT conversation.
/// Xóa file xong mới xóa chỉ mục và gỡ liên kết, để khi lỗi file (ví dụ symlink) vẫn giữ nguyên dấu vết sở hữu.
fn purge_one_conversation_data_with(
    cid: &str,
    linked_cli: Option<(&str, &str)>,
    linked_agy: Option<&str>,
    source_hint: Option<&str>,
    env: &PurgeEnv,
    clear_cli: impl FnOnce(&str),
    clear_agy: impl FnOnce(&str),
) -> Result<(), String> {
    let target = plan_purge_target(linked_cli, linked_agy, source_hint);
    match target {
        PurgeTarget::CliSandbox { kind, account_id } => {
            let idx_key = trash::cli_index_key(Some(&account_id), cid);
            match kind {
                crate::cli_sandbox::CliKind::Claude => {
                    trash::purge_claude_roots_for_account(
                        &env.claude_roots,
                        Some(&account_id),
                        cid,
                    )?;
                    trash::remove_transcript_index_in(&env.index_db_path, "claude", &idx_key)?;
                }
                crate::cli_sandbox::CliKind::Codex => {
                    trash::purge_codex_roots_for_account(&env.codex_roots, Some(&account_id), cid)?;
                    trash::remove_transcript_index_in(&env.index_db_path, "codex", &idx_key)?;
                }
            }
            clear_cli(cid);
        }
        PurgeTarget::AgySandbox { account_id } => {
            let dir = (env.agy_sandbox_dir)(&account_id)?;
            trash::purge_agy_root(&dir, cid)?;
            trash::remove_transcript_index_in(
                &env.index_db_path,
                "agy",
                &trash::cli_index_key(Some(&account_id), cid),
            )?;
            clear_agy(cid);
        }
        PurgeTarget::CliMain { kind } => match kind {
            crate::cli_sandbox::CliKind::Claude => {
                trash::purge_claude_root(&env.claude_main_projects, cid)?;
                trash::remove_transcript_index_in(&env.index_db_path, "claude", cid)?;
            }
            crate::cli_sandbox::CliKind::Codex => {
                trash::purge_codex_root(&env.codex_main_home, cid)?;
                trash::remove_transcript_index_in(&env.index_db_path, "codex", cid)?;
            }
        },
        PurgeTarget::AgyAny => {
            for dir in &env.agy_all_dirs {
                trash::purge_agy_root(dir, cid)?;
            }
            trash::remove_transcript_index_in(&env.index_db_path, "agy", cid)?;
            clear_agy(cid);
        }
        PurgeTarget::UnknownMainAndAgy => {
            trash::purge_conversation_in(
                cid,
                &env.agy_main_brain,
                &env.agy_main_conversations,
                &env.claude_main_projects,
                &env.codex_main_home,
            )?;
            // Conversation của tài khoản agy sandbox cũ có thể chưa có liên kết trong DB:
            // xóa ở mọi gốc agy như hành vi 8.31 mục 9.21; không đụng sandbox Claude/Codex.
            for dir in &env.agy_all_dirs {
                trash::purge_agy_root(dir, cid)?;
            }
            trash::remove_transcript_index_in(&env.index_db_path, "agy", cid)?;
            trash::remove_transcript_index_in(&env.index_db_path, "claude", cid)?;
            trash::remove_transcript_index_in(&env.index_db_path, "codex", cid)?;
            clear_agy(cid);
            clear_cli(cid);
        }
    }
    Ok(())
}

fn purge_one_conversation_data(cid: &str, source_hint: Option<&str>) -> Result<(), String> {
    let linked_cli = store::get_conversation_cli_account(cid);
    let linked_agy = if linked_cli.is_none() {
        store::get_conversation_agy_account(cid)
    } else {
        None
    };
    let env = PurgeEnv::from_system();
    purge_one_conversation_data_with(
        cid,
        linked_cli
            .as_ref()
            .map(|c| (c.provider.as_str(), c.account_id.as_str())),
        linked_agy.as_deref(),
        source_hint,
        &env,
        |id| {
            let _ = store::clear_conversation_cli_account(id);
        },
        |id| {
            let _ = store::clear_conversation_agy_account(id);
        },
    )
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
    let hidden_sources: HashMap<String, String> = store::list_hidden_conversations()
        .into_iter()
        .map(|r| (r.conversation_id, r.info.source))
        .collect();
    for m in &members {
        if !trash::is_safe_conversation_id(m) {
            return Err((
                StatusCode::BAD_REQUEST,
                "Conversation id không hợp lệ".into(),
            ));
        }
        drop_pending_work(state, m);
        purge_one_conversation_data(m, hidden_sources.get(m).map(String::as_str))
            .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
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
        purge_one_conversation_data(&s.id, Some(s.source.as_str()))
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

    #[test]
    fn plan_purge_target_isolates_sandbox_from_main() {
        use super::{plan_purge_target, PurgeTarget};
        use crate::cli_sandbox::CliKind;

        assert_eq!(
            plan_purge_target(
                Some(("claude-cli", "sb-aaaaaaaaaaaa")),
                None,
                Some("claude-cli")
            ),
            PurgeTarget::CliSandbox {
                kind: CliKind::Claude,
                account_id: "sb-aaaaaaaaaaaa".into(),
            }
        );
        assert_eq!(
            plan_purge_target(Some(("codex", "sb-bbbbbbbbbbbb")), None, None),
            PurgeTarget::CliSandbox {
                kind: CliKind::Codex,
                account_id: "sb-bbbbbbbbbbbb".into(),
            }
        );
        assert_eq!(
            plan_purge_target(None, Some("sb-cccccccccccc"), Some("agy")),
            PurgeTarget::AgySandbox {
                account_id: "sb-cccccccccccc".into(),
            }
        );
        assert_eq!(
            plan_purge_target(None, None, Some("claude-cli")),
            PurgeTarget::CliMain {
                kind: CliKind::Claude,
            }
        );
        assert_eq!(
            plan_purge_target(None, None, Some("codex")),
            PurgeTarget::CliMain {
                kind: CliKind::Codex,
            }
        );
        assert_eq!(
            plan_purge_target(None, None, Some("agy")),
            PurgeTarget::AgyAny
        );
        assert_eq!(
            plan_purge_target(None, None, None),
            PurgeTarget::UnknownMainAndAgy
        );
    }

    #[test]
    fn resolve_trash_account_returns_id_and_label_for_sandbox_only() {
        use super::{resolve_trash_account, TrashConversationDto};
        use std::collections::HashMap;

        let cli_labels = HashMap::from([
            (
                ("claude-cli".to_string(), "sb-111111111111".to_string()),
                "Claude Work".to_string(),
            ),
            (
                ("codex".to_string(), "sb-222222222222".to_string()),
                "Codex Lab".to_string(),
            ),
        ]);
        let agy_labels = HashMap::from([("sb-333333333333".to_string(), "Agy Dev".to_string())]);

        assert_eq!(
            resolve_trash_account(
                Some(("claude-cli", "sb-111111111111")),
                None,
                &cli_labels,
                &agy_labels
            ),
            ("sb-111111111111".into(), "Claude Work".into())
        );
        assert_eq!(
            resolve_trash_account(
                Some(("codex", "sb-222222222222")),
                None,
                &cli_labels,
                &agy_labels
            ),
            ("sb-222222222222".into(), "Codex Lab".into())
        );
        assert_eq!(
            resolve_trash_account(None, Some("sb-333333333333"), &cli_labels, &agy_labels),
            ("sb-333333333333".into(), "Agy Dev".into())
        );
        assert_eq!(
            resolve_trash_account(None, None, &cli_labels, &agy_labels),
            (String::new(), String::new())
        );

        let main_dto = TrashConversationDto {
            id: "c1".into(),
            title: "Main".into(),
            project_name: "p".into(),
            project_path: "/p".into(),
            source: "claude-cli".into(),
            hidden_at: "2026-12-28T00:00:00Z".into(),
            account_id: String::new(),
            account_label: String::new(),
        };
        let main_json = serde_json::to_value(main_dto).unwrap();
        assert!(main_json.get("accountId").is_none());
        assert!(main_json.get("accountLabel").is_none());

        let sb_dto = TrashConversationDto {
            id: "c2".into(),
            title: "Sandbox".into(),
            project_name: "p".into(),
            project_path: "/p".into(),
            source: "codex".into(),
            hidden_at: "2026-12-28T00:00:00Z".into(),
            account_id: "sb-222222222222".into(),
            account_label: "Codex Lab".into(),
        };
        let sb_json = serde_json::to_value(sb_dto).unwrap();
        assert_eq!(sb_json["accountId"], "sb-222222222222");
        assert_eq!(sb_json["accountLabel"], "Codex Lab");
    }

    #[test]
    fn purge_and_restore_sandbox_claude_and_codex_preserve_main_duplicate_id() {
        use super::{purge_one_conversation_data_with, PurgeEnv};
        use crate::scanner::CliRoot;
        use std::fs;
        use std::path::PathBuf;

        let base = std::env::temp_dir().join(format!(
            "muop-api-trash-test-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        fs::create_dir_all(&base).unwrap();
        struct Cleanup(PathBuf);
        impl Drop for Cleanup {
            fn drop(&mut self) {
                let _ = fs::remove_dir_all(&self.0);
            }
        }
        let _cleanup = Cleanup(base.clone());

        let claude_cid = "01900000-0000-7000-8000-000000000011";
        let codex_cid = "01900000-0000-7000-8000-000000000022";
        let sb_a = "sb-aaaaaaaaaaaa";
        let sb_b = "sb-bbbbbbbbbbbb";

        let claude_main = base.join("main/.claude/projects");
        let claude_a = base.join("sb-a/.claude/projects");
        let claude_b = base.join("sb-b/.claude/projects");
        for root in [&claude_main, &claude_a, &claude_b] {
            let slug = root.join("-work-demo");
            fs::create_dir_all(slug.join(claude_cid).join("subagents")).unwrap();
            fs::write(slug.join(format!("{claude_cid}.jsonl")), b"{}").unwrap();
            fs::write(slug.join(claude_cid).join("subagents/agent-1.jsonl"), b"{}").unwrap();
            let todos = root.parent().unwrap().join("todos");
            fs::create_dir_all(&todos).unwrap();
            fs::write(todos.join(format!("{claude_cid}-agent-1.json")), b"[]").unwrap();
        }

        let codex_main = base.join("main/.codex");
        let codex_a = base.join("sb-a/.codex");
        let codex_b = base.join("sb-b/.codex");
        let rollout_name = format!("rollout-2026-12-28T11-00-00-{codex_cid}.jsonl");
        for root in [&codex_main, &codex_a, &codex_b] {
            let active = root.join("sessions/2026/12/28").join(&rollout_name);
            let archived = root.join("archived_sessions").join(&rollout_name);
            fs::create_dir_all(active.parent().unwrap()).unwrap();
            fs::create_dir_all(archived.parent().unwrap()).unwrap();
            fs::write(&active, b"{}").unwrap();
            fs::write(&archived, b"{}").unwrap();
        }

        let db_path = base.join("test.db");
        let conn = rusqlite::Connection::open(&db_path).unwrap();
        conn.execute_batch(
            "CREATE TABLE hidden_conversations (conversation_id TEXT PRIMARY KEY, hidden_at TEXT NOT NULL);
             CREATE TABLE conversation_cli_account (conversation_id TEXT PRIMARY KEY, provider TEXT NOT NULL, account_id TEXT NOT NULL);
             CREATE TABLE transcript_meta (kind TEXT NOT NULL, conversation_id TEXT NOT NULL, PRIMARY KEY (kind, conversation_id));
             CREATE TABLE transcript_state (kind TEXT NOT NULL, conversation_id TEXT NOT NULL, PRIMARY KEY (kind, conversation_id));
             CREATE TABLE claude_transcript_lines (conversation_id TEXT NOT NULL, step_index INTEGER NOT NULL, PRIMARY KEY (conversation_id, step_index));
             CREATE TABLE codex_transcript_lines (conversation_id TEXT NOT NULL, step_index INTEGER NOT NULL, PRIMARY KEY (conversation_id, step_index));",
        )
        .unwrap();
        conn.execute(
            "INSERT INTO conversation_cli_account VALUES (?1, 'claude-cli', ?2)",
            rusqlite::params![claude_cid, sb_a],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO conversation_cli_account VALUES (?1, 'codex', ?2)",
            rusqlite::params![codex_cid, sb_a],
        )
        .unwrap();
        for (kind, cid, table) in [
            ("claude", claude_cid, "claude_transcript_lines"),
            ("codex", codex_cid, "codex_transcript_lines"),
        ] {
            for key in [
                cid.to_string(),
                format!("{sb_a}::{cid}"),
                format!("{sb_b}::{cid}"),
            ] {
                conn.execute(
                    "INSERT INTO transcript_meta VALUES (?1, ?2)",
                    rusqlite::params![kind, key],
                )
                .unwrap();
                conn.execute(
                    "INSERT INTO transcript_state VALUES (?1, ?2)",
                    rusqlite::params![kind, key],
                )
                .unwrap();
                conn.execute(
                    &format!("INSERT INTO {table} VALUES (?1, 0)"),
                    rusqlite::params![key],
                )
                .unwrap();
            }
        }
        // Xóa mềm -> khôi phục: liên kết tài khoản và file đều giữ nguyên
        conn.execute(
            "INSERT INTO hidden_conversations VALUES (?1, '2026-12-28T11:00:00Z')",
            rusqlite::params![claude_cid],
        )
        .unwrap();
        conn.execute(
            "DELETE FROM hidden_conversations WHERE conversation_id = ?1",
            rusqlite::params![claude_cid],
        )
        .unwrap();
        let still_linked: String = conn
            .query_row(
                "SELECT account_id FROM conversation_cli_account WHERE conversation_id = ?1",
                rusqlite::params![claude_cid],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(still_linked, sb_a);
        assert!(claude_a
            .join("-work-demo")
            .join(format!("{claude_cid}.jsonl"))
            .exists());
        drop(conn);

        let env = PurgeEnv {
            claude_roots: vec![
                CliRoot::main(claude_main.clone()),
                CliRoot::sandbox(sb_a, claude_a.clone()),
                CliRoot::sandbox(sb_b, claude_b.clone()),
            ],
            codex_roots: vec![
                CliRoot::main(codex_main.clone()),
                CliRoot::sandbox(sb_a, codex_a.clone()),
                CliRoot::sandbox(sb_b, codex_b.clone()),
            ],
            claude_main_projects: claude_main.clone(),
            codex_main_home: codex_main.clone(),
            agy_main_brain: base.join("agy-brain"),
            agy_main_conversations: base.join("agy-conv"),
            agy_all_dirs: Vec::new(),
            agy_sandbox_dir: Box::new(|_| Err("unused".into())),
            index_db_path: db_path.clone(),
        };

        let mut cleared_cli: Vec<String> = Vec::new();
        purge_one_conversation_data_with(
            claude_cid,
            Some(("claude-cli", sb_a)),
            None,
            Some("claude-cli"),
            &env,
            |id| cleared_cli.push(id.to_string()),
            |_| {},
        )
        .unwrap();
        purge_one_conversation_data_with(
            codex_cid,
            Some(("codex", sb_a)),
            None,
            Some("codex"),
            &env,
            |id| cleared_cli.push(id.to_string()),
            |_| {},
        )
        .unwrap();
        assert_eq!(cleared_cli, vec![claude_cid, codex_cid]);

        // Sandbox A bị xóa sạch file
        assert!(!claude_a
            .join("-work-demo")
            .join(format!("{claude_cid}.jsonl"))
            .exists());
        assert!(!claude_a.join("-work-demo").join(claude_cid).exists());
        assert!(!claude_a
            .parent()
            .unwrap()
            .join(format!("todos/{claude_cid}-agent-1.json"))
            .exists());
        assert!(!codex_a
            .join("sessions/2026/12/28")
            .join(&rollout_name)
            .exists());
        assert!(!codex_a
            .join("archived_sessions")
            .join(&rollout_name)
            .exists());

        // Main và Sandbox B trùng id còn nguyên file
        for keep in [&claude_main, &claude_b] {
            assert!(keep
                .join("-work-demo")
                .join(format!("{claude_cid}.jsonl"))
                .exists());
            assert!(keep.join("-work-demo").join(claude_cid).exists());
            assert!(keep
                .parent()
                .unwrap()
                .join(format!("todos/{claude_cid}-agent-1.json"))
                .exists());
        }
        for keep in [&codex_main, &codex_b] {
            assert!(keep
                .join("sessions/2026/12/28")
                .join(&rollout_name)
                .exists());
            assert!(keep.join("archived_sessions").join(&rollout_name).exists());
        }

        // Chỉ mục SQLite: sb-a bị xóa, Main và sb-b còn nguyên
        let conn = rusqlite::Connection::open(&db_path).unwrap();
        for (kind, cid, table) in [
            ("claude", claude_cid, "claude_transcript_lines"),
            ("codex", codex_cid, "codex_transcript_lines"),
        ] {
            let sb_a_key = format!("{sb_a}::{cid}");
            let sb_b_key = format!("{sb_b}::{cid}");
            let meta_cnt = |k: &str| -> i64 {
                conn.query_row(
                    "SELECT COUNT(*) FROM transcript_meta WHERE kind=?1 AND conversation_id=?2",
                    rusqlite::params![kind, k],
                    |r| r.get(0),
                )
                .unwrap()
            };
            let line_cnt = |k: &str| -> i64 {
                conn.query_row(
                    &format!("SELECT COUNT(*) FROM {table} WHERE conversation_id=?1"),
                    rusqlite::params![k],
                    |r| r.get(0),
                )
                .unwrap()
            };
            assert_eq!(meta_cnt(&sb_a_key), 0);
            assert_eq!(line_cnt(&sb_a_key), 0);
            assert_eq!(meta_cnt(cid), 1);
            assert_eq!(line_cnt(cid), 1);
            assert_eq!(meta_cnt(&sb_b_key), 1);
            assert_eq!(line_cnt(&sb_b_key), 1);
        }

        // Purge Main (không có liên kết sandbox) chỉ xóa Main, sb-b còn nguyên
        purge_one_conversation_data_with(
            claude_cid,
            None,
            None,
            Some("claude-cli"),
            &env,
            |_| {},
            |_| {},
        )
        .unwrap();
        purge_one_conversation_data_with(
            codex_cid,
            None,
            None,
            Some("codex"),
            &env,
            |_| {},
            |_| {},
        )
        .unwrap();
        assert!(!claude_main
            .join("-work-demo")
            .join(format!("{claude_cid}.jsonl"))
            .exists());
        assert!(!codex_main
            .join("sessions/2026/12/28")
            .join(&rollout_name)
            .exists());
        assert!(claude_b
            .join("-work-demo")
            .join(format!("{claude_cid}.jsonl"))
            .exists());
        assert!(codex_b
            .join("sessions/2026/12/28")
            .join(&rollout_name)
            .exists());
    }
}
