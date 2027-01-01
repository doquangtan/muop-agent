use crate::cli_sandbox::CliKind;
use crate::models::{
    AgentStep, ChatTurnStreamState, CommandExecutionRecord, ConversationSession, CustomAgentSpec,
    FileTouchRecord, GitSyncStatus, ModelQuotaBucket, ModelQuotaGroup, PlanArtifactInfo,
    ProjectWorkspace, QuotaReport, QuotaSnapshot, SessionStepsPageResponse, SubagentLane,
    ToolCallInfo,
};
use chrono::{DateTime, Utc};
use regex::Regex;
use rusqlite::{Connection, OpenFlags};
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime};

pub const DEFAULT_PORT: u16 = 8787;

/// Cổng server đang lắng nghe: biến `PORT` nếu hợp lệ, không thì `DEFAULT_PORT`
pub fn listen_port() -> u16 {
    std::env::var("PORT")
        .ok()
        .and_then(|s| s.parse::<u16>().ok())
        .unwrap_or(DEFAULT_PORT)
}
/// Thư mục brain của Antigravity (theo HOME của user đang chạy server)
pub fn brain_root() -> PathBuf {
    crate::infra::paths::antigravity_dir().join("brain")
}

/// Mọi thư mục `.gemini/antigravity` của agy: tài khoản chính trước, rồi từng tài khoản sandbox đã đăng ký.
/// Dùng khi phải xóa hoặc tìm dữ liệu của một conversation mà chưa biết nó nằm ở gốc nào.
pub fn agy_antigravity_dirs() -> Vec<PathBuf> {
    meta_db::all_agy_roots()
        .into_iter()
        .map(|root| root.antigravity_dir)
        .collect()
}

/// SQLite tóm tắt conversation của Antigravity
pub fn summary_db_path() -> PathBuf {
    crate::infra::paths::antigravity_dir().join("conversation_summaries.db")
}

mod agy_turns;
mod catalog;
pub mod codex_rollout;
mod detail;
mod git_sync;
mod list;
mod meta_db;
pub mod opencode_history;
mod plans;
mod projects;
pub mod quota_refresh;
mod quotas;
mod running;
mod subagents;
mod summary;
mod system;
mod text;
mod transcript;
pub(crate) use transcript::transcript_path as agy_transcript_path;
mod transcript_index;
pub(crate) use transcript_index::agy_sync_range;
mod types;
pub mod watch;

pub use agy_turns::*;
pub use catalog::*;
pub use detail::*;
pub use git_sync::*;
pub use list::*;
use meta_db::*;
pub use plans::*;
pub use projects::*;
pub use quotas::*;
pub use running::*;
use subagents::*;
pub use subagents::{agy_subagent_detail, agy_subagent_detail_by_child};
pub use summary::*;
pub use system::*;
use text::*;
use transcript::*;
pub use types::CliRoot;
use types::*;
pub use watch::*;

/// Gốc agy chứa `id`, thử Main trước bằng một lệnh `stat` (đường nóng, không chạm SQLite);
/// chỉ khi Main không có mới tra các gốc sandbox.
fn agy_root_fast(id: &str) -> Option<AgyRoot> {
    if !is_safe_session_id(id) {
        return None;
    }
    let main = AgyRoot::main();
    if main.brain_dir().join(id).is_dir() {
        return Some(main);
    }
    resolve_agy_root_for_session(id).filter(|r| !r.is_main() && r.brain_dir().join(id).is_dir())
}

/// Resolve agy child IDs without opening or parsing the child transcript.
/// Tìm trên cả gốc Main lẫn gốc sandbox: id chỉ có trong gốc sandbox vẫn tra được cha.
pub(crate) fn agy_parent(id: &str) -> Option<String> {
    let root = agy_root_fast(id)?;
    let cache = load_summary_meta_for_root(&root, &[]);
    let parent = &cache.get(id)?.parent_id;
    (!parent.is_empty()).then(|| parent.clone())
}

/// Conversation agy `id` có transcript trên đĩa ở bất kỳ gốc nào (Main hoặc sandbox) không.
pub(crate) fn agy_transcript_exists(id: &str) -> bool {
    if !is_safe_session_id(id) {
        return false;
    }
    AgyRoot::main().transcript_path(id).is_file()
        || resolve_agy_root_for_session(id).is_some_and(|r| r.transcript_path(id).is_file())
}

/// Khóa chỉ mục SQLite (`transcript_state`) của conversation agy: Main giữ nguyên `id`,
/// sandbox là `<account>::<id>`. Không tìm thấy gốc nào thì dùng `id` (Main).
pub(crate) fn agy_index_key(id: &str) -> String {
    agy_root_fast(id)
        .map(|r| r.index_key(id))
        .unwrap_or_else(|| id.to_string())
}

/// Model của stream có thể đã bỏ hậu tố tài khoản khi khởi chạy CLI.
fn stream_matches_cli_account(stream: &ChatTurnStreamState, account: &str) -> bool {
    if let Some(selected) = crate::chat::split_account(&stream.model).1 {
        return selected == account;
    }
    crate::infra::store::get_conversation_cli_account(&stream.conversation_id)
        .map_or_else(|| account.is_empty(), |linked| linked.account_id == account)
}

/// Bộ đọc Codex tra stream theo id thuần. Chỉ đưa vào các lượt đang
/// chạy của đúng gốc để bản trùng id không bị đánh dấu đang chạy.
fn codex_streams_for<'a>(
    streams: &'a HashMap<String, ChatTurnStreamState>,
    account: &str,
) -> std::borrow::Cow<'a, HashMap<String, ChatTurnStreamState>> {
    let mut filtered = std::borrow::Cow::Borrowed(streams);
    for (id, stream) in streams {
        if stream.is_running && !stream_matches_cli_account(stream, account) {
            filtered.to_mut().remove(id);
        }
    }
    filtered
}

/// Thư mục gốc tài khoản chính của `kind` (`~/.claude/projects` hoặc `$CODEX_HOME` / `~/.codex`).
fn cli_main_root(kind: CliKind) -> PathBuf {
    match kind {
        CliKind::Claude => crate::claude::code::projects_dir(),
        CliKind::Codex => codex_rollout::codex_home(),
    }
}

/// Dựng danh sách gốc quét Claude/Codex từ `main_root` và danh sách tài khoản sandbox đã đăng ký.
/// Bỏ qua gốc không tồn tại trên đĩa và tránh trùng đường dẫn.
pub(crate) fn build_cli_roots_in(
    kind: CliKind,
    main_root: PathBuf,
    sandbox_accounts: &[crate::cli_sandbox::AccountRow],
    app_data_dir: &Path,
    host_home: &Path,
) -> Vec<CliRoot> {
    let mut roots: Vec<CliRoot> = Vec::new();
    if main_root.is_dir() {
        roots.push(CliRoot::main(main_root));
    }
    for row in sandbox_accounts {
        let Ok(profile) = crate::cli_sandbox::profile_with_base_dir(
            kind,
            &row.id,
            app_data_dir,
            host_home.to_path_buf(),
        ) else {
            continue;
        };
        let dir = match kind {
            CliKind::Claude => crate::cli_sandbox::claude_projects_dir(&profile),
            CliKind::Codex => crate::cli_sandbox::codex_home_dir(&profile),
        };
        if !dir.is_dir() || roots.iter().any(|r| r.root == dir) {
            continue;
        }
        roots.push(CliRoot::sandbox(row.id.clone(), dir));
    }
    roots
}

/// Mọi gốc dữ liệu hiện có trên đĩa cho Claude Code hoặc Codex:
/// tài khoản chính (Main) trước, rồi từng tài khoản sandbox có trong store.
/// - Claude: `<profile>/home/.claude/projects`
/// - Codex: `<profile>/home/.codex`
/// Gốc không tồn tại trên đĩa sẽ bị bỏ qua.
pub fn cli_roots(kind: CliKind) -> Vec<CliRoot> {
    let accounts =
        crate::infra::store::list_cli_sandbox_accounts(kind.provider_key()).unwrap_or_default();
    let app_data = crate::infra::paths::app_data_dir();
    let home = crate::infra::paths::home_dir();
    build_cli_roots_in(kind, cli_main_root(kind), &accounts, &app_data, &home)
}

/// Tìm gốc CLI tồn tại trên đĩa ứng với `account_id` (`""` = Main; `"sb-..."` = sandbox).
pub fn cli_root_for_account(kind: CliKind, account_id: &str) -> Option<CliRoot> {
    let trimmed = account_id.trim();
    cli_roots(kind).into_iter().find(|r| {
        if trimmed.is_empty() {
            r.is_main()
        } else {
            r.account_id.as_deref() == Some(trimmed)
        }
    })
}

/// Xác định gốc CLI chứa `session_id` trong danh sách `roots`.
/// Ưu tiên tài khoản đã gắn (`linked_account`) nếu `exists_in_root` xác nhận có dữ liệu;
/// sau đó tìm theo thứ tự `roots` (Main trước, rồi sandbox).
#[allow(dead_code)] // điểm móc cho CL3/XC4 kiểm tra sự tồn tại của transcript/rollout theo gốc
pub(crate) fn resolve_cli_root_in(
    roots: &[CliRoot],
    linked_account: Option<&str>,
    mut exists_in_root: impl FnMut(&CliRoot) -> bool,
) -> Option<CliRoot> {
    if let Some(acc) = linked_account.filter(|a| !a.trim().is_empty()) {
        if let Some(root) = roots.iter().find(|r| r.account_id.as_deref() == Some(acc)) {
            if root.root.is_dir() && exists_in_root(root) {
                return Some(root.clone());
            }
        }
    }
    roots
        .iter()
        .find(|r| r.root.is_dir() && exists_in_root(r))
        .cloned()
}

/// Bộ theo dõi thay đổi session tổng hợp (agy + Claude + Codex + OpenCode).
#[derive(Debug, Clone, Default)]
pub struct SessionChangeTracker {
    inner: watch::SessionChangeTracker,
    opencode: opencode_history::OpencodeTracker,
}

pub fn init_session_change_tracker() -> SessionChangeTracker {
    SessionChangeTracker {
        inner: watch::init_session_change_tracker(),
        opencode: opencode_history::init_tracker(),
    }
}

pub fn detect_changed_sessions(tracker: &mut SessionChangeTracker) -> DetectedChanges {
    let mut changes = watch::detect_changed_sessions(&mut tracker.inner);
    let oc = opencode_history::detect_changes(&mut tracker.opencode);
    if !oc.changed_ids.is_empty() {
        let mut seen: HashSet<String> = changes.changed_sessions.iter().cloned().collect();
        for id in oc.changed_ids {
            if seen.insert(id.clone()) {
                changes.changed_sessions.push(id);
            }
        }
    }
    if !oc.removed_ids.is_empty() {
        changes.removed_ids.extend(oc.removed_ids);
        changes.projects_changed = true;
    }
    if oc.added {
        changes.projects_changed = true;
    }
    changes
}

/// Mọi conversation trên đĩa (agy + Claude + Codex + OpenCode), kèm mã tài khoản từng gốc.
pub fn scan_all_sessions_unfiltered_with_accounts(
    active_streams: &HashMap<String, ChatTurnStreamState>,
    active_id: Option<&str>,
    max_sessions: usize,
) -> Vec<ScannedSessionWithAccount> {
    let mut sessions =
        list::scan_all_sessions_unfiltered_with_accounts(active_streams, active_id, max_sessions);
    let mut oc_sessions = opencode_history::scan_sessions(active_streams);
    for s in &mut oc_sessions {
        strip_pm_context_in_steps(&mut s.steps);
    }
    sessions.extend(
        oc_sessions
            .into_iter()
            .map(|session| ScannedSessionWithAccount {
                session,
                agy_account_id: String::new(),
                cli_account_id: String::new(),
            }),
    );
    sessions
}

/// Mọi conversation trên đĩa, kể cả đã ẩn (dùng cho thùng rác và xóa vĩnh viễn).
pub fn scan_all_sessions_unfiltered(
    active_streams: &HashMap<String, ChatTurnStreamState>,
    active_id: Option<&str>,
    max_sessions: usize,
) -> Vec<ConversationSession> {
    scan_all_sessions_unfiltered_with_accounts(active_streams, active_id, max_sessions)
        .into_iter()
        .map(|s| s.session)
        .collect()
}

/// Conversation hiển thị trong muop kèm mã tài khoản từng gốc (gồm cả OpenCode).
pub fn scan_all_sessions_with_accounts(
    active_streams: &HashMap<String, ChatTurnStreamState>,
    active_id: Option<&str>,
    max_sessions: usize,
) -> Vec<ScannedSessionWithAccount> {
    let mut sessions =
        scan_all_sessions_unfiltered_with_accounts(active_streams, active_id, max_sessions);
    let members = crate::infra::store::thread_member_roots();
    if !members.is_empty() {
        let mut latest: HashMap<String, String> = HashMap::new();
        let mut running_roots: HashSet<String> = HashSet::new();
        for item in &sessions {
            let s = &item.session;
            let root = members.get(&s.id).cloned().unwrap_or_else(|| s.id.clone());
            let entry = latest.entry(root.clone()).or_default();
            if s.updated_at > *entry {
                *entry = s.updated_at.clone();
            }
            let has_running_subagent = s
                .subagent_lanes
                .iter()
                .any(|l| l.spawned && l.id != "Coordinator" && l.status == "running");
            if s.status == "running" || has_running_subagent {
                running_roots.insert(root);
            }
        }
        for item in sessions.iter_mut() {
            let s = &mut item.session;
            if let Some(at) = latest.get(&s.id) {
                if *at > s.updated_at {
                    s.updated_at = at.clone();
                }
            }
            if running_roots.contains(&s.id) {
                s.status = "running".to_string();
                s.is_interrupted = false;
                s.interrupted_reason = None;
            }
        }
        sessions.retain(|item| !members.contains_key(&item.session.id));
    }
    let delegated_roots = crate::infra::store::delegated_child_roots();
    if !delegated_roots.is_empty() {
        let mut running_delegated_roots: HashSet<String> = HashSet::new();
        for item in &sessions {
            let s = &item.session;
            if let Some(root) = delegated_roots.get(&s.id) {
                if s.status == "running" {
                    running_delegated_roots.insert(root.clone());
                }
            }
        }
        for item in sessions.iter_mut() {
            let s = &mut item.session;
            if !delegated_roots.contains_key(&s.id) {
                let extra = crate::delegation::build_delegated_lanes(
                    &s.id,
                    active_streams,
                    s.lanes_loaded,
                    false,
                );
                if !extra.is_empty() {
                    if extra.iter().any(|l| l.status == "running") {
                        running_delegated_roots.insert(s.id.clone());
                    }
                    s.subagent_lanes.extend(extra);
                    s.has_parallel_flow = true;
                }
            }
        }
        for item in sessions.iter_mut() {
            let s = &mut item.session;
            if running_delegated_roots.contains(&s.id) {
                s.status = "running".to_string();
                s.is_interrupted = false;
                s.interrupted_reason = None;
            }
        }
        sessions.retain(|item| {
            !delegated_roots.contains_key(&item.session.id)
                && !crate::delegation::is_delegated_child(&item.session.id)
        });
    } else {
        sessions.retain(|item| !crate::delegation::is_delegated_child(&item.session.id));
    }
    let hidden_convs = crate::infra::store::hidden_conversation_ids();
    let hidden_projects = crate::infra::store::hidden_project_names();
    if !hidden_convs.is_empty() || !hidden_projects.is_empty() {
        sessions.retain(|item| {
            !hidden_convs.contains(&item.session.id)
                && !hidden_projects.contains(&item.session.project_name)
        });
    }
    sessions
}

/// Danh sách session kèm tài khoản gốc (bao gồm agy, Claude, Codex và OpenCode).
pub struct SessionList {
    sessions: Vec<ConversationSession>,
    accounts: Vec<(String, String)>,
}

impl std::ops::Deref for SessionList {
    type Target = [ConversationSession];
    fn deref(&self) -> &Self::Target {
        &self.sessions
    }
}

impl IntoIterator for SessionList {
    type Item = ConversationSession;
    type IntoIter = std::vec::IntoIter<Self::Item>;
    fn into_iter(self) -> Self::IntoIter {
        self.sessions.into_iter()
    }
}

impl SummarySource for SessionList {
    fn entries_with_accounts(
        &self,
    ) -> impl Iterator<Item = (&ConversationSession, String, String)> {
        self.sessions
            .iter()
            .zip(self.accounts.iter().cloned())
            .map(|(s, (agy, cli))| (s, agy, cli))
    }
}

/// Conversation hiển thị trong muop (gồm cả OpenCode).
pub fn scan_all_sessions(
    active_streams: &HashMap<String, ChatTurnStreamState>,
    active_id: Option<&str>,
    max_sessions: usize,
) -> SessionList {
    let (sessions, accounts) =
        scan_all_sessions_with_accounts(active_streams, active_id, max_sessions)
            .into_iter()
            .map(|s| (s.session, (s.agy_account_id, s.cli_account_id)))
            .unzip();
    SessionList { sessions, accounts }
}

fn enrich_opencode_session(
    mut session: ConversationSession,
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> ConversationSession {
    session.selected_model =
        crate::infra::store::conversation_model(session_id).unwrap_or_default();
    if let Some(title) = crate::infra::store::conversation_title(session_id) {
        session.title = title;
    }
    session.pinned = crate::infra::store::pinned_conversation_ids().contains(session_id);
    strip_pm_context_in_steps(&mut session.steps);
    let extra = crate::delegation::build_delegated_lanes(&session.id, active_streams, true, false);
    if !extra.is_empty() {
        let any_running = extra.iter().any(|l| l.status == "running");
        session.subagent_lanes.extend(extra);
        session.has_parallel_flow = true;
        session.lanes_loaded = true;
        if any_running && session.status != "running" {
            session.status = "running".to_string();
        }
    }
    session
}

/// Đọc đầy đủ session (agy, Claude, Codex hoặc OpenCode).
pub fn get_single_session_with_streams(
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ConversationSession> {
    Some(get_single_session_with_account(session_id, active_streams)?.session)
}

/// Đọc session kèm mã tài khoản gốc (agy, Claude, Codex hoặc OpenCode).
pub fn get_single_session_with_account(
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ScannedSessionWithAccount> {
    if let Some(found) = detail::get_single_session_with_account(session_id, active_streams) {
        return Some(found);
    }
    let session = opencode_history::get_session(session_id, active_streams)?;
    Some(ScannedSessionWithAccount {
        session: enrich_opencode_session(session, session_id, active_streams),
        agy_account_id: String::new(),
        cli_account_id: String::new(),
    })
}

/// Đọc session thô theo đúng `session_id` (gồm cả OpenCode).
pub fn get_single_session_raw_no_redirect(
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ConversationSession> {
    if let Some(found) = detail::get_single_session_raw_no_redirect(session_id, active_streams) {
        return Some(found);
    }
    let mut session = opencode_history::get_session(session_id, active_streams)?;
    strip_pm_context_in_steps(&mut session.steps);
    Some(session)
}

/// Lấy trang bước lịch sử theo `before_step` (agy, Claude, Codex hoặc OpenCode).
pub fn get_session_steps_page(
    session_id: &str,
    before_step: Option<usize>,
    limit: usize,
) -> Option<SessionStepsPageResponse> {
    if let Some(page) = detail::get_session_steps_page(session_id, before_step, limit) {
        return Some(page);
    }
    let mut page = opencode_history::get_steps_page(session_id, before_step, limit)?;
    strip_pm_context_in_steps(&mut page.steps);
    Some(page)
}

/// Trang lịch sử chia sẻ (agy, Claude, Codex hoặc OpenCode).
pub fn get_session_share_page(
    session_id: &str,
    from_step: usize,
    page: usize,
    limit: usize,
) -> Option<crate::models::SessionSharePageResponse> {
    if let Some(found) = detail::get_session_share_page(session_id, from_step, page, limit) {
        return Some(found);
    }
    let last = get_session_steps_page(session_id, None, 1)?;
    let last_step_index = last
        .steps
        .last()
        .map(|s| s.step_index)
        .unwrap_or(last.earliest_step_index);
    let span = (last_step_index + 1).saturating_sub(from_step);
    let total_pages = span.div_ceil(limit);

    let lower = from_step.saturating_add(page.saturating_mul(limit));
    let upper = lower.saturating_add(limit);
    let steps: Vec<AgentStep> = if page >= total_pages {
        Vec::new()
    } else {
        let mut cursor = if upper > last_step_index {
            None
        } else {
            Some(upper)
        };
        let mut collected: Vec<AgentStep> = Vec::new();
        loop {
            let chunk = get_session_steps_page(session_id, cursor, limit * 2)?;
            let earliest = chunk.steps.first().map(|s| s.step_index);
            let mut merged = chunk.steps;
            merged.append(&mut collected);
            collected = merged;
            match earliest {
                Some(e) if chunk.has_more && e > lower && cursor.map_or(true, |c| e < c) => {
                    cursor = Some(e);
                }
                _ => break,
            }
        }
        collected
            .into_iter()
            .filter(|s| s.step_index >= lower && s.step_index < upper)
            .collect()
    };
    Some(crate::models::SessionSharePageResponse {
        session_id: session_id.to_string(),
        from_step,
        page,
        page_size: limit,
        total_pages,
        last_step_index,
        total_steps: last.total_steps,
        has_more: page + 1 < total_pages,
        steps,
    })
}

#[cfg(test)]
mod cli_roots_tests {
    use super::*;
    use crate::cli_sandbox::{AccountRow, CliKind};

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "muop-cli-roots-{tag}-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn account(kind: CliKind, id: &str) -> AccountRow {
        AccountRow {
            provider: kind.provider_key().to_string(),
            id: id.to_string(),
            label: id.to_string(),
            created_at: "2026-12-28T00:00:00Z".to_string(),
            share_git: false,
            share_ssh: false,
        }
    }

    #[test]
    fn cli_roots_includes_existing_main_and_sandboxes_and_skips_missing() {
        let base = temp_dir("claude-codex");
        let app_data = base.join("app-data");
        let host_home = base.join("home");

        // Claude: Main + sb-ok tồn tại, sb-gone thiếu thư mục
        let claude_main = host_home.join(".claude/projects");
        let claude_sb_ok = app_data.join("claude-sandboxes/sb-000000000001/home/.claude/projects");
        fs::create_dir_all(&claude_main).unwrap();
        fs::create_dir_all(&claude_sb_ok).unwrap();

        let claude_roots = build_cli_roots_in(
            CliKind::Claude,
            claude_main.clone(),
            &[
                account(CliKind::Claude, "sb-000000000001"),
                account(CliKind::Claude, "sb-000000000002"),
            ],
            &app_data,
            &host_home,
        );
        assert_eq!(claude_roots.len(), 2);
        assert_eq!(claude_roots[0], CliRoot::main(claude_main));
        assert_eq!(
            claude_roots[1],
            CliRoot::sandbox("sb-000000000001", claude_sb_ok)
        );
        assert_eq!(claude_roots[0].index_key("s1"), "s1");
        assert_eq!(claude_roots[1].index_key("s1"), "sb-000000000001::s1");

        // Codex: Main thiếu bị bỏ qua, chỉ giữ sb-ok tồn tại
        let codex_main = host_home.join(".codex");
        let codex_sb_ok = app_data.join("codex-sandboxes/sb-aaaaaaaaaaaa/home/.codex");
        fs::create_dir_all(&codex_sb_ok).unwrap();

        let codex_roots = build_cli_roots_in(
            CliKind::Codex,
            codex_main,
            &[
                account(CliKind::Codex, "sb-aaaaaaaaaaaa"),
                account(CliKind::Codex, "sb-bbbbbbbbbbbb"),
                account(CliKind::Codex, "../bad-id"),
            ],
            &app_data,
            &host_home,
        );
        assert_eq!(codex_roots.len(), 1);
        assert_eq!(
            codex_roots[0],
            CliRoot::sandbox("sb-aaaaaaaaaaaa", codex_sb_ok)
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn resolve_cli_root_prefers_linked_account_and_skips_missing() {
        let base = temp_dir("resolve");
        let main_dir = base.join("main");
        let sb_dir = base.join("sb");
        let gone_dir = base.join("gone");
        fs::create_dir_all(&main_dir).unwrap();
        fs::create_dir_all(&sb_dir).unwrap();

        let roots = vec![
            CliRoot::main(main_dir.clone()),
            CliRoot::sandbox("sb-1", sb_dir.clone()),
            CliRoot::sandbox("sb-gone", gone_dir),
        ];

        let chosen = resolve_cli_root_in(&roots, Some("sb-1"), |_| true).unwrap();
        assert_eq!(chosen.account_id.as_deref(), Some("sb-1"));

        let fallback = resolve_cli_root_in(&roots, Some("sb-gone"), |_| true).unwrap();
        assert!(fallback.is_main());

        let only_sb = resolve_cli_root_in(&roots, None, |r| !r.is_main()).unwrap();
        assert_eq!(only_sb.account_id.as_deref(), Some("sb-1"));

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn scanner_cli_same_id_in_main_and_sandbox() {
        use crate::infra::store;
        use serde_json::json;
        use std::io::Write;

        // DB và cache dùng OnceLock. Chạy trong tiến trình riêng để không
        // thay HOME hoặc đụng chỉ mục của các test khác.
        const CHILD: &str = "MUOP_SCANNER_CLI_ROOTS_TEST";
        if std::env::var_os(CHILD).is_none() {
            let home = temp_dir("integration");
            let status = Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "scanner::cli_roots_tests::scanner_cli_same_id_in_main_and_sandbox",
                ])
                .env(CHILD, &home)
                .env("HOME", &home)
                .env("TMPDIR", &home)
                .env("MUOP_ISOLATED", "1")
                .env("CODEX_HOME", home.join(".codex"))
                .status()
                .unwrap();
            fs::remove_dir_all(home).unwrap();
            assert!(status.success());
            return;
        }
        let active = HashMap::new();
        let sb = "sb-0123456789ab";
        let ts = "2026-12-28T10:00:00Z";
        let mut tracker = init_session_change_tracker();
        for (kind, id, index_kind) in [
            (CliKind::Claude, "claude-same-id", "claude"),
            (
                CliKind::Codex,
                "01a29d4c-34dd-7771-be86-4163df6ed0e6",
                "codex",
            ),
        ] {
            store::save_cli_sandbox_account(&account(kind, sb)).unwrap();
            refresh_roots(); // trước khi CLI tạo thư mục lần đầu
            let write = |account, label: &str, tokens: u64, effort: &str| {
                let (path, records) = match kind {
                    CliKind::Claude => (
                        crate::claude::code::projects_dir_for(account)
                            .unwrap()
                            .join(format!("project/{id}.jsonl")),
                        vec![
                            json!({"timestamp":ts,"type":"user","message":{"role":"user","content":label}}),
                        ],
                    ),
                    CliKind::Codex => (
                        codex_rollout::codex_home_for(account)
                            .unwrap()
                            .join(format!("sessions/rollout-test-{id}.jsonl")),
                        vec![
                            json!({"timestamp":ts,"type":"turn_context","payload":{"model":"model-test","effort":effort}}),
                            json!({"timestamp":ts,"type":"event_msg","payload":{"type":"user_message","message":label}}),
                            json!({"timestamp":ts,"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":tokens}}}}),
                        ],
                    ),
                };
                fs::create_dir_all(path.parent().unwrap()).unwrap();
                let mut file = fs::File::create(&path).unwrap();
                for line in records {
                    writeln!(file, "{line}").unwrap();
                }
                path
            };
            let main_file = write(None, "Main", 111, "low");
            let sb_file = write(Some(sb), "Sandbox", 222, "high");
            let scanned = scan_all_sessions_with_accounts(&active, None, 50);
            let plain = scan_all_sessions(&active, None, 50);
            for list in [
                summarize_scanned_sessions(&scanned, &active),
                summarize_sessions(&plain, &active),
            ] {
                let rows: Vec<_> = list.iter().filter(|s| s.id == id).collect();
                assert_eq!(rows.len(), 2);
                assert_eq!(
                    (rows[0].title.as_str(), rows[0].cli_account_id.as_str()),
                    ("Main", "")
                );
                assert_eq!(
                    (rows[1].title.as_str(), rows[1].cli_account_id.as_str()),
                    ("Sandbox", sb)
                );
            }
            for root in cli_roots(kind) {
                let expected = if root.is_main() { "Main" } else { "Sandbox" };
                let detail =
                    get_single_cli_session_for_account(kind, root.account_id_str(), id, &active)
                        .unwrap();
                assert_eq!(detail.cli_account_id, root.account_id_str());
                assert_eq!(detail.session.steps[0].content, expected);
                let page = get_cli_steps_page_in_root(kind, &root, id, Some(1), 1).unwrap();
                assert_eq!(page.steps[0].content, expected);
                if kind == CliKind::Codex {
                    assert_eq!(
                        codex_rollout::session_effort_in_root(
                            &root.root,
                            root.account_id.as_deref(),
                            id
                        ),
                        if root.is_main() { "low" } else { "high" }
                    );
                }
            }
            assert_eq!(
                get_single_session_with_account(id, &active)
                    .unwrap()
                    .session
                    .title,
                "Main"
            );
            if kind == CliKind::Codex {
                assert_eq!(
                    crate::context_usage::compute(id, &active, false).total_tokens,
                    111
                );
            }
            store::set_conversation_cli_account(id, kind.provider_key(), sb).unwrap();
            let running = HashMap::from([(
                id.to_owned(),
                ChatTurnStreamState {
                    conversation_id: id.to_owned(),
                    is_running: true,
                    ..Default::default()
                },
            )]);
            let summaries = summarize_sessions(&scan_all_sessions(&running, None, 50), &running);
            let running_accounts: Vec<_> = summaries
                .iter()
                .filter(|s| s.id == id && s.is_running)
                .map(|s| s.cli_account_id.as_str())
                .collect();
            assert_eq!(running_accounts, [sb]);
            let detail = get_single_session_with_account(id, &active).unwrap();
            assert_eq!(detail.cli_account_id, sb);
            assert_eq!(detail.session.title, "Sandbox");
            assert_eq!(
                get_session_steps_page(id, None, 1).unwrap().steps[0].content,
                "Sandbox"
            );
            if kind == CliKind::Codex {
                assert_eq!(
                    crate::context_usage::compute(id, &active, false).total_tokens,
                    222
                );
            }

            assert!(detect_changed_sessions(&mut tracker)
                .changed_sessions
                .contains(&id.to_owned()));
            assert!(detect_changed_sessions(&mut tracker)
                .changed_sessions
                .is_empty());
            writeln!(
                fs::OpenOptions::new().append(true).open(&sb_file).unwrap(),
                "{{}}"
            )
            .unwrap();
            assert_eq!(detect_changed_sessions(&mut tracker).changed_sessions, [id]);
            fs::remove_file(sb_file).unwrap();
            assert!(detect_changed_sessions(&mut tracker).removed_ids.is_empty());
            assert!(get_single_session_with_account(id, &active).is_none());
            assert!(get_session_steps_page(id, None, 1).is_none());
            scan_all_sessions_with_accounts(&active, None, 50);
            assert!(store::transcript_state_get(index_kind, &format!("{sb}::{id}")).is_none());
            assert!(store::transcript_state_get(index_kind, id).is_some());
            fs::remove_file(main_file).unwrap();
            assert_eq!(detect_changed_sessions(&mut tracker).removed_ids, [id]);
        }
    }

    #[test]
    fn opencode_sessions_integrate_with_scanner_projects_and_watcher() {
        use serde_json::json;
        const CHILD: &str = "MUOP_SCANNER_OPENCODE_INT_TEST";
        if std::env::var_os(CHILD).is_none() {
            let home = temp_dir("opencode-int");
            let status = Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "scanner::cli_roots_tests::opencode_sessions_integrate_with_scanner_projects_and_watcher",
                ])
                .env(CHILD, &home)
                .env("HOME", &home)
                .env("XDG_DATA_HOME", home.join("xdg-data"))
                .env("TMPDIR", &home)
                .env("MUOP_ISOLATED", "1")
                .env("CODEX_HOME", home.join(".codex"))
                .status()
                .unwrap();
            let _ = fs::remove_dir_all(&home);
            assert!(status.success());
            return;
        }

        let active = HashMap::new();
        let mut tracker = init_session_change_tracker();
        assert!(detect_changed_sessions(&mut tracker)
            .changed_sessions
            .is_empty());

        let db_file = opencode_history::db_path();
        fs::create_dir_all(db_file.parent().unwrap()).unwrap();
        let conn = Connection::open(&db_file).unwrap();
        conn.execute_batch(
            "PRAGMA journal_mode=WAL;
             CREATE TABLE project (id TEXT PRIMARY KEY, worktree TEXT NOT NULL, name TEXT, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, sandboxes TEXT NOT NULL DEFAULT '[]');
             CREATE TABLE session_v2 (
                 id TEXT PRIMARY KEY, project_id TEXT NOT NULL, workspace_id TEXT, parent_id TEXT,
                 slug TEXT NOT NULL DEFAULT '', directory TEXT NOT NULL, path TEXT, title TEXT,
                 version TEXT NOT NULL DEFAULT '2.7.0', summary_diffs TEXT, cost REAL DEFAULT 0 NOT NULL,
                 tokens_input INTEGER DEFAULT 0 NOT NULL, tokens_output INTEGER DEFAULT 0 NOT NULL,
                 tokens_reasoning INTEGER DEFAULT 0 NOT NULL, tokens_cache_read INTEGER DEFAULT 0 NOT NULL,
                 tokens_cache_write INTEGER DEFAULT 0 NOT NULL, revert TEXT, agent TEXT, model TEXT,
                 time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, time_busy INTEGER,
                 time_idle INTEGER, idle_outcome TEXT, time_archived INTEGER
             );
             CREATE TABLE session_message (id TEXT PRIMARY KEY, session_id TEXT NOT NULL, type TEXT NOT NULL, seq INTEGER NOT NULL, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, data TEXT NOT NULL);
             CREATE TABLE session_part (message_id TEXT NOT NULL, session_id TEXT NOT NULL, ordinal INTEGER NOT NULL, type TEXT NOT NULL, call_id TEXT, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL, data TEXT NOT NULL, PRIMARY KEY (message_id, ordinal));",
        )
        .unwrap();
        conn.execute(
            "INSERT INTO project (id, worktree, name, time_created, time_updated) VALUES ('p1', '/tmp/oc-project', 'oc-project', 1798737600000, 1798737600000)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO session_v2 (id, project_id, slug, directory, title, time_created, time_updated, time_busy, time_idle, idle_outcome)
             VALUES ('ses_oc_1', 'p1', 'oc-slug', '/tmp/oc-project', 'OpenCode API wiring', 1798737650000, 1798737655000, 1798737650000, 1798737655000, 'succeeded')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO session_message (id, session_id, type, seq, time_created, time_updated, data)
             VALUES ('m1', 'ses_oc_1', 'user', 1, 1798737650000, 1798737650000, ?1)",
            rusqlite::params![json!({"text":"Wire opencode"}).to_string()],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO session_message (id, session_id, type, seq, time_created, time_updated, data)
             VALUES ('m2', 'ses_oc_1', 'assistant', 2, 1798737651000, 1798737655000, ?1)",
            rusqlite::params![json!({"time":{"created":1798737651000i64,"completed":1798737655000i64},"model":{"providerID":"opencode","id":"big-pickle","variant":"low"},"finish":"stop"}).to_string()],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO session_part (message_id, session_id, ordinal, type, call_id, time_created, time_updated, data)
             VALUES ('m2', 'ses_oc_1', 0, 'text', NULL, 1798737652000, 1798737655000, ?1)",
            rusqlite::params![json!({"type":"text","text":"Wired cleanly."}).to_string()],
        )
        .unwrap();

        let watched = detect_changed_sessions(&mut tracker);
        assert!(watched.projects_changed);
        assert!(watched.changed_sessions.contains(&"ses_oc_1".to_string()));

        let all = scan_all_sessions(&active, None, 50);
        let oc = all
            .iter()
            .find(|s| s.id == "ses_oc_1")
            .expect("opencode session");
        assert_eq!(oc.source, "opencode");
        assert_eq!(oc.title, "OpenCode API wiring");
        assert_eq!(oc.project_path, "/tmp/oc-project");
        assert_eq!(oc.project_name, "oc-project");

        let projects = discover_projects(&all);
        let proj = projects
            .iter()
            .find(|p| p.path == "/tmp/oc-project")
            .expect("opencode project");
        assert_eq!(proj.session_count, 1);

        let detail = get_single_session_with_streams("ses_oc_1", &active).unwrap();
        assert_eq!(detail.steps.len(), 2);
        assert_eq!(detail.steps[1].provider, "opencode");

        let page = get_session_steps_page("ses_oc_1", Some(1), 5).unwrap();
        assert_eq!(page.steps.len(), 1);
        assert_eq!(page.steps[0].content, "Wire opencode");
        assert!(!page.has_more);
    }
}
