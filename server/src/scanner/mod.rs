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
}
