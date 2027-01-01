//! Lưu trữ trạng thái của app trong một cơ sở dữ liệu SQLite duy nhất,
//! thay cho các file JSON/JSONL rời rạc.

use crate::models::{
    ChatSendRequest, PmEventDto, RetryConfigDto, RetryDecisionDto, ScheduledSendDto,
};
use rusqlite::{params, Connection};
use serde_json::Value;
use std::collections::HashMap;
use std::fs;
use std::path::PathBuf;
use std::sync::{Mutex, OnceLock};

/// File JSONL cũ (trước khi chuyển sang SQLite), được import một lần rồi xóa
/// File JSONL cũ (trước khi chuyển vào SQLite), nằm trong thư mục dữ liệu của server
fn legacy_agy_turn_models() -> PathBuf {
    super::paths::app_data_dir().join("agy-turn-models.jsonl")
}

static DB: OnceLock<Option<Mutex<Connection>>> = OnceLock::new();

const PM_EVENT_SCHEMA: &str = "CREATE TABLE IF NOT EXISTS pm_events (
    seq INTEGER PRIMARY KEY AUTOINCREMENT,
    parent_conversation_id TEXT NOT NULL,
    plan_id TEXT NOT NULL,
    kind TEXT NOT NULL,
    task_id TEXT NOT NULL,
    payload_json TEXT NOT NULL,
    created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_pm_events_parent_seq ON pm_events (parent_conversation_id, seq);
CREATE TABLE IF NOT EXISTS pm_event_cursor (
    parent_conversation_id TEXT PRIMARY KEY,
    acked_seq INTEGER NOT NULL
);";

/// Tài khoản agy chạy trong sandbox `bwrap` và liên kết conversation → tài khoản.
const AGY_SANDBOX_SCHEMA: &str = "CREATE TABLE IF NOT EXISTS agy_sandbox_account (
    id TEXT PRIMARY KEY,
    label TEXT NOT NULL,
    email TEXT NOT NULL DEFAULT '',
    plan TEXT NOT NULL DEFAULT '',
    created_at TEXT NOT NULL,
    enabled INTEGER NOT NULL DEFAULT 1,
    share_git INTEGER NOT NULL DEFAULT 0,
    share_ssh INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS conversation_agy_account (
    conversation_id TEXT PRIMARY KEY,
    account_id TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_conversation_agy_account_account
    ON conversation_agy_account (account_id);";

/// Tài khoản Claude/Codex chạy trong sandbox `bwrap` và liên kết conversation → (provider, tài khoản).
const CLI_SANDBOX_SCHEMA: &str = "CREATE TABLE IF NOT EXISTS cli_sandbox_account (
    provider TEXT NOT NULL,
    id TEXT NOT NULL,
    label TEXT NOT NULL,
    created_at TEXT NOT NULL,
    share_git INTEGER NOT NULL DEFAULT 0,
    share_ssh INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (provider, id)
);
CREATE TABLE IF NOT EXISTS conversation_cli_account (
    conversation_id TEXT PRIMARY KEY,
    provider TEXT NOT NULL,
    account_id TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_conversation_cli_account_provider_account
    ON conversation_cli_account (provider, account_id);";

fn db_path() -> PathBuf {
    super::paths::db_path()
}

fn open() -> Option<Connection> {
    let path = db_path();
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).ok()?;
    }
    let conn = Connection::open(&path).ok()?;
    conn.execute_batch(
        "PRAGMA journal_mode=WAL;
         CREATE TABLE IF NOT EXISTS agy_turn_models (
             id INTEGER PRIMARY KEY AUTOINCREMENT,
             conversation_id TEXT NOT NULL,
             started_at TEXT NOT NULL,
             model TEXT NOT NULL
         );
         CREATE INDEX IF NOT EXISTS idx_agy_turn_models_conv
             ON agy_turn_models (conversation_id);
         CREATE TABLE IF NOT EXISTS conversation_models (
             conversation_id TEXT PRIMARY KEY,
             model TEXT NOT NULL,
             updated_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS conversation_projects (
             conversation_id TEXT PRIMARY KEY,
             project_name TEXT NOT NULL,
             project_path TEXT NOT NULL,
             updated_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS hidden_conversations (
             conversation_id TEXT PRIMARY KEY,
             hidden_at TEXT NOT NULL,
             title TEXT NOT NULL DEFAULT '',
             project_name TEXT NOT NULL DEFAULT '',
             project_path TEXT NOT NULL DEFAULT '',
             source TEXT NOT NULL DEFAULT ''
         );
         CREATE TABLE IF NOT EXISTS hidden_projects (
             project_name TEXT PRIMARY KEY,
             hidden_at TEXT NOT NULL,
             project_path TEXT NOT NULL DEFAULT '',
             session_count INTEGER NOT NULL DEFAULT 0
         );
         CREATE TABLE IF NOT EXISTS conversation_titles (
             conversation_id TEXT PRIMARY KEY,
             title TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS conversation_pins (
             conversation_id TEXT PRIMARY KEY,
             pinned_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS project_pins (
             project_name TEXT PRIMARY KEY,
             pinned_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS transcript_meta (
             kind TEXT NOT NULL,
             conversation_id TEXT NOT NULL,
             fingerprint TEXT NOT NULL,
             meta_json TEXT NOT NULL,
             updated_at TEXT NOT NULL,
             PRIMARY KEY (kind, conversation_id)
         );
         CREATE TABLE IF NOT EXISTS child_parsed_cache (
             conversation_id TEXT PRIMARY KEY,
             fingerprint TEXT NOT NULL,
             parsed_json TEXT NOT NULL,
             updated_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS transcript_state (
             kind TEXT NOT NULL,
             conversation_id TEXT NOT NULL,
             state_json TEXT NOT NULL,
             PRIMARY KEY (kind, conversation_id)
         );
         CREATE TABLE IF NOT EXISTS claude_transcript_lines (
             conversation_id TEXT NOT NULL,
             step_index INTEGER NOT NULL,
             byte_offset INTEGER NOT NULL,
             byte_len INTEGER NOT NULL,
             input_tokens INTEGER NOT NULL,
             output_tokens INTEGER NOT NULL,
             cache_tokens INTEGER NOT NULL,
             model TEXT NOT NULL DEFAULT '',
             model_effort TEXT NOT NULL DEFAULT '',
             PRIMARY KEY (conversation_id, step_index)
         );
         CREATE TABLE IF NOT EXISTS agy_transcript_lines (
             conversation_id TEXT NOT NULL,
             seq INTEGER NOT NULL,
             step_index INTEGER NOT NULL,
             byte_offset INTEGER NOT NULL,
             byte_len INTEGER NOT NULL,
             PRIMARY KEY (conversation_id, seq)
         );
         CREATE TABLE IF NOT EXISTS codex_transcript_lines (
             conversation_id TEXT NOT NULL,
             step_index INTEGER NOT NULL,
             byte_offset INTEGER NOT NULL,
             byte_len INTEGER NOT NULL,
             model TEXT NOT NULL DEFAULT '',
             model_effort TEXT NOT NULL DEFAULT '',
             PRIMARY KEY (conversation_id, step_index)
         );
         CREATE TABLE IF NOT EXISTS opencode_transcript_lines (
             conversation_id TEXT NOT NULL,
             step_index INTEGER NOT NULL,
             message_id TEXT NOT NULL,
             part_ordinal INTEGER NOT NULL,
             msg_seq INTEGER NOT NULL,
             model TEXT NOT NULL DEFAULT '',
             model_effort TEXT NOT NULL DEFAULT '',
             PRIMARY KEY (conversation_id, step_index)
         );
         CREATE TABLE IF NOT EXISTS conversation_context (
             conversation_id TEXT PRIMARY KEY,
             model_id TEXT NOT NULL,
             context_tokens INTEGER NOT NULL,
             max_context_tokens INTEGER NOT NULL,
             conversation_updated_at TEXT NOT NULL,
             source TEXT NOT NULL,
             updated_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS ssh_hosts (
             id INTEGER PRIMARY KEY AUTOINCREMENT,
             name TEXT NOT NULL,
             host TEXT NOT NULL,
             port INTEGER NOT NULL DEFAULT 22,
             username TEXT NOT NULL,
             password TEXT NOT NULL DEFAULT '',
             private_key TEXT NOT NULL DEFAULT '',
             updated_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS lsp_settings (
             language TEXT PRIMARY KEY,
             path TEXT NOT NULL,
             updated_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS running_turns (
             conversation_id TEXT PRIMARY KEY,
             provider TEXT NOT NULL,
             pid INTEGER NOT NULL,
             start_ticks INTEGER NOT NULL,
             cwd TEXT NOT NULL,
             started_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS cut_short_turns (
             conversation_id TEXT PRIMARY KEY,
             detected_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS claude_muop_conversations (
             conversation_id TEXT PRIMARY KEY,
             first_seen_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS app_settings (
             key TEXT PRIMARY KEY,
             value TEXT NOT NULL,
             updated_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS agy_account (
             id INTEGER PRIMARY KEY CHECK (id = 1),
             email TEXT NOT NULL,
             plan TEXT NOT NULL,
             quota_json TEXT NOT NULL,
             updated_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS conversation_retry_config (
             conversation_id TEXT PRIMARY KEY,
             enabled INTEGER NOT NULL,
             prompt TEXT NOT NULL,
             max_attempts INTEGER NOT NULL,
             interval_minutes INTEGER NOT NULL,
             use_quota_reset INTEGER NOT NULL,
             updated_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS scheduled_sends (
             id TEXT PRIMARY KEY,
             conversation_id TEXT NOT NULL,
             project_path TEXT NOT NULL,
             model TEXT NOT NULL,
             agent_name TEXT NOT NULL,
             prompt TEXT NOT NULL,
             run_at TEXT NOT NULL,
             created_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS retry_decisions (
             conversation_id TEXT PRIMARY KEY,
             provider TEXT NOT NULL,
             reason TEXT NOT NULL,
             attempt INTEGER NOT NULL,
             max_attempts INTEGER NOT NULL,
             request_json TEXT NOT NULL,
             created_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS chat_client_messages (
             client_id TEXT PRIMARY KEY,
             conversation_id TEXT NOT NULL,
             created_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS retry_waiting (
             conversation_id TEXT PRIMARY KEY,
             data TEXT NOT NULL,
             updated_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS model_context_limits (
             model_id TEXT PRIMARY KEY,
             limit_tokens INTEGER NOT NULL,
             source TEXT NOT NULL,
             updated_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS zalo_groups (
             chat_id TEXT PRIMARY KEY,
             title TEXT NOT NULL DEFAULT '',
             folder_path TEXT NOT NULL DEFAULT '',
             conversation_id TEXT NOT NULL DEFAULT '',
             selected_user_id TEXT NOT NULL DEFAULT '',
             created_at TEXT NOT NULL,
             updated_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS local_handoffs (
             src_conversation_id TEXT NOT NULL,
             target_provider TEXT NOT NULL,
             target_conversation_id TEXT NOT NULL,
             src_synced_step INTEGER NOT NULL DEFAULT -1,
             created_at TEXT NOT NULL,
             updated_at TEXT NOT NULL,
             PRIMARY KEY (src_conversation_id, target_provider)
         );
         CREATE TABLE IF NOT EXISTS conversation_threads (
             conversation_id TEXT PRIMARY KEY,
             thread_id TEXT NOT NULL,
             provider TEXT NOT NULL,
             is_active INTEGER NOT NULL DEFAULT 0,
             created_at TEXT NOT NULL
         );
         CREATE INDEX IF NOT EXISTS idx_conversation_threads_thread ON conversation_threads (thread_id);
         CREATE TABLE IF NOT EXISTS zalo_webhook_events (
             id INTEGER PRIMARY KEY AUTOINCREMENT,
             received_at TEXT NOT NULL,
             authorized INTEGER NOT NULL,
             event_name TEXT NOT NULL,
             chat_id TEXT NOT NULL,
             from_id TEXT NOT NULL,
             outcome TEXT NOT NULL,
             payload_json TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS zalo_pending_replies (
             client_id TEXT PRIMARY KEY,
             chat_id TEXT NOT NULL,
             project TEXT NOT NULL DEFAULT '',
             footer TEXT NOT NULL DEFAULT '',
             conversation_id TEXT NOT NULL DEFAULT '',
             created_at TEXT NOT NULL
         );
         CREATE INDEX IF NOT EXISTS idx_zalo_pending_conversation ON zalo_pending_replies (conversation_id);
         CREATE TABLE IF NOT EXISTS zalo_user_permissions (
             user_id TEXT PRIMARY KEY,
             allowed INTEGER NOT NULL DEFAULT 0,
             updated_at TEXT NOT NULL DEFAULT ''
         );
         INSERT OR IGNORE INTO zalo_user_permissions (user_id, allowed, updated_at)
             SELECT DISTINCT selected_user_id, 1, '' FROM zalo_groups WHERE selected_user_id != '';
         CREATE TABLE IF NOT EXISTS zalo_group_users (
             chat_id TEXT NOT NULL,
             user_id TEXT NOT NULL,
             display_name TEXT NOT NULL DEFAULT '',
             message_count INTEGER NOT NULL DEFAULT 0,
             last_seen TEXT NOT NULL,
             PRIMARY KEY (chat_id, user_id)
         );
         CREATE TABLE IF NOT EXISTS telegram_users (
             user_id TEXT PRIMARY KEY,
             username TEXT NOT NULL DEFAULT '',
             display_name TEXT NOT NULL DEFAULT '',
             allowed INTEGER NOT NULL DEFAULT 0,
             message_count INTEGER NOT NULL DEFAULT 0,
             last_seen TEXT NOT NULL DEFAULT '',
             conversation_id TEXT NOT NULL DEFAULT '',
             project_dir TEXT NOT NULL DEFAULT '',
             project_list TEXT NOT NULL DEFAULT '[]',
             conversation_list TEXT NOT NULL DEFAULT '[]',
             model_list TEXT NOT NULL DEFAULT '[]',
             last_list_kind TEXT NOT NULL DEFAULT '',
             list_page INTEGER NOT NULL DEFAULT 1,
             updated_at TEXT NOT NULL DEFAULT ''
         );
         CREATE TABLE IF NOT EXISTS telegram_pending_replies (
             client_id TEXT PRIMARY KEY,
             chat_id TEXT NOT NULL,
             project TEXT NOT NULL DEFAULT '',
             footer TEXT NOT NULL DEFAULT '',
             conversation_id TEXT NOT NULL DEFAULT '',
             created_at TEXT NOT NULL
         );
         CREATE INDEX IF NOT EXISTS idx_telegram_pending_conversation ON telegram_pending_replies (conversation_id);
         CREATE TABLE IF NOT EXISTS telegram_questions (
             id INTEGER PRIMARY KEY AUTOINCREMENT,
             chat_id TEXT NOT NULL,
             client_id TEXT NOT NULL,
             conversation_id TEXT NOT NULL DEFAULT '',
             source TEXT NOT NULL,
             specs_json TEXT NOT NULL,
             answers_json TEXT NOT NULL DEFAULT '[]',
             message_id INTEGER NOT NULL DEFAULT 0,
             status TEXT NOT NULL DEFAULT 'open',
             created_at TEXT NOT NULL,
             model TEXT NOT NULL DEFAULT '',
             project_path TEXT NOT NULL DEFAULT ''
         );
         CREATE INDEX IF NOT EXISTS idx_telegram_questions_chat ON telegram_questions (chat_id, status);
         CREATE TABLE IF NOT EXISTS telegram_webhook_events (
             id INTEGER PRIMARY KEY AUTOINCREMENT,
             received_at TEXT NOT NULL,
             authorized INTEGER NOT NULL,
             event_name TEXT NOT NULL,
             chat_id TEXT NOT NULL,
             from_id TEXT NOT NULL,
             outcome TEXT NOT NULL,
             payload_json TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS conversation_pm_state (
             conversation_id TEXT PRIMARY KEY,
             enabled INTEGER NOT NULL DEFAULT 0,
             last_context_hash TEXT NOT NULL DEFAULT '',
             last_snapshot_json TEXT NOT NULL DEFAULT '',
             last_provider TEXT NOT NULL DEFAULT '',
             updated_at TEXT NOT NULL
         );
         CREATE TABLE IF NOT EXISTS delegated_tasks (
             task_id TEXT PRIMARY KEY,
             root_conversation_id TEXT NOT NULL,
             parent_conversation_id TEXT NOT NULL,
             parent_member_source TEXT NOT NULL DEFAULT '',
             parent_step_index INTEGER NOT NULL DEFAULT 0,
             depth INTEGER NOT NULL DEFAULT 1,
             child_conversation_id TEXT NOT NULL UNIQUE,
             child_provider TEXT NOT NULL,
             requested_model TEXT NOT NULL DEFAULT '',
             assigned_model TEXT NOT NULL,
             title TEXT NOT NULL,
             role TEXT NOT NULL DEFAULT 'worker',
             prompt_brief TEXT NOT NULL,
             project_path TEXT NOT NULL,
             status TEXT NOT NULL,
             summary TEXT NOT NULL DEFAULT '',
             error TEXT NOT NULL DEFAULT '',
             fallback_attempts INTEGER NOT NULL DEFAULT 0,
             fallback_history_json TEXT NOT NULL DEFAULT '[]',
             retries_used INTEGER NOT NULL DEFAULT 0,
             spawned_at TEXT NOT NULL,
             finished_at TEXT,
             updated_at TEXT NOT NULL
         );
         CREATE INDEX IF NOT EXISTS idx_delegated_root ON delegated_tasks (root_conversation_id);
         CREATE INDEX IF NOT EXISTS idx_delegated_parent ON delegated_tasks (parent_conversation_id);
         CREATE INDEX IF NOT EXISTS idx_delegated_child ON delegated_tasks (child_conversation_id);
         CREATE TABLE IF NOT EXISTS pm_plans (
             plan_id TEXT PRIMARY KEY,
             root_conversation_id TEXT NOT NULL,
             parent_conversation_id TEXT NOT NULL,
             status TEXT NOT NULL,
             plan_json TEXT NOT NULL,
             created_at TEXT NOT NULL,
             updated_at TEXT NOT NULL
         );
         CREATE INDEX IF NOT EXISTS idx_pm_plans_root ON pm_plans (root_conversation_id, updated_at DESC);",
    )
    .ok()?;
    conn.execute_batch(PM_EVENT_SCHEMA).ok()?;
    conn.execute_batch(AGY_SANDBOX_SCHEMA).ok()?;
    conn.execute_batch(CLI_SANDBOX_SCHEMA).ok()?;
    migrate_schema(&conn);
    import_legacy_agy_turn_models(&conn);
    seed_claude_context_limits(&conn);
    // Database chứa mật khẩu và SSH key: chỉ người dùng hiện tại được đọc/ghi
    restrict_file_permissions(&path);
    Some(conn)
}

/// Nâng cấp bảng đã tồn tại từ phiên bản cũ: `CREATE TABLE IF NOT EXISTS` không thêm cột mới vào bảng có sẵn.
/// Thiếu bước này thì mọi truy vấn dùng cột mới đều lỗi âm thầm (đã gặp với bảng `hidden_*`).
/// Cột thêm sau khi bảng `chat_client_messages` ra đời. Dòng cũ (không có `status`) là lượt đã được nhận.
const CLIENT_MESSAGE_EXTRA_COLUMNS: &[(&str, &str)] = &[
    ("fingerprint", "TEXT NOT NULL DEFAULT ''"),
    ("prompt_digest", "TEXT NOT NULL DEFAULT ''"),
    ("status", "TEXT NOT NULL DEFAULT 'accepted'"),
    ("error", "TEXT NOT NULL DEFAULT ''"),
    ("source", "TEXT NOT NULL DEFAULT ''"),
    ("delivery", "TEXT NOT NULL DEFAULT ''"),
    ("project_path", "TEXT NOT NULL DEFAULT ''"),
    ("boot_id", "TEXT NOT NULL DEFAULT ''"),
    ("updated_at", "TEXT NOT NULL DEFAULT ''"),
];

/// Cột thêm sau khi bảng `agy_sandbox_account` ra đời (chia sẻ git/ssh tùy chọn, mặc định tắt).
const AGY_SANDBOX_EXTRA_COLUMNS: &[(&str, &str)] = &[
    ("share_git", "INTEGER NOT NULL DEFAULT 0"),
    ("share_ssh", "INTEGER NOT NULL DEFAULT 0"),
];

/// Cột tùy chọn trên bảng `cli_sandbox_account` (migration idempotent giống agy).
const CLI_SANDBOX_EXTRA_COLUMNS: &[(&str, &str)] = &[
    ("share_git", "INTEGER NOT NULL DEFAULT 0"),
    ("share_ssh", "INTEGER NOT NULL DEFAULT 0"),
];

fn migrate_schema(conn: &Connection) {
    add_missing_columns(conn, "agy_sandbox_account", AGY_SANDBOX_EXTRA_COLUMNS);
    add_missing_columns(conn, "cli_sandbox_account", CLI_SANDBOX_EXTRA_COLUMNS);
    let _ = conn.execute(
        "CREATE INDEX IF NOT EXISTS idx_conversation_cli_account_provider_account
         ON conversation_cli_account (provider, account_id)",
        [],
    );
    add_missing_columns(conn, "chat_client_messages", CLIENT_MESSAGE_EXTRA_COLUMNS);
    let _ = conn.execute(
        "CREATE INDEX IF NOT EXISTS idx_chat_client_messages_conversation
         ON chat_client_messages (conversation_id)",
        [],
    );
    add_missing_columns(
        conn,
        "claude_transcript_lines",
        &[
            ("model", "TEXT NOT NULL DEFAULT ''"),
            ("model_effort", "TEXT NOT NULL DEFAULT ''"),
        ],
    );
    add_missing_columns(
        conn,
        "codex_transcript_lines",
        &[("model_effort", "TEXT NOT NULL DEFAULT ''")],
    );
    add_missing_columns(
        conn,
        "delegated_tasks",
        &[("retries_used", "INTEGER NOT NULL DEFAULT 0")],
    );
    add_missing_columns(
        conn,
        "telegram_users",
        &[("last_bot_message_id", "INTEGER NOT NULL DEFAULT 0")],
    );
    add_missing_columns(
        conn,
        "telegram_pending_replies",
        &[
            ("placeholder_message_id", "INTEGER NOT NULL DEFAULT 0"),
            ("model", "TEXT NOT NULL DEFAULT ''"),
            ("project_path", "TEXT NOT NULL DEFAULT ''"),
        ],
    );
    add_missing_columns(
        conn,
        "zalo_pending_replies",
        &[("model", "TEXT NOT NULL DEFAULT ''")],
    );
    add_missing_columns(
        conn,
        "zalo_groups",
        &[
            ("chat_type", "TEXT NOT NULL DEFAULT 'GROUP'"),
            ("project_dir", "TEXT NOT NULL DEFAULT ''"),
            ("project_list", "TEXT NOT NULL DEFAULT '[]'"),
            ("last_list_kind", "TEXT NOT NULL DEFAULT ''"),
            ("conversation_list", "TEXT NOT NULL DEFAULT '[]'"),
            ("model_list", "TEXT NOT NULL DEFAULT '[]'"),
            ("list_page", "INTEGER NOT NULL DEFAULT 1"),
        ],
    );
    add_missing_columns(
        conn,
        "hidden_conversations",
        &[
            ("title", "TEXT NOT NULL DEFAULT ''"),
            ("project_name", "TEXT NOT NULL DEFAULT ''"),
            ("project_path", "TEXT NOT NULL DEFAULT ''"),
            ("source", "TEXT NOT NULL DEFAULT ''"),
        ],
    );
    add_missing_columns(
        conn,
        "hidden_projects",
        &[
            ("project_path", "TEXT NOT NULL DEFAULT ''"),
            ("session_count", "INTEGER NOT NULL DEFAULT 0"),
        ],
    );
    // Cầu nối giữa hai máy đã bỏ: xóa dữ liệu liên kết còn sót từ bản cũ
    let _ = conn.execute("DROP TABLE IF EXISTS bridge_continuations", []);
    let _ = conn.execute("DELETE FROM app_settings WHERE key = 'bridge_peer_url'", []);
}

/// Thêm các cột còn thiếu vào một bảng (không đụng cột đã có)
fn add_missing_columns(conn: &Connection, table: &str, columns: &[(&str, &str)]) {
    let existing: std::collections::HashSet<String> = conn
        .prepare(&format!("PRAGMA table_info({table})"))
        .ok()
        .and_then(|mut stmt| {
            stmt.query_map([], |r| r.get::<_, String>(1))
                .ok()
                .map(|rows| rows.flatten().collect())
        })
        .unwrap_or_default();
    for (name, ddl) in columns {
        if !existing.contains(*name) {
            let _ = conn.execute(&format!("ALTER TABLE {table} ADD COLUMN {name} {ddl}"), []);
        }
    }
}

fn restrict_file_permissions(path: &std::path::Path) {
    use std::os::unix::fs::PermissionsExt;
    for p in [
        path.to_path_buf(),
        path.with_extension("db-wal"),
        path.with_extension("db-shm"),
    ] {
        if p.exists() {
            let _ = fs::set_permissions(&p, fs::Permissions::from_mode(0o600));
        }
    }
}

/// Giới hạn context mặc định của model Claude CLI (tài liệu Anthropic: Opus/Sonnet/Haiku 5.5 đều 1M).
/// Chỉ thêm nếu chưa có, nên giá trị sửa tay (`manual`) không bị ghi đè.
fn seed_claude_context_limits(conn: &Connection) {
    let now = chrono::Utc::now().to_rfc3339();
    for id in ["claude-sonnet-5-5", "claude-opus-5-5", "claude-haiku-5-5"] {
        let _ = conn.execute(
            "INSERT OR IGNORE INTO model_context_limits (model_id, limit_tokens, source, updated_at)
             VALUES (?1, ?2, 'seed', ?3)",
            params![format!("claude-cli:{id}"), 1_000_000i64, now],
        );
    }
}

/// Import file JSONL cũ vào bảng rồi xóa file (chỉ chạy khi file còn tồn tại)
fn import_legacy_agy_turn_models(conn: &Connection) {
    let Ok(content) = fs::read_to_string(legacy_agy_turn_models()) else {
        return;
    };
    for line in content.lines() {
        let Ok(v) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let (Some(cid), Some(started), Some(model)) = (
            v.get("conversation_id").and_then(Value::as_str),
            v.get("started_at").and_then(Value::as_str),
            v.get("model").and_then(Value::as_str),
        ) else {
            continue;
        };
        let _ = conn.execute(
            "INSERT INTO agy_turn_models (conversation_id, started_at, model) VALUES (?1, ?2, ?3)",
            params![cid, started, model],
        );
    }
    let _ = fs::remove_file(legacy_agy_turn_models());
}

/// Chạy một truy vấn trên kết nối dùng chung. Trả None nếu DB không mở được hoặc truy vấn lỗi.
fn with_db<T>(f: impl FnOnce(&Connection) -> Option<T>) -> Option<T> {
    let cell = DB.get_or_init(|| open().map(Mutex::new));
    let guard = cell.as_ref()?.lock().ok()?;
    f(&guard)
}

/// Một lượt chat đang chạy do server này khởi chạy, để nhận lại sau khi server restart
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RunningTurnRow {
    pub conversation_id: String,
    pub provider: String,
    pub pid: u32,
    /// Thời điểm bắt đầu của tiến trình (`starttime` trong `/proc/<pid>/stat`), để nhận diện pid bị tái sử dụng
    pub start_ticks: u64,
    pub cwd: String,
    pub started_at: String,
}

/// Ghi (hoặc thay) bản ghi lượt đang chạy của một conversation
pub fn upsert_running_turn(row: &RunningTurnRow) {
    with_db(|c| {
        c.execute(
            "INSERT OR REPLACE INTO running_turns
                (conversation_id, provider, pid, start_ticks, cwd, started_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![
                row.conversation_id,
                row.provider,
                row.pid as i64,
                row.start_ticks as i64,
                row.cwd,
                row.started_at
            ],
        )
        .ok()
    });
}

/// Xóa bản ghi lượt đang chạy khi lượt kết thúc
pub fn delete_running_turn(conversation_id: &str) {
    with_db(|c| {
        c.execute(
            "DELETE FROM running_turns WHERE conversation_id = ?1",
            params![conversation_id],
        )
        .ok()
    });
}

/// Tất cả lượt đang được ghi nhận là chạy
pub fn list_running_turns() -> Vec<RunningTurnRow> {
    with_db(|c| {
        let mut stmt = c
            .prepare(
                "SELECT conversation_id, provider, pid, start_ticks, cwd, started_at FROM running_turns",
            )
            .ok()?;
        let rows = stmt
            .query_map([], |r| {
                Ok(RunningTurnRow {
                    conversation_id: r.get(0)?,
                    provider: r.get(1)?,
                    pid: r.get::<_, i64>(2)? as u32,
                    start_ticks: r.get::<_, i64>(3)? as u64,
                    cwd: r.get(4)?,
                    started_at: r.get(5)?,
                })
            })
            .ok()?;
        Some(rows.filter_map(Result::ok).collect())
    })
    .unwrap_or_default()
}

/// Đánh dấu lượt agy do server chạy đã bị cắt: tiến trình đã kết thúc khi server đang tắt
pub fn mark_cut_short_turn(conversation_id: &str) {
    with_db(|c| {
        c.execute(
            "INSERT OR REPLACE INTO cut_short_turns (conversation_id, detected_at) VALUES (?1, ?2)",
            params![conversation_id, chrono::Utc::now().to_rfc3339()],
        )
        .ok()
    });
}

/// Bỏ dấu "bị cắt" khi một lượt mới bắt đầu trên conversation đó
pub fn clear_cut_short_turn(conversation_id: &str) {
    with_db(|c| {
        c.execute(
            "DELETE FROM cut_short_turns WHERE conversation_id = ?1",
            params![conversation_id],
        )
        .ok()
    });
}

/// Các conversation có lượt agy bị cắt chưa được thay thế bằng lượt mới
pub fn cut_short_turns() -> std::collections::HashSet<String> {
    with_db(|c| {
        let mut stmt = c
            .prepare("SELECT conversation_id FROM cut_short_turns")
            .ok()?;
        let rows = stmt.query_map([], |r| r.get::<_, String>(0)).ok()?;
        Some(rows.filter_map(Result::ok).collect())
    })
    .unwrap_or_default()
}

/// Đánh dấu một conversation Claude do chính server này chạy. Chỉ các conversation này mới
/// có thể kết luận là lượt bị gián đoạn khi server khởi động lại; phiên tương tác thì không.
pub fn mark_claude_muop_conversation(conversation_id: &str) {
    if conversation_id.is_empty() {
        return;
    }
    with_db(|c| {
        c.execute(
            "INSERT OR IGNORE INTO claude_muop_conversations (conversation_id, first_seen_at) VALUES (?1, ?2)",
            params![conversation_id, chrono::Utc::now().to_rfc3339()],
        )
        .ok()
    });
}

/// Tập các conversation Claude do server này đã chạy
pub fn claude_muop_conversations() -> std::collections::HashSet<String> {
    with_db(|c| {
        let mut stmt = c
            .prepare("SELECT conversation_id FROM claude_muop_conversations")
            .ok()?;
        let rows = stmt.query_map([], |r| r.get::<_, String>(0)).ok()?;
        Some(rows.filter_map(Result::ok).collect())
    })
    .unwrap_or_default()
}

/// Ghi model đã dùng cho một lượt agy (transcript của agy không lưu model)
pub fn record_agy_turn_model(conversation_id: &str, started_at: &str, model: &str) {
    if model.is_empty() {
        return;
    }
    with_db(|c| {
        c.execute(
            "INSERT INTO agy_turn_models (conversation_id, started_at, model) VALUES (?1, ?2, ?3)",
            params![conversation_id, started_at, model],
        )
        .ok()
    });
}

/// Các lượt agy của một conversation: (thời điểm bắt đầu RFC3339, model)
pub fn agy_turn_models(conversation_id: &str) -> Vec<(String, String)> {
    with_db(|c| {
        let mut stmt = c
            .prepare("SELECT started_at, model FROM agy_turn_models WHERE conversation_id = ?1")
            .ok()?;
        let rows = stmt
            .query_map(params![conversation_id], |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
            })
            .ok()?;
        Some(rows.filter_map(Result::ok).collect())
    })
    .unwrap_or_default()
}

/// Lưu model người dùng đã chọn cho một conversation (ghi đè nếu đã có)
pub fn set_conversation_model(conversation_id: &str, model: &str) -> bool {
    with_db(|c| {
        c.execute(
            "INSERT INTO conversation_models (conversation_id, model, updated_at)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(conversation_id) DO UPDATE SET
                 model = excluded.model,
                 updated_at = excluded.updated_at",
            params![conversation_id, model, chrono::Utc::now().to_rfc3339()],
        )
        .ok()
    })
    .is_some()
}

/// Ghi project mà lượt của conversation chạy: tên project gốc và đường dẫn nơi agent làm việc.
/// Dùng để nhóm conversation đúng project (agy không lưu thư mục làm việc).
pub fn set_conversation_project(
    conversation_id: &str,
    project_name: &str,
    project_path: &str,
) -> bool {
    with_db(|c| {
        c.execute(
            "INSERT INTO conversation_projects (conversation_id, project_name, project_path, updated_at)
             VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT(conversation_id) DO UPDATE SET
                 project_name = excluded.project_name,
                 project_path = excluded.project_path,
                 updated_at = excluded.updated_at",
            params![
                conversation_id,
                project_name,
                project_path,
                chrono::Utc::now().to_rfc3339()
            ],
        )
        .ok()
    })
    .is_some()
}

/// Metadata transcript đã lưu của một conversation: (dấu vết file, JSON). None nếu chưa có.
pub fn transcript_meta_get(kind: &str, conversation_id: &str) -> Option<(String, String)> {
    with_db(|c| {
        c.query_row(
            "SELECT fingerprint, meta_json FROM transcript_meta WHERE kind = ?1 AND conversation_id = ?2",
            params![kind, conversation_id],
            |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)),
        )
        .ok()
    })
}

/// Ghi (hoặc thay) metadata transcript của một conversation
pub fn transcript_meta_set(
    kind: &str,
    conversation_id: &str,
    fingerprint: &str,
    meta_json: &str,
) -> bool {
    with_db(|c| {
        c.execute(
            "INSERT INTO transcript_meta (kind, conversation_id, fingerprint, meta_json, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(kind, conversation_id) DO UPDATE SET
                 fingerprint = excluded.fingerprint,
                 meta_json = excluded.meta_json,
                 updated_at = excluded.updated_at",
            params![
                kind,
                conversation_id,
                fingerprint,
                meta_json,
                chrono::Utc::now().to_rfc3339()
            ],
        )
        .ok()
    })
    .is_some()
}

/// Có trạng thái parser đã lưu cho conversation này không (không đọc nội dung)
pub fn transcript_state_exists(kind: &str, conversation_id: &str) -> bool {
    with_db(|c| {
        c.query_row(
            "SELECT 1 FROM transcript_state WHERE kind = ?1 AND conversation_id = ?2",
            params![kind, conversation_id],
            |_| Ok(()),
        )
        .ok()
    })
    .is_some()
}

/// Trạng thái parser đã lưu của một conversation (JSON), None nếu chưa có
/// Transcript con đã parse (JSON của `ParsedTranscript`) cùng dấu vết (`mtime+độ dài`) lúc parse.
/// Lane của lượt cha đọc từ đây thay vì parse lại mỗi lần mở chi tiết.
pub fn child_parsed_get(conversation_id: &str) -> Option<(String, String)> {
    with_db(|c| {
        c.query_row(
            "SELECT fingerprint, parsed_json FROM child_parsed_cache WHERE conversation_id = ?1",
            params![conversation_id],
            |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)),
        )
        .ok()
    })
}

pub fn child_parsed_set(conversation_id: &str, fingerprint: &str, parsed_json: &str) -> bool {
    with_db(|c| {
        c.execute(
            "INSERT INTO child_parsed_cache (conversation_id, fingerprint, parsed_json, updated_at)
             VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT(conversation_id) DO UPDATE SET
                 fingerprint = excluded.fingerprint,
                 parsed_json = excluded.parsed_json,
                 updated_at = excluded.updated_at",
            params![
                conversation_id,
                fingerprint,
                parsed_json,
                chrono::Utc::now().to_rfc3339()
            ],
        )
        .ok()
    })
    .is_some()
}

pub fn transcript_state_get(kind: &str, conversation_id: &str) -> Option<String> {
    with_db(|c| {
        c.query_row(
            "SELECT state_json FROM transcript_state WHERE kind = ?1 AND conversation_id = ?2",
            params![kind, conversation_id],
            |r| r.get::<_, String>(0),
        )
        .ok()
    })
}

/// Ghi kết quả đồng bộ một transcript trong một transaction: metadata, trạng thái, và các dòng chỉ mục mới.
/// `reset`: xóa chỉ mục cũ của conversation trước (file đã được dựng lại từ đầu).
/// Chỉ mục dòng chỉ dành cho agy. Trả về false nếu ghi lỗi.
pub fn transcript_sync_write(
    kind: &str,
    conversation_id: &str,
    fingerprint: &str,
    meta_json: &str,
    state_json: &str,
    rows: &[(i64, i64, i64, i64)],
    reset: bool,
) -> bool {
    with_db(|c| {
        let tx = c.unchecked_transaction().ok()?;
        let now = chrono::Utc::now().to_rfc3339();
        if kind == "agy" {
            if reset {
                tx.execute(
                    "DELETE FROM agy_transcript_lines WHERE conversation_id = ?1",
                    params![conversation_id],
                )
                .ok()?;
            }
            for (seq, step_index, offset, len) in rows {
                tx.execute(
                    "INSERT OR REPLACE INTO agy_transcript_lines
                         (conversation_id, seq, step_index, byte_offset, byte_len)
                     VALUES (?1, ?2, ?3, ?4, ?5)",
                    params![conversation_id, seq, step_index, offset, len],
                )
                .ok()?;
            }
        }
        tx.execute(
            "INSERT INTO transcript_meta (kind, conversation_id, fingerprint, meta_json, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(kind, conversation_id) DO UPDATE SET
                 fingerprint = excluded.fingerprint,
                 meta_json = excluded.meta_json,
                 updated_at = excluded.updated_at",
            params![kind, conversation_id, fingerprint, meta_json, now],
        )
        .ok()?;
        tx.execute(
            "INSERT INTO transcript_state (kind, conversation_id, state_json) VALUES (?1, ?2, ?3)
             ON CONFLICT(kind, conversation_id) DO UPDATE SET state_json = excluded.state_json",
            params![kind, conversation_id, state_json],
        )
        .ok()?;
        tx.commit().ok()?;
        Some(())
    })
    .is_some()
}

/// Các dòng cuối của chỉ mục agy: (step_index, offset, độ dài), theo thứ tự tăng dần của seq
pub fn agy_tail_rows(conversation_id: &str, n: usize) -> Vec<(i64, i64, i64)> {
    with_db(|c| {
        let mut stmt = c
            .prepare(
                "SELECT step_index, byte_offset, byte_len FROM (
                     SELECT seq, step_index, byte_offset, byte_len FROM agy_transcript_lines
                     WHERE conversation_id = ?1 ORDER BY seq DESC LIMIT ?2
                 ) ORDER BY seq ASC",
            )
            .ok()?;
        let rows = stmt
            .query_map(params![conversation_id, n as i64], |r| {
                Ok((
                    r.get::<_, i64>(0)?,
                    r.get::<_, i64>(1)?,
                    r.get::<_, i64>(2)?,
                ))
            })
            .ok()?
            .filter_map(Result::ok)
            .collect();
        Some(rows)
    })
    .unwrap_or_default()
}

/// (step index, offset, length, input tokens, output tokens, cache tokens, model, effort).
pub type ClaudeLine = (i64, i64, i64, i64, i64, i64, String, String);

/// Ghi metadata, trạng thái và chỉ mục Claude trong cùng transaction.
pub fn claude_sync_write(
    conversation_id: &str,
    fingerprint: &str,
    meta_json: &str,
    state_json: &str,
    rows: &[ClaudeLine],
    reset: bool,
) -> bool {
    with_db(|c| {
        let tx = c.unchecked_transaction().ok()?;
        let now = chrono::Utc::now().to_rfc3339();
        if reset {
            tx.execute(
                "DELETE FROM claude_transcript_lines WHERE conversation_id = ?1",
                params![conversation_id],
            )
            .ok()?;
        }
        for (step_index, offset, len, input, output, cache, model, effort) in rows {
            tx.execute(
                "INSERT OR REPLACE INTO claude_transcript_lines
                     (conversation_id, step_index, byte_offset, byte_len, input_tokens, output_tokens, cache_tokens, model, model_effort)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
                params![conversation_id, step_index, offset, len, input, output, cache, model, effort],
            )
            .ok()?;
        }
        tx.execute(
            "INSERT INTO transcript_meta (kind, conversation_id, fingerprint, meta_json, updated_at)
             VALUES ('claude', ?1, ?2, ?3, ?4)
             ON CONFLICT(kind, conversation_id) DO UPDATE SET
                 fingerprint = excluded.fingerprint,
                 meta_json = excluded.meta_json,
                 updated_at = excluded.updated_at",
            params![conversation_id, fingerprint, meta_json, now],
        )
        .ok()?;
        tx.execute(
            "INSERT INTO transcript_state (kind, conversation_id, state_json) VALUES ('claude', ?1, ?2)
             ON CONFLICT(kind, conversation_id) DO UPDATE SET state_json = excluded.state_json",
            params![conversation_id, state_json],
        )
        .ok()?;
        tx.commit().ok()?;
        Some(())
    })
    .is_some()
}

/// Ghi lại metadata (không đổi trạng thái/chỉ mục), dùng khi file không đổi nhưng dấu vết khác
pub fn claude_meta_only_write(conversation_id: &str, fingerprint: &str, meta_json: &str) -> bool {
    crate::infra::store::transcript_meta_set("claude", conversation_id, fingerprint, meta_json)
}

/// Các dòng chỉ mục Claude có step_index < `before` (nếu có), lấy `limit` dòng cuối, theo thứ tự tăng dần
pub fn claude_line_rows(
    conversation_id: &str,
    before: Option<i64>,
    limit: usize,
) -> Vec<ClaudeLine> {
    with_db(|c| {
        let mut stmt = c
            .prepare(
                "SELECT step_index, byte_offset, byte_len, input_tokens, output_tokens, cache_tokens, model, model_effort
                 FROM (
                     SELECT step_index, byte_offset, byte_len, input_tokens, output_tokens, cache_tokens, model, model_effort
                     FROM claude_transcript_lines
                     WHERE conversation_id = ?1 AND step_index < ?2
                     ORDER BY step_index DESC LIMIT ?3
                 ) ORDER BY step_index ASC",
            )
            .ok()?;
        let rows = stmt
            .query_map(
                params![conversation_id, before.unwrap_or(i64::MAX), limit as i64],
                |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, i64>(1)?,
                        r.get::<_, i64>(2)?,
                        r.get::<_, i64>(3)?,
                        r.get::<_, i64>(4)?,
                        r.get::<_, i64>(5)?,
                        r.get::<_, String>(6)?,
                        r.get::<_, String>(7)?,
                    ))
                },
            )
            .ok()?
            .filter_map(Result::ok)
            .collect();
        Some(rows)
    })
    .unwrap_or_default()
}

/// (step index, offset, length, model, effort).
pub type ResponseLine = (i64, i64, i64, String, String);

/// Hoàn thiện model cho trang lịch sử Claude cũ khi đọc, không phải quét lại toàn bộ transcript.
pub fn claude_backfill_line_models(conversation_id: &str, rows: &[ResponseLine]) {
    with_db(|conn| {
        let tx = conn.unchecked_transaction().ok()?;
        for (index, offset, len, model, effort) in rows {
            tx.execute(
                "UPDATE claude_transcript_lines SET model = ?1, model_effort = ?2
                 WHERE conversation_id = ?3 AND step_index = ?4 AND byte_offset = ?5
                   AND byte_len = ?6 AND model = ''",
                params![model, effort, conversation_id, index, offset, len],
            )
            .ok()?;
        }
        tx.commit().ok()
    });
}

/// Ghi metadata, trạng thái và chỉ mục Codex trong cùng transaction.
pub fn codex_sync_write(
    conversation_id: &str,
    fingerprint: &str,
    meta_json: &str,
    state_json: &str,
    rows: &[ResponseLine],
    reset: bool,
) -> bool {
    with_db(|c| {
        let tx = c.unchecked_transaction().ok()?;
        let now = chrono::Utc::now().to_rfc3339();
        if reset {
            tx.execute(
                "DELETE FROM codex_transcript_lines WHERE conversation_id = ?1",
                params![conversation_id],
            )
            .ok()?;
        }
        for (step_index, offset, len, model, effort) in rows {
            tx.execute(
                "INSERT OR REPLACE INTO codex_transcript_lines
                     (conversation_id, step_index, byte_offset, byte_len, model, model_effort)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                params![conversation_id, step_index, offset, len, model, effort],
            )
            .ok()?;
        }
        tx.execute(
            "INSERT INTO transcript_meta (kind, conversation_id, fingerprint, meta_json, updated_at)
             VALUES ('codex', ?1, ?2, ?3, ?4)
             ON CONFLICT(kind, conversation_id) DO UPDATE SET
                 fingerprint = excluded.fingerprint,
                 meta_json = excluded.meta_json,
                 updated_at = excluded.updated_at",
            params![conversation_id, fingerprint, meta_json, now],
        )
        .ok()?;
        tx.execute(
            "INSERT INTO transcript_state (kind, conversation_id, state_json) VALUES ('codex', ?1, ?2)
             ON CONFLICT(kind, conversation_id) DO UPDATE SET state_json = excluded.state_json",
            params![conversation_id, state_json],
        )
        .ok()?;
        tx.commit().ok()?;
        Some(())
    })
    .is_some()
}

/// Các dòng chỉ mục Codex có step_index < `before` (nếu có), lấy `limit` dòng cuối, theo thứ tự tăng dần
pub fn codex_line_rows(
    conversation_id: &str,
    before: Option<i64>,
    limit: usize,
) -> Vec<ResponseLine> {
    with_db(|c| {
        let mut stmt = c
            .prepare(
                "SELECT step_index, byte_offset, byte_len, model, model_effort FROM (
                     SELECT step_index, byte_offset, byte_len, model, model_effort FROM codex_transcript_lines
                     WHERE conversation_id = ?1 AND step_index < ?2
                     ORDER BY step_index DESC LIMIT ?3
                 ) ORDER BY step_index ASC",
            )
            .ok()?;
        let rows = stmt
            .query_map(
                params![conversation_id, before.unwrap_or(i64::MAX), limit as i64],
                |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, i64>(1)?,
                        r.get::<_, i64>(2)?,
                        r.get::<_, String>(3)?,
                        r.get::<_, String>(4)?,
                    ))
                },
            )
            .ok()?
            .filter_map(Result::ok)
            .collect();
        Some(rows)
    })
    .unwrap_or_default()
}

/// (step_index, message_id, part_ordinal, msg_seq, model, model_effort).
/// Chỉ lưu con trỏ tới bản ghi gốc trong `opencode.db`, không sao chép nội dung tin nhắn.
pub type OpencodeLine = (i64, String, i64, i64, String, String);

/// Ghi metadata, trạng thái và chỉ mục OpenCode trong cùng transaction.
/// Nếu `reset` = true thì xóa toàn bộ dòng cũ của conversation; ngược lại nếu có `truncate_from`
/// thì chỉ xóa các bước từ `truncate_from` trở đi (dùng khi tin cuối đang stream thêm part).
pub fn opencode_sync_write(
    conversation_id: &str,
    fingerprint: &str,
    meta_json: &str,
    state_json: &str,
    rows: &[OpencodeLine],
    reset: bool,
    truncate_from: Option<i64>,
) -> bool {
    with_db(|c| {
        let tx = c.unchecked_transaction().ok()?;
        let now = chrono::Utc::now().to_rfc3339();
        if reset {
            tx.execute(
                "DELETE FROM opencode_transcript_lines WHERE conversation_id = ?1",
                params![conversation_id],
            )
            .ok()?;
        } else if let Some(from_step) = truncate_from {
            tx.execute(
                "DELETE FROM opencode_transcript_lines WHERE conversation_id = ?1 AND step_index >= ?2",
                params![conversation_id, from_step],
            )
            .ok()?;
        }
        for (step_index, message_id, part_ordinal, msg_seq, model, effort) in rows {
            tx.execute(
                "INSERT OR REPLACE INTO opencode_transcript_lines
                     (conversation_id, step_index, message_id, part_ordinal, msg_seq, model, model_effort)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                params![conversation_id, step_index, message_id, part_ordinal, msg_seq, model, effort],
            )
            .ok()?;
        }
        tx.execute(
            "INSERT INTO transcript_meta (kind, conversation_id, fingerprint, meta_json, updated_at)
             VALUES ('opencode', ?1, ?2, ?3, ?4)
             ON CONFLICT(kind, conversation_id) DO UPDATE SET
                 fingerprint = excluded.fingerprint,
                 meta_json = excluded.meta_json,
                 updated_at = excluded.updated_at",
            params![conversation_id, fingerprint, meta_json, now],
        )
        .ok()?;
        tx.execute(
            "INSERT INTO transcript_state (kind, conversation_id, state_json) VALUES ('opencode', ?1, ?2)
             ON CONFLICT(kind, conversation_id) DO UPDATE SET state_json = excluded.state_json",
            params![conversation_id, state_json],
        )
        .ok()?;
        tx.commit().ok()?;
        Some(())
    })
    .is_some()
}

/// Các dòng chỉ mục OpenCode có step_index < `before` (nếu có), lấy `limit` dòng cuối, theo thứ tự tăng dần
pub fn opencode_line_rows(
    conversation_id: &str,
    before: Option<i64>,
    limit: usize,
) -> Vec<OpencodeLine> {
    with_db(|c| {
        let mut stmt = c
            .prepare(
                "SELECT step_index, message_id, part_ordinal, msg_seq, model, model_effort FROM (
                     SELECT step_index, message_id, part_ordinal, msg_seq, model, model_effort
                     FROM opencode_transcript_lines
                     WHERE conversation_id = ?1 AND step_index < ?2
                     ORDER BY step_index DESC LIMIT ?3
                 ) ORDER BY step_index ASC",
            )
            .ok()?;
        let rows = stmt
            .query_map(
                params![conversation_id, before.unwrap_or(i64::MAX), limit as i64],
                |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, i64>(2)?,
                        r.get::<_, i64>(3)?,
                        r.get::<_, String>(4)?,
                        r.get::<_, String>(5)?,
                    ))
                },
            )
            .ok()?
            .filter_map(Result::ok)
            .collect();
        Some(rows)
    })
    .unwrap_or_default()
}

/// Xóa metadata, trạng thái và chỉ mục của các conversation không còn trên đĩa. Trả về số conversation đã xóa.
pub fn transcript_meta_prune(kind: &str, keep: &std::collections::HashSet<String>) -> usize {
    with_db(|c| {
        let mut stmt = c
            .prepare("SELECT conversation_id FROM transcript_meta WHERE kind = ?1")
            .ok()?;
        let stored: Vec<String> = stmt
            .query_map(params![kind], |r| r.get::<_, String>(0))
            .ok()?
            .filter_map(Result::ok)
            .collect();
        drop(stmt);
        let mut removed = 0;
        for id in stored.iter().filter(|id| !keep.contains(*id)) {
            let _ = c.execute(
                "DELETE FROM transcript_meta WHERE kind = ?1 AND conversation_id = ?2",
                params![kind, id],
            );
            let _ = c.execute(
                "DELETE FROM transcript_state WHERE kind = ?1 AND conversation_id = ?2",
                params![kind, id],
            );
            if kind == "agy" {
                let _ = c.execute(
                    "DELETE FROM agy_transcript_lines WHERE conversation_id = ?1",
                    params![id],
                );
            }
            if kind == "claude" {
                let _ = c.execute(
                    "DELETE FROM claude_transcript_lines WHERE conversation_id = ?1",
                    params![id],
                );
            }
            if kind == "codex" {
                let _ = c.execute(
                    "DELETE FROM codex_transcript_lines WHERE conversation_id = ?1",
                    params![id],
                );
            }
            if kind == "opencode" {
                let _ = c.execute(
                    "DELETE FROM opencode_transcript_lines WHERE conversation_id = ?1",
                    params![id],
                );
            }
            removed += 1;
        }
        Some(removed)
    })
    .unwrap_or(0)
}

/// Project đã ghi cho một conversation: (tên, đường dẫn). None nếu chưa có.
pub fn conversation_project(conversation_id: &str) -> Option<(String, String)> {
    with_db(|c| {
        c.query_row(
            "SELECT project_name, project_path FROM conversation_projects WHERE conversation_id = ?1",
            params![conversation_id],
            |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)),
        )
        .ok()
    })
}

/// Metadata của conversation đã ẩn, lưu lúc ẩn để thùng rác hiển thị được
#[derive(Debug, Clone, Default)]
pub struct HiddenConversationInfo {
    pub title: String,
    pub project_name: String,
    pub project_path: String,
    pub source: String,
}

/// Một dòng trong danh sách conversation đã ẩn
#[derive(Debug, Clone)]
pub struct HiddenConversationRow {
    pub conversation_id: String,
    pub hidden_at: String,
    pub info: HiddenConversationInfo,
}

/// Một dòng trong danh sách project đã ẩn
#[derive(Debug, Clone)]
pub struct HiddenProjectRow {
    pub name: String,
    pub hidden_at: String,
    pub project_path: String,
    pub session_count: i64,
}

/// Ẩn conversation khỏi danh sách của muop (không xóa transcript gốc trên đĩa)
pub fn hide_conversation(conversation_id: &str, info: &HiddenConversationInfo) -> bool {
    with_db(|c| {
        c.execute(
            "INSERT OR REPLACE INTO hidden_conversations
                 (conversation_id, hidden_at, title, project_name, project_path, source)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![
                conversation_id,
                chrono::Utc::now().to_rfc3339(),
                info.title,
                info.project_name,
                info.project_path,
                info.source
            ],
        )
        .ok()
    })
    .is_some()
}

/// Bỏ ẩn một conversation
pub fn unhide_conversation(conversation_id: &str) -> bool {
    with_db(|c| {
        c.execute(
            "DELETE FROM hidden_conversations WHERE conversation_id = ?1",
            params![conversation_id],
        )
        .ok()
    })
    .is_some()
}

/// Các conversation đã ẩn (kèm metadata lúc ẩn)
pub fn list_hidden_conversations() -> Vec<HiddenConversationRow> {
    with_db(|c| {
        let mut stmt = c
            .prepare(
                "SELECT conversation_id, hidden_at, title, project_name, project_path, source
                 FROM hidden_conversations ORDER BY hidden_at DESC",
            )
            .ok()?;
        let rows = stmt
            .query_map([], |r| {
                Ok(HiddenConversationRow {
                    conversation_id: r.get(0)?,
                    hidden_at: r.get(1)?,
                    info: HiddenConversationInfo {
                        title: r.get(2)?,
                        project_name: r.get(3)?,
                        project_path: r.get(4)?,
                        source: r.get(5)?,
                    },
                })
            })
            .ok()?;
        Some(rows.flatten().collect())
    })
    .unwrap_or_default()
}

/// Các conversation đã ẩn
pub fn hidden_conversation_ids() -> std::collections::HashSet<String> {
    with_db(|c| {
        let mut stmt = c
            .prepare("SELECT conversation_id FROM hidden_conversations")
            .ok()?;
        let rows = stmt.query_map([], |r| r.get::<_, String>(0)).ok()?;
        Some(rows.flatten().collect())
    })
    .unwrap_or_default()
}

pub fn set_conversation_title(id: &str, title: &str) -> bool {
    with_db(|c| {
        c.execute(
            "INSERT INTO conversation_titles (conversation_id, title) VALUES (?1, ?2)
             ON CONFLICT(conversation_id) DO UPDATE SET title = excluded.title",
            params![id, title],
        )
        .ok()
    })
    .is_some()
}

pub fn conversation_title(id: &str) -> Option<String> {
    with_db(|c| {
        c.query_row(
            "SELECT title FROM conversation_titles WHERE conversation_id = ?1",
            [id],
            |row| row.get(0),
        )
        .ok()
    })
}

pub fn conversation_titles() -> HashMap<String, String> {
    with_db(|c| {
        let mut stmt = c
            .prepare("SELECT conversation_id, title FROM conversation_titles")
            .ok()?;
        let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?))).ok()?;
        rows.collect::<rusqlite::Result<_>>().ok()
    })
    .unwrap_or_default()
}

/// Ghim hoặc bỏ ghim conversation. Lưu ở máy chủ để mọi client (Flutter, web, desktop) thấy cùng trạng thái.
/// Ghim lại conversation đã ghim thì giữ nguyên thời điểm ghim cũ.
pub fn set_conversation_pinned(conversation_id: &str, pinned: bool) -> bool {
    with_db(|c| {
        if pinned {
            c.execute(
                "INSERT INTO conversation_pins (conversation_id, pinned_at) VALUES (?1, ?2)
                 ON CONFLICT(conversation_id) DO NOTHING",
                params![conversation_id, chrono::Utc::now().to_rfc3339()],
            )
            .ok()
        } else {
            c.execute(
                "DELETE FROM conversation_pins WHERE conversation_id = ?1",
                params![conversation_id],
            )
            .ok()
        }
    })
    .is_some()
}

/// Các conversation đang được ghim
pub fn pinned_conversation_ids() -> std::collections::HashSet<String> {
    with_db(|c| {
        let mut stmt = c
            .prepare("SELECT conversation_id FROM conversation_pins")
            .ok()?;
        let rows = stmt.query_map([], |r| r.get::<_, String>(0)).ok()?;
        Some(rows.flatten().collect())
    })
    .unwrap_or_default()
}

/// Ghim hoặc bỏ ghim project. Lưu ở máy chủ để mọi client thấy cùng trạng thái.
/// Ghim lại project đã ghim thì giữ nguyên thời điểm ghim cũ.
pub fn set_project_pinned(project_name: &str, pinned: bool) -> bool {
    with_db(|c| {
        if pinned {
            c.execute(
                "INSERT INTO project_pins (project_name, pinned_at) VALUES (?1, ?2)
                 ON CONFLICT(project_name) DO NOTHING",
                params![project_name, chrono::Utc::now().to_rfc3339()],
            )
            .ok()
        } else {
            c.execute(
                "DELETE FROM project_pins WHERE project_name = ?1",
                params![project_name],
            )
            .ok()
        }
    })
    .is_some()
}

/// Các project đang được ghim (theo tên project)
pub fn pinned_project_names() -> std::collections::HashSet<String> {
    with_db(|c| {
        let mut stmt = c.prepare("SELECT project_name FROM project_pins").ok()?;
        let rows = stmt.query_map([], |r| r.get::<_, String>(0)).ok()?;
        Some(rows.flatten().collect())
    })
    .unwrap_or_default()
}

/// Ẩn project (theo tên thư mục) khỏi danh sách của muop (không xóa thư mục trên đĩa)
pub fn hide_project(name: &str, project_path: &str, session_count: i64) -> bool {
    with_db(|c| {
        c.execute(
            "INSERT OR REPLACE INTO hidden_projects
                 (project_name, hidden_at, project_path, session_count)
             VALUES (?1, ?2, ?3, ?4)",
            params![
                name,
                chrono::Utc::now().to_rfc3339(),
                project_path,
                session_count
            ],
        )
        .ok()
    })
    .is_some()
}

/// Bỏ ẩn project (khi khôi phục hoặc tạo lại project cùng tên)
pub fn unhide_project(name: &str) -> bool {
    with_db(|c| {
        c.execute(
            "DELETE FROM hidden_projects WHERE project_name = ?1",
            params![name],
        )
        .ok()
    })
    .is_some()
}

/// Các project đã ẩn (kèm metadata lúc ẩn)
pub fn list_hidden_projects() -> Vec<HiddenProjectRow> {
    with_db(|c| {
        let mut stmt = c
            .prepare(
                "SELECT project_name, hidden_at, project_path, session_count
                 FROM hidden_projects ORDER BY hidden_at DESC",
            )
            .ok()?;
        let rows = stmt
            .query_map([], |r| {
                Ok(HiddenProjectRow {
                    name: r.get(0)?,
                    hidden_at: r.get(1)?,
                    project_path: r.get(2)?,
                    session_count: r.get(3)?,
                })
            })
            .ok()?;
        Some(rows.flatten().collect())
    })
    .unwrap_or_default()
}

/// Các project đã ẩn (theo tên)
pub fn hidden_project_names() -> std::collections::HashSet<String> {
    with_db(|c| {
        let mut stmt = c.prepare("SELECT project_name FROM hidden_projects").ok()?;
        let rows = stmt.query_map([], |r| r.get::<_, String>(0)).ok()?;
        Some(rows.flatten().collect())
    })
    .unwrap_or_default()
}

/// Model đã lưu cho một conversation, None nếu chưa có
pub fn conversation_model(conversation_id: &str) -> Option<String> {
    with_db(|c| {
        c.query_row(
            "SELECT model FROM conversation_models WHERE conversation_id = ?1",
            params![conversation_id],
            |r| r.get::<_, String>(0),
        )
        .ok()
    })
}

/// Cập nhật giới hạn context của một model từ nguồn quét được (agy `gen_metadata`).
/// Không ghi đè giá trị `manual` do người dùng nhập.
pub fn upsert_context_limit(model_id: &str, limit: u64, source: &str) {
    if limit == 0 {
        return;
    }
    with_db(|c| {
        c.execute(
            "INSERT INTO model_context_limits (model_id, limit_tokens, source, updated_at)
             VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT(model_id) DO UPDATE SET
                 limit_tokens = excluded.limit_tokens,
                 source = excluded.source,
                 updated_at = excluded.updated_at
             WHERE model_context_limits.source <> 'manual'",
            params![
                model_id,
                limit as i64,
                source,
                chrono::Utc::now().to_rfc3339()
            ],
        )
        .ok()
    });
}

/// Sửa tay giới hạn context (source = `manual`, sẽ không bị quét ghi đè)
pub fn set_manual_context_limit(model_id: &str, limit: u64) -> bool {
    if limit == 0 {
        return false;
    }
    with_db(|c| {
        c.execute(
            "INSERT INTO model_context_limits (model_id, limit_tokens, source, updated_at)
             VALUES (?1, ?2, 'manual', ?3)
             ON CONFLICT(model_id) DO UPDATE SET
                 limit_tokens = excluded.limit_tokens,
                 source = 'manual',
                 updated_at = excluded.updated_at",
            params![model_id, limit as i64, chrono::Utc::now().to_rfc3339()],
        )
        .ok()
    })
    .is_some()
}

/// Toàn bộ giới hạn context đã biết: model id (có tiền tố provider) → số token
pub fn context_limits() -> HashMap<String, u64> {
    with_db(|c| {
        let mut stmt = c
            .prepare("SELECT model_id, limit_tokens FROM model_context_limits")
            .ok()?;
        let rows = stmt
            .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)))
            .ok()?;
        Some(
            rows.filter_map(Result::ok)
                .map(|(k, v)| (k, v.max(0) as u64))
                .collect(),
        )
    })
    .unwrap_or_default()
}

/// Context đã đọc được của một conversation agy, lưu để dùng khi không gọi được RPC
#[derive(Debug, Clone)]
pub struct StoredConversationContext {
    /// Model id (`agy:<id>`), rỗng nếu chưa xác định
    pub model_id: String,
    pub context_tokens: u64,
    pub max_context_tokens: u64,
    /// `updated_at` của conversation tại thời điểm đọc. Nếu conversation đổi sau mốc này thì cần đọc lại.
    pub conversation_updated_at: String,
    /// Nguồn đọc: `agy-rpc` hoặc `agy-gen-metadata`
    pub source: String,
}

/// Ghi context của conversation (ghi đè bản cũ)
pub fn save_conversation_context(conversation_id: &str, ctx: &StoredConversationContext) -> bool {
    with_db(|c| {
        c.execute(
            "INSERT INTO conversation_context
                 (conversation_id, model_id, context_tokens, max_context_tokens,
                  conversation_updated_at, source, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
             ON CONFLICT(conversation_id) DO UPDATE SET
                 model_id = excluded.model_id,
                 context_tokens = excluded.context_tokens,
                 max_context_tokens = excluded.max_context_tokens,
                 conversation_updated_at = excluded.conversation_updated_at,
                 source = excluded.source,
                 updated_at = excluded.updated_at",
            params![
                conversation_id,
                ctx.model_id,
                ctx.context_tokens as i64,
                ctx.max_context_tokens as i64,
                ctx.conversation_updated_at,
                ctx.source,
                chrono::Utc::now().to_rfc3339(),
            ],
        )
        .ok()
    })
    .is_some()
}

/// Context đã lưu của conversation, None nếu chưa từng đọc được
pub fn load_conversation_context(conversation_id: &str) -> Option<StoredConversationContext> {
    with_db(|c| {
        c.query_row(
            "SELECT model_id, context_tokens, max_context_tokens, conversation_updated_at, source
             FROM conversation_context WHERE conversation_id = ?1",
            params![conversation_id],
            |r| {
                Ok(StoredConversationContext {
                    model_id: r.get(0)?,
                    context_tokens: r.get::<_, i64>(1)?.max(0) as u64,
                    max_context_tokens: r.get::<_, i64>(2)?.max(0) as u64,
                    conversation_updated_at: r.get(3)?,
                    source: r.get(4)?,
                })
            },
        )
        .ok()
    })
}

/// Một máy SSH đã lưu (có cả bí mật, chỉ dùng phía server)
#[derive(Debug, Clone, Default)]
pub struct SshHostRow {
    pub id: i64,
    pub name: String,
    pub host: String,
    pub port: u16,
    pub username: String,
    pub password: String,
    pub private_key: String,
}

/// Giá trị cấu hình chung của server (trạng thái khởi tạo, CLI đã chọn...)
pub fn get_app_setting(key: &str) -> Option<String> {
    with_db(|c| {
        c.query_row(
            "SELECT value FROM app_settings WHERE key = ?1",
            params![key],
            |r| r.get::<_, String>(0),
        )
        .ok()
    })
}

pub fn set_app_setting(key: &str, value: &str) -> bool {
    with_db(|c| {
        c.execute(
            "INSERT INTO app_settings (key, value, updated_at) VALUES (?1, ?2, ?3)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value, updated_at = excluded.updated_at",
            params![key, value, chrono::Utc::now().to_rfc3339()],
        )
        .ok()
    })
    .is_some()
}

pub fn list_ssh_hosts() -> Vec<SshHostRow> {
    with_db(|c| {
        let mut stmt = c
            .prepare(
                "SELECT id, name, host, port, username, password, private_key
                 FROM ssh_hosts ORDER BY name COLLATE NOCASE, id",
            )
            .ok()?;
        let rows = stmt
            .query_map([], ssh_row_from)
            .ok()?
            .filter_map(Result::ok)
            .collect();
        Some(rows)
    })
    .unwrap_or_default()
}

pub fn get_ssh_host(id: i64) -> Option<SshHostRow> {
    with_db(|c| {
        c.query_row(
            "SELECT id, name, host, port, username, password, private_key
             FROM ssh_hosts WHERE id = ?1",
            params![id],
            ssh_row_from,
        )
        .ok()
    })
}

fn ssh_row_from(r: &rusqlite::Row) -> rusqlite::Result<SshHostRow> {
    Ok(SshHostRow {
        id: r.get(0)?,
        name: r.get(1)?,
        host: r.get(2)?,
        port: r.get::<_, i64>(3)?.clamp(1, 65535) as u16,
        username: r.get(4)?,
        password: r.get(5)?,
        private_key: r.get(6)?,
    })
}

/// Thêm mới (id = 0) hoặc cập nhật. Trả về id đã lưu.
pub fn save_ssh_host(row: &SshHostRow) -> Option<i64> {
    with_db(|c| {
        let now = chrono::Utc::now().to_rfc3339();
        if row.id > 0 {
            c.execute(
                "UPDATE ssh_hosts SET name=?2, host=?3, port=?4, username=?5,
                     password=?6, private_key=?7, updated_at=?8 WHERE id=?1",
                params![
                    row.id,
                    row.name,
                    row.host,
                    row.port as i64,
                    row.username,
                    row.password,
                    row.private_key,
                    now
                ],
            )
            .ok()?;
            Some(row.id)
        } else {
            c.execute(
                "INSERT INTO ssh_hosts (name, host, port, username, password, private_key, updated_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
                params![
                    row.name,
                    row.host,
                    row.port as i64,
                    row.username,
                    row.password,
                    row.private_key,
                    now
                ],
            )
            .ok()?;
            Some(c.last_insert_rowid())
        }
    })
}

/// Cập nhật mật khẩu đã lưu của máy SSH (chuỗi rỗng = xóa). Trả về false nếu lỗi DB.
pub fn set_ssh_password(id: i64, password: &str) -> bool {
    with_db(|c| {
        c.execute(
            "UPDATE ssh_hosts SET password = ?2, updated_at = ?3 WHERE id = ?1",
            params![id, password, chrono::Utc::now().to_rfc3339()],
        )
        .ok()
    })
    .is_some()
}

pub fn delete_ssh_host(id: i64) -> bool {
    with_db(|c| {
        c.execute("DELETE FROM ssh_hosts WHERE id = ?1", params![id])
            .ok()
    })
    .map(|n| n > 0)
    .unwrap_or(false)
}

/// Đường dẫn LSP người dùng đã đặt cho một ngôn ngữ (`go`, `dart`, `rust`). None nếu chưa đặt.
pub fn get_lsp_path(language: &str) -> Option<String> {
    with_db(|c| {
        c.query_row(
            "SELECT path FROM lsp_settings WHERE language = ?1",
            params![language],
            |r| r.get::<_, String>(0),
        )
        .ok()
    })
}

/// Lưu (hoặc đổi) đường dẫn LSP của một ngôn ngữ
pub fn set_lsp_path(language: &str, path: &str) -> bool {
    with_db(|c| {
        c.execute(
            "INSERT INTO lsp_settings (language, path, updated_at) VALUES (?1, ?2, ?3)
             ON CONFLICT(language) DO UPDATE SET path = excluded.path, updated_at = excluded.updated_at",
            params![language, path, chrono::Utc::now().to_rfc3339()],
        )
        .ok()
    })
    .is_some()
}

/// Xóa đường dẫn đã lưu, để dùng lại đường dẫn tự dò
pub fn delete_lsp_path(language: &str) -> bool {
    with_db(|c| {
        c.execute(
            "DELETE FROM lsp_settings WHERE language = ?1",
            params![language],
        )
        .ok()
    })
    .is_some()
}

/// Thông tin tài khoản agy đang đăng nhập (một dòng): email, gói, quota (JSON)
#[derive(Debug, Clone)]
pub struct AgyAccountRow {
    pub email: String,
    pub plan: String,
    pub quota_json: String,
}

pub fn save_agy_account(email: &str, plan: &str, quota_json: &str) -> bool {
    with_db(|c| {
        c.execute(
            "INSERT OR REPLACE INTO agy_account (id, email, plan, quota_json, updated_at)
             VALUES (1, ?1, ?2, ?3, ?4)",
            params![email, plan, quota_json, chrono::Utc::now().to_rfc3339()],
        )
        .ok()
    })
    .is_some()
}

pub fn load_agy_account() -> Option<AgyAccountRow> {
    with_db(|c| {
        c.query_row(
            "SELECT email, plan, quota_json FROM agy_account WHERE id = 1",
            [],
            |r| {
                Ok(AgyAccountRow {
                    email: r.get(0)?,
                    plan: r.get(1)?,
                    quota_json: r.get(2)?,
                })
            },
        )
        .ok()
    })
}

/// Xóa thông tin tài khoản agy (khi đăng xuất)
pub fn clear_agy_account() -> bool {
    with_db(|c| c.execute("DELETE FROM agy_account", []).ok()).is_some()
}

/// Một tài khoản agy chạy trong sandbox `bwrap` (thư mục profile nằm ở `agy-sandboxes/<id>`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AgySandboxAccountRow {
    pub id: String,
    pub label: String,
    pub email: String,
    pub plan: String,
    pub created_at: String,
    pub enabled: bool,
    /// Gắn chỉ đọc `~/.git-credentials` và `~/.config/git` vào sandbox (mặc định tắt).
    pub share_git: bool,
    /// Gắn chỉ đọc `~/.ssh` và socket `SSH_AUTH_SOCK` vào sandbox (mặc định tắt).
    pub share_ssh: bool,
}

const AGY_SANDBOX_COLUMNS: &str =
    "id, label, email, plan, created_at, enabled, share_git, share_ssh";

fn map_agy_sandbox_account(r: &rusqlite::Row<'_>) -> rusqlite::Result<AgySandboxAccountRow> {
    Ok(AgySandboxAccountRow {
        id: r.get(0)?,
        label: r.get(1)?,
        email: r.get(2)?,
        plan: r.get(3)?,
        created_at: r.get(4)?,
        enabled: r.get::<_, i64>(5)? != 0,
        share_git: r.get::<_, i64>(6)? != 0,
        share_ssh: r.get::<_, i64>(7)? != 0,
    })
}

/// Thêm tài khoản sandbox mới. `id` trùng bị từ chối (không ghi đè tài khoản có sẵn).
fn insert_agy_sandbox_account_on(c: &Connection, row: &AgySandboxAccountRow) -> Result<(), String> {
    match c.execute(
        &format!("INSERT INTO agy_sandbox_account ({AGY_SANDBOX_COLUMNS}) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)"),
        params![
            row.id,
            row.label,
            row.email,
            row.plan,
            row.created_at,
            row.enabled as i64,
            row.share_git as i64,
            row.share_ssh as i64
        ],
    ) {
        Ok(_) => Ok(()),
        Err(rusqlite::Error::SqliteFailure(e, _))
            if e.code == rusqlite::ErrorCode::ConstraintViolation =>
        {
            Err("Mã tài khoản sandbox đã tồn tại".to_string())
        }
        Err(e) => Err(e.to_string()),
    }
}

fn list_agy_sandbox_accounts_on(c: &Connection) -> rusqlite::Result<Vec<AgySandboxAccountRow>> {
    let mut stmt = c.prepare(&format!(
        "SELECT {AGY_SANDBOX_COLUMNS} FROM agy_sandbox_account ORDER BY created_at, id"
    ))?;
    let rows = stmt.query_map([], map_agy_sandbox_account)?;
    rows.collect()
}

fn get_agy_sandbox_account_on(
    c: &Connection,
    id: &str,
) -> rusqlite::Result<Option<AgySandboxAccountRow>> {
    let mut stmt = c.prepare(&format!(
        "SELECT {AGY_SANDBOX_COLUMNS} FROM agy_sandbox_account WHERE id = ?1"
    ))?;
    let mut rows = stmt.query_map(params![id], map_agy_sandbox_account)?;
    rows.next().transpose()
}

/// Xóa tài khoản và mọi liên kết conversation → tài khoản của nó (một transaction). Trả `true` nếu có tài khoản bị xóa.
fn delete_agy_sandbox_account_on(c: &Connection, id: &str) -> rusqlite::Result<bool> {
    let tx = c.unchecked_transaction()?;
    tx.execute(
        "DELETE FROM conversation_agy_account WHERE account_id = ?1",
        params![id],
    )?;
    let removed = tx.execute("DELETE FROM agy_sandbox_account WHERE id = ?1", params![id])?;
    tx.commit()?;
    Ok(removed > 0)
}

/// Gắn tài khoản cho conversation (thay liên kết cũ). Tài khoản phải tồn tại.
fn set_conversation_agy_account_on(
    c: &Connection,
    conversation_id: &str,
    account_id: &str,
) -> Result<(), String> {
    let exists = get_agy_sandbox_account_on(c, account_id)
        .map_err(|e| e.to_string())?
        .is_some();
    if !exists {
        return Err("Không tìm thấy tài khoản sandbox".to_string());
    }
    c.execute(
        "INSERT INTO conversation_agy_account (conversation_id, account_id) VALUES (?1, ?2)
         ON CONFLICT(conversation_id) DO UPDATE SET account_id = excluded.account_id",
        params![conversation_id, account_id],
    )
    .map(|_| ())
    .map_err(|e| e.to_string())
}

/// Thêm tài khoản sandbox. `Err` khi `id` đã tồn tại hoặc DB lỗi.
pub fn save_agy_sandbox_account(row: &AgySandboxAccountRow) -> Result<(), String> {
    with_db_result(|c| Ok(insert_agy_sandbox_account_on(c, row)))?
}

pub fn list_agy_sandbox_accounts() -> Result<Vec<AgySandboxAccountRow>, String> {
    with_db_result(list_agy_sandbox_accounts_on)
}

pub fn get_agy_sandbox_account(id: &str) -> Result<Option<AgySandboxAccountRow>, String> {
    with_db_result(|c| get_agy_sandbox_account_on(c, id))
}

/// Xóa tài khoản và các liên kết conversation của nó. `Ok(false)` nếu không có tài khoản đó.
pub fn delete_agy_sandbox_account(id: &str) -> Result<bool, String> {
    with_db_result(|c| delete_agy_sandbox_account_on(c, id))
}

/// Đổi nhãn tài khoản. `Ok(false)` nếu không có tài khoản đó.
pub fn rename_agy_sandbox_account(id: &str, label: &str) -> Result<bool, String> {
    with_db_result(|c| {
        c.execute(
            "UPDATE agy_sandbox_account SET label = ?2 WHERE id = ?1",
            params![id, label],
        )
        .map(|n| n > 0)
    })
}

/// Đặt cờ chia sẻ git/ssh (`None` giữ nguyên). `Ok(false)` nếu không có tài khoản đó.
pub fn set_agy_sandbox_sharing(
    id: &str,
    share_git: Option<bool>,
    share_ssh: Option<bool>,
) -> Result<bool, String> {
    with_db_result(|c| set_agy_sandbox_sharing_on(c, id, share_git, share_ssh))
}

fn set_agy_sandbox_sharing_on(
    c: &Connection,
    id: &str,
    share_git: Option<bool>,
    share_ssh: Option<bool>,
) -> rusqlite::Result<bool> {
    c.execute(
        "UPDATE agy_sandbox_account
         SET share_git = COALESCE(?2, share_git), share_ssh = COALESCE(?3, share_ssh)
         WHERE id = ?1",
        params![id, share_git.map(i64::from), share_ssh.map(i64::from)],
    )
    .map(|n| n > 0)
}

#[allow(dead_code)] // dùng bởi luồng đăng nhập tài khoản sandbox (tác vụ khác)
/// Cập nhật email và gói sau khi đăng nhập tài khoản sandbox. `Ok(false)` nếu không có tài khoản đó.
pub fn update_agy_sandbox_identity(id: &str, email: &str, plan: &str) -> Result<bool, String> {
    with_db_result(|c| {
        c.execute(
            "UPDATE agy_sandbox_account SET email = ?2, plan = ?3 WHERE id = ?1",
            params![id, email, plan],
        )
        .map(|n| n > 0)
    })
}

/// Tài khoản sandbox đang gắn cho conversation (nếu có).
pub fn get_conversation_agy_account(conversation_id: &str) -> Option<String> {
    with_db(|c| {
        c.query_row(
            "SELECT account_id FROM conversation_agy_account WHERE conversation_id = ?1",
            params![conversation_id],
            |r| r.get::<_, String>(0),
        )
        .ok()
    })
}

/// Gắn conversation với tài khoản sandbox (lưu bền trong SQLite). `Err` khi tài khoản không tồn tại.
pub fn set_conversation_agy_account(conversation_id: &str, account_id: &str) -> Result<(), String> {
    with_db_result(|c| {
        Ok(set_conversation_agy_account_on(
            c,
            conversation_id,
            account_id,
        ))
    })?
}

/// Gỡ tài khoản sandbox khỏi conversation (quay về agy ngoài sandbox).
pub fn clear_conversation_agy_account(conversation_id: &str) -> Result<(), String> {
    with_db_result(|c| {
        c.execute(
            "DELETE FROM conversation_agy_account WHERE conversation_id = ?1",
            params![conversation_id],
        )
        .map(|_| ())
    })
}

/// Các conversation đang gắn với một tài khoản sandbox.
pub fn conversations_for_agy_account(account_id: &str) -> Vec<String> {
    with_db(|c| {
        let mut stmt = c
            .prepare("SELECT conversation_id FROM conversation_agy_account WHERE account_id = ?1")
            .ok()?;
        let rows = stmt
            .query_map(params![account_id], |r| r.get::<_, String>(0))
            .ok()?;
        Some(rows.flatten().collect())
    })
    .unwrap_or_default()
}

/// Một tài khoản Claude/Codex chạy trong sandbox `bwrap`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CliSandboxAccountRow {
    pub provider: String,
    pub id: String,
    pub label: String,
    pub created_at: String,
    /// Gắn chỉ đọc `~/.git-credentials` và `~/.config/git` vào sandbox (mặc định tắt).
    pub share_git: bool,
    /// Gắn chỉ đọc `~/.ssh` và socket `SSH_AUTH_SOCK` vào sandbox (mặc định tắt).
    pub share_ssh: bool,
}

/// Liên kết conversation → tài khoản sandbox của Claude/Codex.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConversationCliAccount {
    pub provider: String,
    pub account_id: String,
}

const CLI_SANDBOX_COLUMNS: &str = "provider, id, label, created_at, share_git, share_ssh";

fn map_cli_sandbox_account(r: &rusqlite::Row<'_>) -> rusqlite::Result<CliSandboxAccountRow> {
    Ok(CliSandboxAccountRow {
        provider: r.get(0)?,
        id: r.get(1)?,
        label: r.get(2)?,
        created_at: r.get(3)?,
        share_git: r.get::<_, i64>(4)? != 0,
        share_ssh: r.get::<_, i64>(5)? != 0,
    })
}

/// Thêm tài khoản CLI sandbox mới. Cặp `(provider, id)` trùng bị từ chối (không ghi đè).
fn insert_cli_sandbox_account_on(c: &Connection, row: &CliSandboxAccountRow) -> Result<(), String> {
    match c.execute(
        &format!(
            "INSERT INTO cli_sandbox_account ({CLI_SANDBOX_COLUMNS}) VALUES (?1, ?2, ?3, ?4, ?5, ?6)"
        ),
        params![
            row.provider,
            row.id,
            row.label,
            row.created_at,
            row.share_git as i64,
            row.share_ssh as i64,
        ],
    ) {
        Ok(_) => Ok(()),
        Err(rusqlite::Error::SqliteFailure(e, _))
            if e.code == rusqlite::ErrorCode::ConstraintViolation =>
        {
            Err("Mã tài khoản sandbox đã tồn tại".to_string())
        }
        Err(e) => Err(e.to_string()),
    }
}

fn list_cli_sandbox_accounts_on(
    c: &Connection,
    provider: &str,
) -> rusqlite::Result<Vec<CliSandboxAccountRow>> {
    let mut stmt = c.prepare(&format!(
        "SELECT {CLI_SANDBOX_COLUMNS} FROM cli_sandbox_account WHERE provider = ?1 ORDER BY created_at, id"
    ))?;
    let rows = stmt.query_map(params![provider], map_cli_sandbox_account)?;
    rows.collect()
}

fn list_all_cli_sandbox_accounts_on(c: &Connection) -> rusqlite::Result<Vec<CliSandboxAccountRow>> {
    let mut stmt = c.prepare(&format!(
        "SELECT {CLI_SANDBOX_COLUMNS} FROM cli_sandbox_account ORDER BY provider, created_at, id"
    ))?;
    let rows = stmt.query_map([], map_cli_sandbox_account)?;
    rows.collect()
}

fn get_cli_sandbox_account_on(
    c: &Connection,
    provider: &str,
    id: &str,
) -> rusqlite::Result<Option<CliSandboxAccountRow>> {
    let mut stmt = c.prepare(&format!(
        "SELECT {CLI_SANDBOX_COLUMNS} FROM cli_sandbox_account WHERE provider = ?1 AND id = ?2"
    ))?;
    let mut rows = stmt.query_map(params![provider, id], map_cli_sandbox_account)?;
    rows.next().transpose()
}

/// Xóa tài khoản và mọi liên kết conversation → (provider, tài khoản) của nó trong một transaction.
fn delete_cli_sandbox_account_on(
    c: &Connection,
    provider: &str,
    id: &str,
) -> rusqlite::Result<bool> {
    let tx = c.unchecked_transaction()?;
    tx.execute(
        "DELETE FROM conversation_cli_account WHERE provider = ?1 AND account_id = ?2",
        params![provider, id],
    )?;
    let removed = tx.execute(
        "DELETE FROM cli_sandbox_account WHERE provider = ?1 AND id = ?2",
        params![provider, id],
    )?;
    tx.commit()?;
    Ok(removed > 0)
}

fn rename_cli_sandbox_account_on(
    c: &Connection,
    provider: &str,
    id: &str,
    label: &str,
) -> rusqlite::Result<bool> {
    c.execute(
        "UPDATE cli_sandbox_account SET label = ?3 WHERE provider = ?1 AND id = ?2",
        params![provider, id, label],
    )
    .map(|n| n > 0)
}

fn set_cli_sandbox_sharing_on(
    c: &Connection,
    provider: &str,
    id: &str,
    share_git: Option<bool>,
    share_ssh: Option<bool>,
) -> rusqlite::Result<bool> {
    c.execute(
        "UPDATE cli_sandbox_account
         SET share_git = COALESCE(?3, share_git), share_ssh = COALESCE(?4, share_ssh)
         WHERE provider = ?1 AND id = ?2",
        params![
            provider,
            id,
            share_git.map(i64::from),
            share_ssh.map(i64::from),
        ],
    )
    .map(|n| n > 0)
}

/// Gắn tài khoản CLI sandbox cho conversation (thay liên kết cũ). Tài khoản phải tồn tại.
fn set_conversation_cli_account_on(
    c: &Connection,
    conversation_id: &str,
    provider: &str,
    account_id: &str,
) -> Result<(), String> {
    let exists = get_cli_sandbox_account_on(c, provider, account_id)
        .map_err(|e| e.to_string())?
        .is_some();
    if !exists {
        return Err("Không tìm thấy tài khoản sandbox".to_string());
    }
    c.execute(
        "INSERT INTO conversation_cli_account (conversation_id, provider, account_id)
         VALUES (?1, ?2, ?3)
         ON CONFLICT(conversation_id) DO UPDATE
         SET provider = excluded.provider, account_id = excluded.account_id",
        params![conversation_id, provider, account_id],
    )
    .map(|_| ())
    .map_err(|e| e.to_string())
}

fn get_conversation_cli_account_on(
    c: &Connection,
    conversation_id: &str,
) -> Option<ConversationCliAccount> {
    c.query_row(
        "SELECT provider, account_id FROM conversation_cli_account WHERE conversation_id = ?1",
        params![conversation_id],
        |r| {
            Ok(ConversationCliAccount {
                provider: r.get(0)?,
                account_id: r.get(1)?,
            })
        },
    )
    .ok()
}

fn clear_conversation_cli_account_on(
    c: &Connection,
    conversation_id: &str,
) -> rusqlite::Result<()> {
    c.execute(
        "DELETE FROM conversation_cli_account WHERE conversation_id = ?1",
        params![conversation_id],
    )
    .map(|_| ())
}

fn conversations_for_cli_account_on(
    c: &Connection,
    provider: &str,
    account_id: &str,
) -> rusqlite::Result<Vec<String>> {
    let mut stmt = c.prepare(
        "SELECT conversation_id FROM conversation_cli_account WHERE provider = ?1 AND account_id = ?2",
    )?;
    let rows = stmt.query_map(params![provider, account_id], |r| r.get::<_, String>(0))?;
    rows.collect()
}

/// Thêm tài khoản CLI sandbox. `Err` khi cặp `(provider, id)` đã tồn tại hoặc DB lỗi.
#[allow(dead_code)]
pub fn save_cli_sandbox_account(row: &CliSandboxAccountRow) -> Result<(), String> {
    with_db_result(|c| Ok(insert_cli_sandbox_account_on(c, row)))?
}

/// Liệt kê các tài khoản CLI sandbox của một `provider` (`"claude-cli"` hoặc `"codex"`).
#[allow(dead_code)]
pub fn list_cli_sandbox_accounts(provider: &str) -> Result<Vec<CliSandboxAccountRow>, String> {
    with_db_result(|c| list_cli_sandbox_accounts_on(c, provider))
}

/// Liệt kê toàn bộ tài khoản CLI sandbox của mọi provider.
#[allow(dead_code)]
pub fn list_all_cli_sandbox_accounts() -> Result<Vec<CliSandboxAccountRow>, String> {
    with_db_result(list_all_cli_sandbox_accounts_on)
}

/// Lấy một tài khoản CLI sandbox theo `(provider, id)`.
#[allow(dead_code)]
pub fn get_cli_sandbox_account(
    provider: &str,
    id: &str,
) -> Result<Option<CliSandboxAccountRow>, String> {
    with_db_result(|c| get_cli_sandbox_account_on(c, provider, id))
}

/// Xóa tài khoản CLI sandbox và toàn bộ liên kết conversation của nó trong một transaction.
#[allow(dead_code)]
pub fn delete_cli_sandbox_account(provider: &str, id: &str) -> Result<bool, String> {
    with_db_result(|c| delete_cli_sandbox_account_on(c, provider, id))
}

/// Đổi nhãn tài khoản CLI sandbox. `Ok(false)` nếu không tồn tại.
#[allow(dead_code)]
pub fn rename_cli_sandbox_account(provider: &str, id: &str, label: &str) -> Result<bool, String> {
    with_db_result(|c| rename_cli_sandbox_account_on(c, provider, id, label))
}

/// Đặt cờ chia sẻ git/ssh (`None` giữ nguyên). `Ok(false)` nếu không tồn tại.
#[allow(dead_code)]
pub fn set_cli_sandbox_sharing(
    provider: &str,
    id: &str,
    share_git: Option<bool>,
    share_ssh: Option<bool>,
) -> Result<bool, String> {
    with_db_result(|c| set_cli_sandbox_sharing_on(c, provider, id, share_git, share_ssh))
}

/// Gắn conversation với tài khoản CLI sandbox. `Err` khi tài khoản không tồn tại.
#[allow(dead_code)]
pub fn set_conversation_cli_account(
    conversation_id: &str,
    provider: &str,
    account_id: &str,
) -> Result<(), String> {
    with_db_result(|c| {
        Ok(set_conversation_cli_account_on(
            c,
            conversation_id,
            provider,
            account_id,
        ))
    })?
}

/// Tài khoản CLI sandbox đang gắn cho conversation (nếu có).
#[allow(dead_code)]
pub fn get_conversation_cli_account(conversation_id: &str) -> Option<ConversationCliAccount> {
    with_db(|c| get_conversation_cli_account_on(c, conversation_id))
}

/// Gỡ tài khoản CLI sandbox khỏi conversation.
#[allow(dead_code)]
pub fn clear_conversation_cli_account(conversation_id: &str) -> Result<(), String> {
    with_db_result(|c| clear_conversation_cli_account_on(c, conversation_id))
}

/// Các conversation đang gắn với một tài khoản CLI sandbox `(provider, account_id)`.
#[allow(dead_code)]
pub fn conversations_for_cli_account(provider: &str, account_id: &str) -> Vec<String> {
    with_db(|c| conversations_for_cli_account_on(c, provider, account_id).ok()).unwrap_or_default()
}

/// Cấu hình tự gửi lại đã lưu của một conversation, None nếu chưa từng đặt
pub fn conversation_retry_config(conversation_id: &str) -> Option<RetryConfigDto> {
    with_db(|c| {
        c.query_row(
            "SELECT enabled, prompt, max_attempts, interval_minutes, use_quota_reset
             FROM conversation_retry_config WHERE conversation_id = ?1",
            params![conversation_id],
            |r| {
                Ok(RetryConfigDto {
                    conversation_id: conversation_id.to_string(),
                    enabled: r.get::<_, i64>(0)? != 0,
                    prompt: r.get(1)?,
                    max_attempts: r.get::<_, i64>(2)?.clamp(0, i64::from(u32::MAX)) as u32,
                    interval_minutes: r.get::<_, i64>(3)?.clamp(1, i64::from(u32::MAX)) as u32,
                    use_quota_reset: r.get::<_, i64>(4)? != 0,
                })
            },
        )
        .ok()
    })
}

/// Lưu cấu hình tự gửi lại của một conversation (ghi đè)
pub fn set_conversation_retry_config(cfg: &RetryConfigDto) -> bool {
    with_db(|c| {
        c.execute(
            "INSERT INTO conversation_retry_config
                 (conversation_id, enabled, prompt, max_attempts, interval_minutes, use_quota_reset, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
             ON CONFLICT(conversation_id) DO UPDATE SET
                 enabled = excluded.enabled,
                 prompt = excluded.prompt,
                 max_attempts = excluded.max_attempts,
                 interval_minutes = excluded.interval_minutes,
                 use_quota_reset = excluded.use_quota_reset,
                 updated_at = excluded.updated_at",
            params![
                cfg.conversation_id,
                cfg.enabled as i64,
                cfg.prompt,
                i64::from(cfg.max_attempts),
                i64::from(cfg.interval_minutes),
                cfg.use_quota_reset as i64,
                chrono::Utc::now().to_rfc3339(),
            ],
        )
        .ok()
    })
    .is_some()
}

/// Thêm một tin nhắn hẹn giờ gửi
pub fn insert_scheduled_send(s: &ScheduledSendDto) -> bool {
    with_db(|c| {
        c.execute(
            "INSERT INTO scheduled_sends
                 (id, conversation_id, project_path, model, agent_name, prompt, run_at, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
            params![
                s.id,
                s.conversation_id,
                s.project_path,
                s.model,
                s.agent_name,
                s.prompt,
                s.run_at,
                s.created_at,
            ],
        )
        .ok()
    })
    .is_some()
}

/// Các tin nhắn hẹn giờ còn chờ, sớm nhất trước
pub fn list_scheduled_sends() -> Vec<ScheduledSendDto> {
    with_db(|c| {
        let mut stmt = c
            .prepare(
                "SELECT id, conversation_id, project_path, model, agent_name, prompt, run_at, created_at
                 FROM scheduled_sends ORDER BY run_at ASC",
            )
            .ok()?;
        let rows = stmt
            .query_map([], scheduled_send_from_row)
            .ok()?
            .filter_map(Result::ok)
            .collect();
        Some(rows)
    })
    .unwrap_or_default()
}

/// Một tin nhắn hẹn giờ theo id, `None` nếu đã gửi hoặc đã hủy
pub fn get_scheduled_send(id: &str) -> Option<ScheduledSendDto> {
    with_db(|c| {
        c.query_row(
            "SELECT id, conversation_id, project_path, model, agent_name, prompt, run_at, created_at
             FROM scheduled_sends WHERE id = ?1",
            params![id],
            scheduled_send_from_row,
        )
        .ok()
    })
}

/// Xóa tin nhắn hẹn giờ. Trả về true nếu có dòng bị xóa: đây là bước "nhận" lịch để gửi,
/// nên hủy và gửi cùng lúc chỉ một bên thắng.
pub fn delete_scheduled_send(id: &str) -> bool {
    with_db(|c| {
        c.execute("DELETE FROM scheduled_sends WHERE id = ?1", params![id])
            .ok()
    })
    .map(|n| n > 0)
    .unwrap_or(false)
}

fn scheduled_send_from_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<ScheduledSendDto> {
    Ok(ScheduledSendDto {
        id: r.get(0)?,
        conversation_id: r.get(1)?,
        project_path: r.get(2)?,
        model: r.get(3)?,
        agent_name: r.get(4)?,
        prompt: r.get(5)?,
        run_at: r.get(6)?,
        created_at: r.get(7)?,
    })
}

/// Ghi quyết định chờ người dùng cho một conversation (ghi đè quyết định cũ)
pub fn set_retry_decision(d: &RetryDecisionDto, request: &ChatSendRequest) -> bool {
    let Ok(request_json) = serde_json::to_string(request) else {
        return false;
    };
    with_db(|c| {
        c.execute(
            "INSERT INTO retry_decisions
                 (conversation_id, provider, reason, attempt, max_attempts, request_json, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
             ON CONFLICT(conversation_id) DO UPDATE SET
                 provider = excluded.provider,
                 reason = excluded.reason,
                 attempt = excluded.attempt,
                 max_attempts = excluded.max_attempts,
                 request_json = excluded.request_json,
                 created_at = excluded.created_at",
            params![
                d.conversation_id,
                d.provider,
                d.reason,
                i64::from(d.attempt),
                i64::from(d.max_attempts),
                request_json,
                d.created_at,
            ],
        )
        .ok()
    })
    .is_some()
}

/// Các quyết định đang chờ, mới nhất trước
pub fn list_retry_decisions() -> Vec<RetryDecisionDto> {
    with_db(|c| {
        let mut stmt = c
            .prepare(
                "SELECT conversation_id, provider, reason, attempt, max_attempts, created_at
                 FROM retry_decisions ORDER BY created_at DESC",
            )
            .ok()?;
        let rows = stmt
            .query_map([], retry_decision_from_row)
            .ok()?
            .filter_map(Result::ok)
            .collect();
        Some(rows)
    })
    .unwrap_or_default()
}

/// Quyết định và request gốc của một conversation, `None` nếu không có
pub fn get_retry_decision(conversation_id: &str) -> Option<(RetryDecisionDto, ChatSendRequest)> {
    with_db(|c| {
        c.query_row(
            "SELECT conversation_id, provider, reason, attempt, max_attempts, created_at, request_json
             FROM retry_decisions WHERE conversation_id = ?1",
            params![conversation_id],
            |r| {
                let dto = retry_decision_from_row(r)?;
                let json: String = r.get(6)?;
                let request: ChatSendRequest = serde_json::from_str(&json).map_err(|e| {
                    rusqlite::Error::FromSqlConversionFailure(
                        6,
                        rusqlite::types::Type::Text,
                        Box::new(e),
                    )
                })?;
                Ok((dto, request))
            },
        )
        .ok()
    })
}

/// Xóa quyết định. Trả về true nếu có dòng bị xóa: đây là bước "nhận" quyết định,
/// nên xác nhận và bỏ qua không cùng xử lý một quyết định.
/// Lịch gửi lại đang chờ (JSON của `retry::StoredWaiting`), để còn sau khi khởi động lại server.
pub fn put_retry_waiting(conversation_id: &str, data: &str) -> bool {
    with_db(|c| {
        c.execute(
            "INSERT INTO retry_waiting (conversation_id, data, updated_at)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(conversation_id) DO UPDATE SET
                 data = excluded.data,
                 updated_at = excluded.updated_at",
            params![conversation_id, data, chrono::Utc::now().to_rfc3339()],
        )
        .ok()
    })
    .is_some()
}

pub fn delete_retry_waiting(conversation_id: &str) -> bool {
    with_db(|c| {
        c.execute(
            "DELETE FROM retry_waiting WHERE conversation_id = ?1",
            params![conversation_id],
        )
        .ok()
    })
    .map(|n| n > 0)
    .unwrap_or(false)
}

/// Toàn bộ lịch gửi lại đang chờ đã lưu: (conversation_id, JSON)
pub fn list_retry_waiting() -> Vec<(String, String)> {
    with_db(|c| {
        let mut stmt = c
            .prepare("SELECT conversation_id, data FROM retry_waiting")
            .ok()?;
        let rows = stmt
            .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
            .ok()?;
        Some(rows.filter_map(|r| r.ok()).collect())
    })
    .unwrap_or_default()
}

pub fn delete_retry_decision(conversation_id: &str) -> bool {
    with_db(|c| {
        c.execute(
            "DELETE FROM retry_decisions WHERE conversation_id = ?1",
            params![conversation_id],
        )
        .ok()
    })
    .map(|n| n > 0)
    .unwrap_or(false)
}

fn retry_decision_from_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<RetryDecisionDto> {
    Ok(RetryDecisionDto {
        conversation_id: r.get(0)?,
        provider: r.get(1)?,
        reason: r.get(2)?,
        attempt: r.get::<_, i64>(3)?.clamp(0, i64::from(u32::MAX)) as u32,
        max_attempts: r.get::<_, i64>(4)?.clamp(0, i64::from(u32::MAX)) as u32,
        created_at: r.get(5)?,
    })
}

/// Mã tin nhắn của app được giữ tối đa thời gian này (đủ cho mọi lần thử lại)
const CLIENT_MESSAGE_KEEP_DAYS: i64 = 7;

/// Đã đăng ký mã, đang khởi chạy lượt (chưa biết kết quả)
pub const CLIENT_MSG_PENDING: &str = "pending";
/// Lượt đã được provider hoặc hàng đợi nhận (có thể chưa có id conversation)
pub const CLIENT_MSG_ACCEPTED: &str = "accepted";
/// Chắc chắn chưa khởi chạy gì: gửi lại cùng mã được phép chạy
pub const CLIENT_MSG_FAILED: &str = "failed";
/// Không xác định được kết quả (mất ACK, server restart giữa chừng): KHÔNG khởi chạy lại
pub const CLIENT_MSG_UNKNOWN: &str = "unknown";

/// Mã của lần chạy tiến trình này. Dòng `pending` của lần chạy khác không còn ai hoàn tất nên coi là `unknown`.
pub fn process_boot_id() -> &'static str {
    static BOOT: OnceLock<String> = OnceLock::new();
    BOOT.get_or_init(|| uuid::Uuid::new_v4().to_string())
}

/// Đánh thức người chờ kết quả gửi tin (`GET /api/chat/message-status?wait`) khi bản ghi đổi
pub fn client_message_notify() -> &'static tokio::sync::Notify {
    static NOTIFY: OnceLock<tokio::sync::Notify> = OnceLock::new();
    NOTIFY.get_or_init(tokio::sync::Notify::new)
}

/// Một bản ghi trong `chat_client_messages`
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ClientMessageRecord {
    pub client_id: String,
    pub conversation_id: String,
    /// Dấu nhận biết nội dung (sha256). Rỗng: không so khớp (dòng cũ hoặc lượt nội bộ)
    pub fingerprint: String,
    /// sha256 của nội dung chữ đã cắt khoảng trắng: để gắn mã với bước người dùng của scanner
    pub prompt_digest: String,
    pub status: String,
    pub error: String,
    pub source: String,
    pub delivery: String,
    pub project_path: String,
    pub boot_id: String,
    pub created_at: String,
    pub updated_at: String,
}

impl ClientMessageRecord {
    /// Trạng thái hiệu lực: `pending` của lần chạy server khác (đã restart) không còn ai hoàn tất → `unknown`
    pub fn effective_status(&self, boot_id: &str) -> &str {
        if self.status == CLIENT_MSG_PENDING && self.boot_id != boot_id {
            CLIENT_MSG_UNKNOWN
        } else {
            &self.status
        }
    }
}

/// Kết quả đăng ký mã tin nhắn
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ClaimOutcome {
    /// Mã mới: được phép khởi chạy
    Fresh,
    /// Mã đã có nhưng lần trước thất bại chắc chắn: đã chuyển lại `pending`, được phép khởi chạy
    Retry,
    /// Mã đã có (đang chạy, đã nhận, hoặc không xác định): KHÔNG khởi chạy lại
    Existing(ClientMessageRecord),
    /// Cùng mã nhưng nội dung khác
    Conflict(ClientMessageRecord),
}

/// Đầu vào của `claim_client_message`
pub struct ClaimRequest<'a> {
    pub client_id: &'a str,
    pub conversation_id: &'a str,
    /// Rỗng: không kiểm tra nội dung (lượt nội bộ như `handoff:`)
    pub fingerprint: &'a str,
    pub prompt_digest: &'a str,
}

const CLIENT_MESSAGE_COLUMNS: &str =
    "client_id, conversation_id, fingerprint, prompt_digest, status, error, \
     source, delivery, project_path, boot_id, created_at, updated_at";

fn client_message_from_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<ClientMessageRecord> {
    Ok(ClientMessageRecord {
        client_id: r.get(0)?,
        conversation_id: r.get(1)?,
        fingerprint: r.get(2)?,
        prompt_digest: r.get(3)?,
        status: r.get(4)?,
        error: r.get(5)?,
        source: r.get(6)?,
        delivery: r.get(7)?,
        project_path: r.get(8)?,
        boot_id: r.get(9)?,
        created_at: r.get(10)?,
        updated_at: r.get(11)?,
    })
}

/// Chạy một thao tác DB và giữ lại lỗi (khác `with_db`: phân biệt "DB lỗi" với "không có dòng")
fn with_db_result<T>(f: impl FnOnce(&Connection) -> rusqlite::Result<T>) -> Result<T, String> {
    let cell = DB.get_or_init(|| open().map(Mutex::new));
    let Some(mutex) = cell.as_ref() else {
        return Err("không mở được cơ sở dữ liệu".to_string());
    };
    let guard = mutex
        .lock()
        .map_err(|_| "khóa cơ sở dữ liệu bị hỏng".to_string())?;
    f(&guard).map_err(|e| e.to_string())
}

/// Đăng ký mã tin nhắn của app TRƯỚC khi khởi chạy lượt, nguyên tử trong một transaction.
/// `Err`: không ghi được DB, nghĩa là chưa có gì chạy và không được chạy (khác với trùng mã).
pub fn claim_client_message(req: &ClaimRequest<'_>) -> Result<ClaimOutcome, String> {
    let outcome = with_db_result(|c| {
        claim_client_message_on(c, req, process_boot_id(), &chrono::Utc::now().to_rfc3339())
    })?;
    client_message_notify().notify_waiters();
    Ok(outcome)
}

/// Phần thuần của `claim_client_message` (có kiểm thử với kết nối trong bộ nhớ)
pub(crate) fn claim_client_message_on(
    c: &Connection,
    req: &ClaimRequest<'_>,
    boot_id: &str,
    now_rfc3339: &str,
) -> rusqlite::Result<ClaimOutcome> {
    let cutoff = chrono::DateTime::parse_from_rfc3339(now_rfc3339)
        .map(|t| t - chrono::Duration::days(CLIENT_MESSAGE_KEEP_DAYS))
        .map(|t| t.to_rfc3339())
        .unwrap_or_default();
    let tx = rusqlite::Transaction::new_unchecked(c, rusqlite::TransactionBehavior::Immediate)?;
    tx.execute(
        "DELETE FROM chat_client_messages WHERE created_at < ?1",
        params![cutoff],
    )?;
    let existing = tx
        .query_row(
            &format!(
                "SELECT {CLIENT_MESSAGE_COLUMNS} FROM chat_client_messages WHERE client_id = ?1"
            ),
            params![req.client_id],
            client_message_from_row,
        )
        .map(Some)
        .or_else(|e| match e {
            rusqlite::Error::QueryReturnedNoRows => Ok(None),
            other => Err(other),
        })?;
    let outcome = match existing {
        None => {
            tx.execute(
                "INSERT INTO chat_client_messages
                    (client_id, conversation_id, created_at, fingerprint, prompt_digest, status, error,
                     source, delivery, project_path, boot_id, updated_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, 'pending', '', '', '', '', ?6, ?3)",
                params![
                    req.client_id,
                    req.conversation_id,
                    now_rfc3339,
                    req.fingerprint,
                    req.prompt_digest,
                    boot_id
                ],
            )?;
            ClaimOutcome::Fresh
        }
        Some(row)
            if !req.fingerprint.is_empty()
                && !row.fingerprint.is_empty()
                && row.fingerprint != req.fingerprint =>
        {
            ClaimOutcome::Conflict(row)
        }
        Some(row) if row.status == CLIENT_MSG_FAILED => {
            tx.execute(
                "UPDATE chat_client_messages
                 SET status = 'pending', error = '', boot_id = ?2, updated_at = ?3,
                     fingerprint = CASE WHEN fingerprint = '' THEN ?4 ELSE fingerprint END,
                     prompt_digest = CASE WHEN prompt_digest = '' THEN ?5 ELSE prompt_digest END
                 WHERE client_id = ?1",
                params![
                    req.client_id,
                    boot_id,
                    now_rfc3339,
                    req.fingerprint,
                    req.prompt_digest
                ],
            )?;
            ClaimOutcome::Retry
        }
        Some(row) => ClaimOutcome::Existing(row),
    };
    tx.commit()?;
    Ok(outcome)
}

/// Mã tin nhắn hiện tại (lỗi DB trả `Err`, chưa có mã trả `Ok(None)`)
pub fn client_message_get(client_id: &str) -> Result<Option<ClientMessageRecord>, String> {
    with_db_result(|c| {
        match c.query_row(
            &format!(
                "SELECT {CLIENT_MESSAGE_COLUMNS} FROM chat_client_messages WHERE client_id = ?1"
            ),
            params![client_id],
            client_message_from_row,
        ) {
            Ok(row) => Ok(Some(row)),
            Err(rusqlite::Error::QueryReturnedNoRows) => Ok(None),
            Err(e) => Err(e),
        }
    })
}

/// Mã tin nhắn đã được đăng ký và chưa thất bại chắc chắn (lượt đã nhận hoặc chưa rõ kết quả)
pub fn client_message_claimed(client_id: &str) -> bool {
    matches!(
        client_message_get(client_id),
        Ok(Some(row)) if row.status != CLIENT_MSG_FAILED
    )
}

/// Lượt đã được nhận (khởi chạy xong hoặc đã vào hàng đợi). Chỉ điền các trường có giá trị (trường rỗng giữ
/// nguyên giá trị cũ), và không đổi dòng đã `failed`.
pub fn client_message_accepted(
    client_id: &str,
    conversation_id: &str,
    source: &str,
    delivery: &str,
    project_path: &str,
) {
    let now = chrono::Utc::now().to_rfc3339();
    let result = with_db_result(|c| {
        c.execute(
            "UPDATE chat_client_messages
             SET status = 'accepted', error = '', updated_at = ?6,
                 conversation_id = CASE WHEN ?2 <> '' THEN ?2 ELSE conversation_id END,
                 source = CASE WHEN ?3 <> '' THEN ?3 ELSE source END,
                 delivery = CASE WHEN ?4 <> '' THEN ?4 ELSE delivery END,
                 project_path = CASE WHEN ?5 <> '' THEN ?5 ELSE project_path END
             WHERE client_id = ?1 AND status IN ('pending', 'unknown', 'accepted')",
            params![
                client_id,
                conversation_id,
                source,
                delivery,
                project_path,
                now
            ],
        )
    });
    if let Err(e) = result {
        eprintln!("[CHAT_SEND] không ghi được trạng thái đã nhận của {client_id}: {e}");
    }
    client_message_notify().notify_waiters();
}

/// Provider vừa báo id conversation của lượt mang mã này (có thể đến sau khi phản hồi gửi đã trả về).
/// Chỉ điền id còn thiếu. Dòng `unknown` chuyển thành `accepted` vì lượt đã đăng ký thật; dòng `pending` giữ
/// nguyên trạng thái (kết quả khởi chạy do `client_message_accepted` / `client_message_failed` chốt).
pub fn client_message_conversation_known(client_id: &str, conversation_id: &str) {
    if client_id.is_empty() || conversation_id.is_empty() {
        return;
    }
    let now = chrono::Utc::now().to_rfc3339();
    let result = with_db_result(|c| {
        client_message_conversation_known_on(c, client_id, conversation_id, &now)
    });
    if let Err(e) = result {
        eprintln!("[CHAT_SEND] không gắn được conversation cho mã {client_id}: {e}");
    }
    client_message_notify().notify_waiters();
}

pub(crate) fn client_message_conversation_known_on(
    c: &Connection,
    client_id: &str,
    conversation_id: &str,
    now_rfc3339: &str,
) -> rusqlite::Result<usize> {
    c.execute(
        "UPDATE chat_client_messages
         SET conversation_id = CASE WHEN conversation_id = '' OR status = 'unknown'
                                    THEN ?2 ELSE conversation_id END,
             status = CASE WHEN status = 'unknown' THEN 'accepted' ELSE status END,
             error = CASE WHEN status = 'unknown' THEN '' ELSE error END,
             updated_at = ?3
         WHERE client_id = ?1 AND status IN ('pending', 'unknown', 'accepted')
           AND (conversation_id = '' OR status = 'unknown')",
        params![client_id, conversation_id, now_rfc3339],
    )
}

/// Lượt chắc chắn chưa khởi chạy: gửi lại cùng mã được phép chạy. Không đổi dòng đã nhận.
pub fn client_message_failed(client_id: &str, error: &str) {
    set_pending_client_message_status(client_id, CLIENT_MSG_FAILED, error);
}

/// Không xác định được lượt đã chạy hay chưa: giữ mã, không cho khởi chạy lại. Không đổi dòng đã nhận.
pub fn client_message_unknown(client_id: &str, reason: &str) {
    set_pending_client_message_status(client_id, CLIENT_MSG_UNKNOWN, reason);
}

fn set_pending_client_message_status(client_id: &str, status: &str, error: &str) {
    let now = chrono::Utc::now().to_rfc3339();
    let result = with_db_result(|c| {
        c.execute(
            "UPDATE chat_client_messages SET status = ?2, error = ?3, updated_at = ?4
             WHERE client_id = ?1 AND status = 'pending'",
            params![client_id, status, error, now],
        )
    });
    if let Err(e) = result {
        eprintln!("[CHAT_SEND] không ghi được trạng thái {status} của {client_id}: {e}");
    }
    client_message_notify().notify_waiters();
}

/// Các mã tin nhắn đã gửi vào một conversation, theo thời gian nhận. Dùng gắn `clientMessageId` với bước
/// người dùng (khớp `prompt_digest` với nội dung bước và `created_at` với thời điểm bước).
pub fn client_message_links(conversation_id: &str) -> Vec<ClientMessageRecord> {
    with_db(|c| {
        let mut stmt = c
            .prepare(&format!(
                "SELECT {CLIENT_MESSAGE_COLUMNS} FROM chat_client_messages
                 WHERE conversation_id = ?1 AND client_id NOT LIKE 'handoff:%'
                 ORDER BY created_at"
            ))
            .ok()?;
        let rows = stmt
            .query_map(params![conversation_id], client_message_from_row)
            .ok()?;
        Some(rows.flatten().collect::<Vec<_>>())
    })
    .unwrap_or_default()
}

#[cfg(test)]
mod client_message_tests {
    use super::*;

    fn mem() -> Connection {
        let c = Connection::open_in_memory().unwrap();
        c.execute_batch(
            "CREATE TABLE chat_client_messages (
                 client_id TEXT PRIMARY KEY,
                 conversation_id TEXT NOT NULL,
                 created_at TEXT NOT NULL
             );",
        )
        .unwrap();
        add_missing_columns(&c, "chat_client_messages", CLIENT_MESSAGE_EXTRA_COLUMNS);
        c
    }

    fn req<'a>(id: &'a str, fp: &'a str) -> ClaimRequest<'a> {
        ClaimRequest {
            client_id: id,
            conversation_id: "",
            fingerprint: fp,
            prompt_digest: "d",
        }
    }

    const NOW: &str = "2026-12-02T10:00:00+00:00";

    fn status_of(c: &Connection, id: &str) -> String {
        c.query_row(
            "SELECT status FROM chat_client_messages WHERE client_id = ?1",
            params![id],
            |r| r.get(0),
        )
        .unwrap()
    }

    #[test]
    fn same_client_id_is_claimed_once() {
        let c = mem();
        assert_eq!(
            claim_client_message_on(&c, &req("m1", "f"), "b1", NOW).unwrap(),
            ClaimOutcome::Fresh
        );
        assert!(matches!(
            claim_client_message_on(&c, &req("m1", "f"), "b1", NOW).unwrap(),
            ClaimOutcome::Existing(r) if r.status == CLIENT_MSG_PENDING
        ));
        assert_eq!(
            claim_client_message_on(&c, &req("m2", "f"), "b1", NOW).unwrap(),
            ClaimOutcome::Fresh
        );
    }

    #[test]
    fn same_key_different_payload_is_a_conflict_and_changes_nothing() {
        let c = mem();
        claim_client_message_on(&c, &req("m1", "payload-a"), "b1", NOW).unwrap();
        assert!(matches!(
            claim_client_message_on(&c, &req("m1", "payload-b"), "b1", NOW).unwrap(),
            ClaimOutcome::Conflict(r) if r.fingerprint == "payload-a"
        ));
        // Dòng giữ nguyên: lần gửi đúng nội dung vẫn là trùng, không phải mã mới
        assert!(matches!(
            claim_client_message_on(&c, &req("m1", "payload-a"), "b1", NOW).unwrap(),
            ClaimOutcome::Existing(_)
        ));
    }

    #[test]
    fn empty_fingerprint_skips_the_payload_check() {
        let c = mem();
        claim_client_message_on(&c, &req("m1", "payload-a"), "b1", NOW).unwrap();
        assert!(matches!(
            claim_client_message_on(&c, &req("m1", ""), "b1", NOW).unwrap(),
            ClaimOutcome::Existing(_)
        ));
    }

    #[test]
    fn failed_claim_can_be_retried_but_unknown_and_accepted_cannot() {
        let c = mem();
        claim_client_message_on(&c, &req("m1", "f"), "b1", NOW).unwrap();
        c.execute(
            "UPDATE chat_client_messages SET status = 'failed', error = 'lỗi' WHERE client_id = 'm1'",
            [],
        )
        .unwrap();
        assert_eq!(
            claim_client_message_on(&c, &req("m1", "f"), "b2", NOW).unwrap(),
            ClaimOutcome::Retry
        );
        assert_eq!(status_of(&c, "m1"), CLIENT_MSG_PENDING);
        for status in ["unknown", "accepted", "pending"] {
            c.execute(
                "UPDATE chat_client_messages SET status = ?1 WHERE client_id = 'm1'",
                params![status],
            )
            .unwrap();
            assert!(
                matches!(
                    claim_client_message_on(&c, &req("m1", "f"), "b2", NOW).unwrap(),
                    ClaimOutcome::Existing(_)
                ),
                "trạng thái {status} không được chạy lại"
            );
        }
    }

    #[test]
    fn pending_from_another_boot_reads_as_unknown() {
        let c = mem();
        claim_client_message_on(&c, &req("m1", "f"), "boot-cũ", NOW).unwrap();
        let ClaimOutcome::Existing(row) =
            claim_client_message_on(&c, &req("m1", "f"), "boot-mới", NOW).unwrap()
        else {
            panic!("phải là trùng mã");
        };
        assert_eq!(row.effective_status("boot-cũ"), CLIENT_MSG_PENDING);
        assert_eq!(row.effective_status("boot-mới"), CLIENT_MSG_UNKNOWN);
    }

    #[test]
    fn database_error_is_reported_not_treated_as_duplicate() {
        // Không có bảng: lỗi DB phải là Err, không được giả làm Fresh hay Existing
        let c = Connection::open_in_memory().unwrap();
        assert!(claim_client_message_on(&c, &req("m1", "f"), "b1", NOW).is_err());
    }

    #[test]
    fn old_claims_are_pruned() {
        let c = mem();
        let old = "2026-11-01T10:00:00+00:00";
        assert_eq!(
            claim_client_message_on(&c, &req("old", "f"), "b1", old).unwrap(),
            ClaimOutcome::Fresh
        );
        // Sau khi quá hạn giữ, cùng mã được nhận lại như lượt mới
        assert_eq!(
            claim_client_message_on(&c, &req("new", "f"), "b1", NOW).unwrap(),
            ClaimOutcome::Fresh
        );
        assert_eq!(
            claim_client_message_on(&c, &req("old", "f"), "b1", NOW).unwrap(),
            ClaimOutcome::Fresh
        );
    }

    #[test]
    fn concurrent_claims_of_one_key_let_exactly_one_run() {
        use std::sync::{Arc, Mutex as StdMutex};
        // Cùng cách dùng như `with_db`: một kết nối chia sẻ sau Mutex
        let shared = Arc::new(StdMutex::new(mem()));
        let handles: Vec<_> = (0..24)
            .map(|_| {
                let shared = Arc::clone(&shared);
                std::thread::spawn(move || {
                    let c = shared.lock().unwrap();
                    claim_client_message_on(&c, &req("race", "f"), "b1", NOW).unwrap()
                })
            })
            .collect();
        let outcomes: Vec<_> = handles.into_iter().map(|h| h.join().unwrap()).collect();
        let runs = outcomes
            .iter()
            .filter(|o| matches!(o, ClaimOutcome::Fresh | ClaimOutcome::Retry))
            .count();
        assert_eq!(runs, 1, "chỉ một lần gửi được chạy");
        assert!(outcomes
            .iter()
            .all(|o| matches!(o, ClaimOutcome::Fresh | ClaimOutcome::Existing(_))));
    }

    #[test]
    fn concurrent_retries_of_a_failed_key_let_exactly_one_run() {
        use std::sync::{Arc, Mutex as StdMutex};
        let c = mem();
        claim_client_message_on(&c, &req("race", "f"), "b1", NOW).unwrap();
        c.execute(
            "UPDATE chat_client_messages SET status = 'failed' WHERE client_id = 'race'",
            [],
        )
        .unwrap();
        let shared = Arc::new(StdMutex::new(c));
        let handles: Vec<_> = (0..24)
            .map(|_| {
                let shared = Arc::clone(&shared);
                std::thread::spawn(move || {
                    let c = shared.lock().unwrap();
                    claim_client_message_on(&c, &req("race", "f"), "b2", NOW).unwrap()
                })
            })
            .collect();
        let runs = handles
            .into_iter()
            .map(|h| h.join().unwrap())
            .filter(|o| matches!(o, ClaimOutcome::Retry))
            .count();
        assert_eq!(runs, 1);
    }

    #[test]
    fn late_conversation_id_fills_in_and_promotes_unknown_only() {
        let c = mem();
        claim_client_message_on(&c, &req("m1", "f"), "b1", NOW).unwrap();
        let set = |status: &str, conv: &str| {
            c.execute(
                "UPDATE chat_client_messages SET status = ?1, conversation_id = ?2 WHERE client_id = 'm1'",
                params![status, conv],
            )
            .unwrap();
        };
        let known = |conv: &str| {
            client_message_conversation_known_on(&c, "m1", conv, NOW).unwrap();
            c.query_row(
                "SELECT status, conversation_id FROM chat_client_messages WHERE client_id = 'm1'",
                [],
                |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)),
            )
            .unwrap()
        };
        set("pending", "");
        assert_eq!(known("c1"), ("pending".into(), "c1".into()));
        assert_eq!(
            known("c2"),
            ("pending".into(), "c1".into()),
            "không ghi đè id đã có"
        );
        set("unknown", "");
        assert_eq!(known("c3"), ("accepted".into(), "c3".into()));
        set("failed", "");
        assert_eq!(
            known("c4"),
            ("failed".into(), "".into()),
            "dòng thất bại không đổi"
        );
    }

    #[test]
    fn legacy_rows_default_to_accepted() {
        let c = Connection::open_in_memory().unwrap();
        c.execute_batch(
            "CREATE TABLE chat_client_messages (
                 client_id TEXT PRIMARY KEY, conversation_id TEXT NOT NULL, created_at TEXT NOT NULL);
             INSERT INTO chat_client_messages VALUES ('cũ', 'c1', '2026-12-01T10:00:00+00:00');",
        )
        .unwrap();
        add_missing_columns(&c, "chat_client_messages", CLIENT_MESSAGE_EXTRA_COLUMNS);
        assert!(matches!(
            claim_client_message_on(&c, &req("cũ", "f"), "b1", NOW).unwrap(),
            ClaimOutcome::Existing(r) if r.status == CLIENT_MSG_ACCEPTED && r.conversation_id == "c1"
        ));
    }
}

#[cfg(test)]
mod migration_tests {
    use super::*;

    #[test]
    fn migrate_schema_upgrades_old_hidden_tables_and_keeps_rows() {
        let conn = Connection::open_in_memory().unwrap();
        // Schema cũ (chỉ 2 cột) với dữ liệu người dùng đã ẩn từ trước
        conn.execute_batch(
            "CREATE TABLE hidden_conversations (conversation_id TEXT PRIMARY KEY, hidden_at TEXT NOT NULL);
             CREATE TABLE hidden_projects (project_name TEXT PRIMARY KEY, hidden_at TEXT NOT NULL);
             INSERT INTO hidden_conversations VALUES ('c1', '2026-12-11T00:00:00Z');
             INSERT INTO hidden_projects VALUES ('old-proj', '2026-12-11T00:00:00Z');",
        )
        .unwrap();
        migrate_schema(&conn);
        // Chạy lại lần nữa không được lỗi (idempotent)
        migrate_schema(&conn);

        let (title, source): (String, String) = conn
            .query_row(
                "SELECT title, source FROM hidden_conversations WHERE conversation_id = 'c1'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!((title.as_str(), source.as_str()), ("", ""));
        let count: i64 = conn
            .query_row(
                "SELECT session_count FROM hidden_projects WHERE project_name = 'old-proj'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(count, 0);
        // Ghi bản ghi mới với đủ cột phải chạy được
        conn.execute(
            "INSERT INTO hidden_conversations
                 (conversation_id, hidden_at, title, project_name, project_path, source)
             VALUES ('c2', 'x', 't', 'p', '/p', 'agy')",
            [],
        )
        .unwrap();
    }
}

/// Nhóm Zalo đã gặp qua webhook: thư mục `ZaloBot_<chat_id>` và conversation gắn với nhóm
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ZaloGroupRow {
    pub chat_id: String,
    /// `PRIVATE` (chat riêng) hoặc `GROUP`
    pub chat_type: String,
    /// Thư mục project đã chọn bằng `/select` (đường dẫn tuyệt đối); rỗng = thư mục `ZaloBot_<id>`
    pub project_dir: String,
    /// Danh sách project (JSON mảng tên) của lần `/start` gần nhất, dùng cho `/select <số>`
    pub project_list: String,
    /// Loại danh sách gần nhất: `project` (`/start`), `conversation` (`/list`) hoặc rỗng.
    /// Quyết định `/select <số>` chọn project hay conversation.
    pub last_list_kind: String,
    /// Danh sách conversation (JSON mảng `{id, title}`) của lần `/list` gần nhất
    pub conversation_list: String,
    /// Danh sách model (JSON mảng `{id, label}`) của lần `/model` gần nhất, dùng cho `/s <số>`
    pub model_list: String,
    /// Trang đang hiện của danh sách gần nhất (từ 1), đổi bằng `/next` và `/prev`
    pub list_page: i64,
    pub title: String,
    pub folder_path: String,
    /// Rỗng tới khi có lượt đầu tiên (conversation được tạo khi chạy prompt)
    pub conversation_id: String,
    pub created_at: String,
    pub updated_at: String,
}

fn zalo_group_from_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<ZaloGroupRow> {
    Ok(ZaloGroupRow {
        chat_id: r.get(0)?,
        title: r.get(1)?,
        folder_path: r.get(2)?,
        conversation_id: r.get(3)?,
        created_at: r.get(4)?,
        updated_at: r.get(5)?,
        chat_type: r.get(6)?,
        project_dir: r.get(7)?,
        project_list: r.get(8)?,
        last_list_kind: r.get(9)?,
        conversation_list: r.get(10)?,
        model_list: r.get(11)?,
        list_page: r.get(12)?,
    })
}

const ZALO_GROUP_COLUMNS: &str =
    "chat_id, title, folder_path, conversation_id, created_at, updated_at, chat_type, project_dir, project_list, last_list_kind, conversation_list, model_list, list_page";

/// Tạo dòng nhóm nếu chưa có và cập nhật tên nhóm. `true` nếu nhóm mới.
pub fn zalo_group_ensure(chat_id: &str, chat_type: &str, title: &str, folder_path: &str) -> bool {
    let now = chrono::Utc::now().to_rfc3339();
    with_db(|c| {
        let n = c
            .execute(
                "INSERT OR IGNORE INTO zalo_groups
                     (chat_id, title, folder_path, conversation_id, created_at, updated_at, chat_type)
                 VALUES (?1, ?2, ?3, '', ?4, ?4, ?5)",
                params![chat_id, title, folder_path, now, chat_type],
            )
            .ok()?;
        if !title.is_empty() {
            c.execute(
                "UPDATE zalo_groups SET title = ?2, updated_at = ?3 WHERE chat_id = ?1 AND title != ?2",
                params![chat_id, title, now],
            )
            .ok()?;
        }
        Some(n == 1)
    })
    .unwrap_or(false)
}

pub fn zalo_group_get(chat_id: &str) -> Option<ZaloGroupRow> {
    with_db(|c| {
        c.query_row(
            &format!("SELECT {ZALO_GROUP_COLUMNS} FROM zalo_groups WHERE chat_id = ?1"),
            params![chat_id],
            zalo_group_from_row,
        )
        .ok()
    })
}

pub fn zalo_groups_list() -> Vec<ZaloGroupRow> {
    with_db(|c| {
        let mut stmt = c
            .prepare(&format!(
                "SELECT {ZALO_GROUP_COLUMNS} FROM zalo_groups ORDER BY updated_at DESC"
            ))
            .ok()?;
        let rows = stmt
            .query_map([], zalo_group_from_row)
            .ok()?
            .filter_map(Result::ok)
            .collect();
        Some(rows)
    })
    .unwrap_or_default()
}

/// Gắn conversation với nhóm (sau lượt đầu tiên)
pub fn zalo_group_set_conversation(chat_id: &str, conversation_id: &str) -> bool {
    with_db(|c| {
        c.execute(
            "UPDATE zalo_groups SET conversation_id = ?2, updated_at = ?3 WHERE chat_id = ?1",
            params![chat_id, conversation_id, chrono::Utc::now().to_rfc3339()],
        )
        .ok()
    })
    .is_some_and(|n| n == 1)
}

/// Quyền tương tác của một người dùng Zalo với bot. Áp dụng cho mọi chat riêng của người đó.
pub fn zalo_user_is_allowed(user_id: &str) -> bool {
    with_db(|c| {
        c.query_row(
            "SELECT allowed FROM zalo_user_permissions WHERE user_id = ?1",
            params![user_id],
            |r| r.get::<_, i64>(0),
        )
        .ok()
    })
    .is_some_and(|v| v != 0)
}

/// Bật hoặc tắt quyền tương tác của một người dùng Zalo
pub fn zalo_user_set_allowed(user_id: &str, allowed: bool) -> bool {
    with_db(|c| {
        c.execute(
            "INSERT INTO zalo_user_permissions (user_id, allowed, updated_at) VALUES (?1, ?2, ?3)
             ON CONFLICT(user_id) DO UPDATE SET allowed = excluded.allowed, updated_at = excluded.updated_at",
            params![user_id, allowed as i64, chrono::Utc::now().to_rfc3339()],
        )
        .ok()
    })
    .is_some()
}

/// Người dùng đã từng gửi tin trong một nhóm/chat riêng (để chỉ cho phép người đã nhắn tin)
pub fn zalo_user_known(user_id: &str) -> bool {
    with_db(|c| {
        c.query_row(
            "SELECT 1 FROM zalo_group_users WHERE user_id = ?1 LIMIT 1",
            params![user_id],
            |_| Ok(()),
        )
        .ok()
    })
    .is_some()
}

/// Một người dùng Zalo gộp qua mọi chat (chat riêng có cùng id người dùng với tin nhắn của họ)
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ZaloUserSummary {
    pub user_id: String,
    pub display_name: String,
    pub message_count: i64,
    pub last_seen: String,
}

/// Mọi người dùng Zalo đã nhắn tin, khử trùng theo id, gần nhất trước
pub fn zalo_users_all() -> Vec<ZaloUserSummary> {
    with_db(|c| {
        let mut stmt = c
            .prepare(
                "SELECT user_id,
                        (SELECT g2.display_name FROM zalo_group_users g2
                          WHERE g2.user_id = g.user_id ORDER BY g2.last_seen DESC LIMIT 1),
                        SUM(message_count), MAX(last_seen)
                 FROM zalo_group_users g GROUP BY user_id ORDER BY MAX(last_seen) DESC",
            )
            .ok()?;
        let rows = stmt
            .query_map([], |r| {
                Ok(ZaloUserSummary {
                    user_id: r.get(0)?,
                    display_name: r.get::<_, Option<String>>(1)?.unwrap_or_default(),
                    message_count: r.get(2)?,
                    last_seen: r.get(3)?,
                })
            })
            .ok()?
            .filter_map(Result::ok)
            .collect();
        Some(rows)
    })
    .unwrap_or_default()
}

/// Ghi nhận một user đã gửi tin trong nhóm (tăng số tin, cập nhật tên hiển thị)
pub fn zalo_group_user_seen(chat_id: &str, user_id: &str, display_name: &str) -> bool {
    let now = chrono::Utc::now().to_rfc3339();
    with_db(|c| {
        c.execute(
            "INSERT INTO zalo_group_users (chat_id, user_id, display_name, message_count, last_seen)
             VALUES (?1, ?2, ?3, 1, ?4)
             ON CONFLICT (chat_id, user_id) DO UPDATE SET
                 display_name = CASE WHEN excluded.display_name != '' THEN excluded.display_name ELSE display_name END,
                 message_count = message_count + 1,
                 last_seen = excluded.last_seen",
            params![chat_id, user_id, display_name, now],
        )
        .ok()
    })
    .is_some()
}

/// Liên kết chuyển provider trong cùng máy: conversation nguồn + provider đích → conversation đích.
/// `src_synced_step` là bước cuối của conversation nguồn đã gửi sang đích (lượt sau chỉ gửi phần mới).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LocalHandoffRow {
    pub src_conversation_id: String,
    pub target_provider: String,
    pub target_conversation_id: String,
    pub src_synced_step: i64,
    pub created_at: String,
    pub updated_at: String,
}

/// Thành viên của một chuỗi conversation (`conversation_threads`). Chuỗi gồm một conversation hiển thị
/// (root, `conversation_id == thread_id`) và các conversation tiếp diễn trên provider khác. Mỗi chuỗi có
/// đúng một thành viên `is_active`: conversation nhận lượt gửi tiếp theo.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ThreadMemberRow {
    pub conversation_id: String,
    pub thread_id: String,
    /// `claude-cli` hoặc `agy`
    pub provider: String,
    pub is_active: bool,
    pub created_at: String,
}

const THREAD_COLUMNS: &str = "conversation_id, thread_id, provider, is_active, created_at";

fn thread_from_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<ThreadMemberRow> {
    Ok(ThreadMemberRow {
        conversation_id: r.get(0)?,
        thread_id: r.get(1)?,
        provider: r.get(2)?,
        is_active: r.get::<_, i64>(3)? != 0,
        created_at: r.get(4)?,
    })
}

/// Dòng thành viên của `conversation_id` (kể cả khi nó là root). `None` nếu không thuộc chuỗi nào.
pub fn thread_member(conversation_id: &str) -> Option<ThreadMemberRow> {
    with_db(|c| {
        c.query_row(
            &format!(
                "SELECT {THREAD_COLUMNS} FROM conversation_threads WHERE conversation_id = ?1"
            ),
            params![conversation_id],
            thread_from_row,
        )
        .ok()
    })
}

/// Mọi thành viên của chuỗi có root `thread_id` (gồm root), cũ trước
pub fn thread_members(thread_id: &str) -> Vec<ThreadMemberRow> {
    with_db(|c| {
        let mut stmt = c
            .prepare(&format!(
                "SELECT {THREAD_COLUMNS} FROM conversation_threads WHERE thread_id = ?1 ORDER BY created_at"
            ))
            .ok()?;
        let rows = stmt.query_map(params![thread_id], thread_from_row).ok()?;
        Some(rows.filter_map(|r| r.ok()).collect())
    })
    .unwrap_or_default()
}

/// Bản đồ thành viên không phải root → root của chuỗi (dùng để ẩn thành viên khỏi danh sách)
pub fn thread_member_roots() -> HashMap<String, String> {
    with_db(|c| {
        let mut stmt = c
            .prepare("SELECT conversation_id, thread_id FROM conversation_threads WHERE conversation_id != thread_id")
            .ok()?;
        let rows = stmt
            .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
            .ok()?;
        Some(rows.filter_map(|r| r.ok()).collect())
    })
    .unwrap_or_default()
}

/// Thêm hoặc cập nhật thành viên chuỗi (không đổi trạng thái đang hoạt động)
pub fn thread_upsert_member(row: &ThreadMemberRow) -> bool {
    with_db(|c| {
        c.execute(
            "INSERT INTO conversation_threads (conversation_id, thread_id, provider, is_active, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT (conversation_id) DO UPDATE SET
                 thread_id = excluded.thread_id,
                 provider = excluded.provider",
            params![
                row.conversation_id,
                row.thread_id,
                row.provider,
                row.is_active as i64,
                row.created_at,
            ],
        )
        .ok()
    })
    .is_some()
}

/// Đặt `conversation_id` là thành viên đang hoạt động của chuỗi; các thành viên khác về không hoạt động
pub fn thread_set_active(thread_id: &str, conversation_id: &str) -> bool {
    with_db(|c| {
        c.execute(
            "UPDATE conversation_threads SET is_active = (conversation_id = ?2) WHERE thread_id = ?1",
            params![thread_id, conversation_id],
        )
        .ok()
    })
    .is_some()
}

/// Xóa mọi thành viên của chuỗi có root `thread_id` (khi cả chuỗi bị xóa vĩnh viễn)
pub fn thread_delete(thread_id: &str) -> bool {
    with_db(|c| {
        c.execute(
            "DELETE FROM conversation_threads WHERE thread_id = ?1",
            params![thread_id],
        )
        .ok()
    })
    .is_some()
}

/// Số thành viên chuỗi đã ghi (0 khi chưa có chuỗi nào, để biết cần backfill)
pub fn thread_count() -> i64 {
    with_db(|c| {
        c.query_row("SELECT COUNT(*) FROM conversation_threads", [], |r| {
            r.get(0)
        })
        .ok()
    })
    .unwrap_or(0)
}

/// Mọi liên kết bàn giao (để backfill chuỗi khi khởi động)
pub fn all_local_handoffs() -> Vec<LocalHandoffRow> {
    with_db(|c| {
        let mut stmt = c
            .prepare(
                "SELECT src_conversation_id, target_provider, target_conversation_id, src_synced_step,
                        created_at, updated_at FROM local_handoffs",
            )
            .ok()?;
        let rows = stmt
            .query_map([], |r| {
                Ok(LocalHandoffRow {
                    src_conversation_id: r.get(0)?,
                    target_provider: r.get(1)?,
                    target_conversation_id: r.get(2)?,
                    src_synced_step: r.get(3)?,
                    created_at: r.get(4)?,
                    updated_at: r.get(5)?,
                })
            })
            .ok()?;
        Some(rows.filter_map(|r| r.ok()).collect())
    })
    .unwrap_or_default()
}

/// Lượt Zalo đang chờ trả lời: lưu trong DB để lượt được nhận lại sau khi server khởi động lại vẫn gửi
/// được câu trả lời vào đúng nhóm (`zalobot::reply::on_recovered_turn_finished`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ZaloPendingReply {
    pub client_id: String,
    pub chat_id: String,
    pub project: String,
    pub footer: String,
    pub conversation_id: String,
    /// Model của lượt (để tính quota dưới tin trả lời)
    pub model: String,
}

/// Ghi lượt Zalo đang chờ (khi lượt bắt đầu, trước khi biết conversation)
pub fn zalo_pending_upsert(
    client_id: &str,
    chat_id: &str,
    project: &str,
    footer: &str,
    model: &str,
) -> bool {
    with_db(|c| {
        c.execute(
            "INSERT OR REPLACE INTO zalo_pending_replies
                (client_id, chat_id, project, footer, conversation_id, created_at, model)
             VALUES (?1, ?2, ?3, ?4, '', ?5, ?6)",
            params![
                client_id,
                chat_id,
                project,
                footer,
                chrono::Utc::now().to_rfc3339(),
                model
            ],
        )
        .ok()
    })
    .is_some()
}

/// Gắn conversation cho lượt Zalo đang chờ khi lượt đã biết conversation của nó
pub fn zalo_pending_set_conversation(client_id: &str, conversation_id: &str) -> bool {
    with_db(|c| {
        c.execute(
            "UPDATE zalo_pending_replies SET conversation_id = ?2 WHERE client_id = ?1",
            params![client_id, conversation_id],
        )
        .ok()
    })
    .is_some()
}

/// Lấy và xóa lượt Zalo đang chờ của một conversation (`None` nếu conversation không phải lượt Zalo)
pub fn zalo_pending_take_by_conversation(conversation_id: &str) -> Option<ZaloPendingReply> {
    with_db(|c| {
        let row = c
            .query_row(
                "SELECT client_id, chat_id, project, footer, conversation_id, model
                 FROM zalo_pending_replies WHERE conversation_id = ?1 LIMIT 1",
                params![conversation_id],
                |r| {
                    Ok(ZaloPendingReply {
                        client_id: r.get(0)?,
                        chat_id: r.get(1)?,
                        project: r.get(2)?,
                        footer: r.get(3)?,
                        conversation_id: r.get(4)?,
                        model: r.get(5)?,
                    })
                },
            )
            .ok()?;
        c.execute(
            "DELETE FROM zalo_pending_replies WHERE client_id = ?1",
            params![row.client_id],
        )
        .ok()?;
        Some(row)
    })
}

/// Xóa lượt Zalo đang chờ theo mã tin nhắn (khi lượt đã được trả lời hoặc lỗi)
pub fn zalo_pending_delete(client_id: &str) -> bool {
    with_db(|c| {
        c.execute(
            "DELETE FROM zalo_pending_replies WHERE client_id = ?1",
            params![client_id],
        )
        .ok()
    })
    .is_some()
}

/// Một người dùng đã nhắn tin riêng với bot Telegram. Chat riêng có `chat_id` trùng `user_id`, nên trạng thái
/// project/conversation/danh sách được lưu theo người dùng.
#[derive(Debug, Clone)]
pub struct TelegramUserRow {
    pub user_id: String,
    pub username: String,
    pub display_name: String,
    pub allowed: bool,
    pub message_count: i64,
    pub last_seen: String,
    pub conversation_id: String,
    pub project_dir: String,
    pub project_list: String,
    pub conversation_list: String,
    pub model_list: String,
    pub last_list_kind: String,
    pub list_page: i64,
    /// Id tin cuối cùng bot gửi tới chat này (0 nếu chưa có). Nút menu chỉ sửa tại chỗ khi bấm đúng tin này.
    pub last_bot_message_id: i64,
}

fn telegram_user_from_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<TelegramUserRow> {
    Ok(TelegramUserRow {
        user_id: r.get(0)?,
        username: r.get(1)?,
        display_name: r.get(2)?,
        allowed: r.get::<_, i64>(3)? != 0,
        message_count: r.get(4)?,
        last_seen: r.get(5)?,
        conversation_id: r.get(6)?,
        project_dir: r.get(7)?,
        project_list: r.get(8)?,
        conversation_list: r.get(9)?,
        model_list: r.get(10)?,
        last_list_kind: r.get(11)?,
        list_page: r.get(12)?,
        last_bot_message_id: r.get(13)?,
    })
}

const TELEGRAM_USER_COLUMNS: &str = "user_id, username, display_name, allowed, message_count, last_seen, conversation_id, project_dir, project_list, conversation_list, model_list, last_list_kind, list_page, last_bot_message_id";

/// Ghi id tin cuối cùng bot gửi tới chat (chat riêng: chat_id = user_id)
pub fn telegram_user_set_latest_bot_message(user_id: &str, message_id: i64) -> bool {
    with_db(|c| {
        c.execute(
            "UPDATE telegram_users SET last_bot_message_id = ?2 WHERE user_id = ?1",
            params![user_id, message_id],
        )
        .ok()
    })
    .is_some_and(|n| n == 1)
}

pub fn telegram_user_get(user_id: &str) -> Option<TelegramUserRow> {
    with_db(|c| {
        c.query_row(
            &format!("SELECT {TELEGRAM_USER_COLUMNS} FROM telegram_users WHERE user_id = ?1"),
            params![user_id],
            telegram_user_from_row,
        )
        .ok()
    })
}

/// Mọi người dùng đã nhắn tin, gần nhất trước
pub fn telegram_users_list() -> Vec<TelegramUserRow> {
    with_db(|c| {
        let mut stmt = c
            .prepare(&format!(
                "SELECT {TELEGRAM_USER_COLUMNS} FROM telegram_users ORDER BY last_seen DESC"
            ))
            .ok()?;
        let rows = stmt
            .query_map([], telegram_user_from_row)
            .ok()?
            .filter_map(Result::ok)
            .collect();
        Some(rows)
    })
    .unwrap_or_default()
}

/// Ghi nhận một tin nhắn riêng từ người dùng: tạo dòng nếu chưa có (chưa được cho phép), tăng số tin,
/// cập nhật tên. Quyền `allowed` không đổi ở đây.
pub fn telegram_user_seen(user_id: &str, username: &str, display_name: &str) -> bool {
    let now = chrono::Utc::now().to_rfc3339();
    with_db(|c| {
        c.execute(
            "INSERT OR IGNORE INTO telegram_users (user_id, updated_at) VALUES (?1, ?2)",
            params![user_id, now],
        )
        .ok()?;
        c.execute(
            "UPDATE telegram_users
             SET message_count = message_count + 1, last_seen = ?2, updated_at = ?2,
                 username = CASE WHEN ?3 != '' THEN ?3 ELSE username END,
                 display_name = CASE WHEN ?4 != '' THEN ?4 ELSE display_name END
             WHERE user_id = ?1",
            params![user_id, now, username, display_name],
        )
        .ok()
    })
    .is_some()
}

/// Cho phép hoặc tắt quyền tương tác của một người dùng với bot
pub fn telegram_user_set_allowed(user_id: &str, allowed: bool) -> bool {
    with_db(|c| {
        c.execute(
            "UPDATE telegram_users SET allowed = ?2, updated_at = ?3 WHERE user_id = ?1",
            params![user_id, allowed as i64, chrono::Utc::now().to_rfc3339()],
        )
        .ok()
    })
    .is_some_and(|n| n == 1)
}

pub fn telegram_user_set_conversation(user_id: &str, conversation_id: &str) -> bool {
    telegram_user_update(user_id, "conversation_id", conversation_id)
}

pub fn telegram_user_set_project_dir(user_id: &str, project_dir: &str) -> bool {
    telegram_user_update(user_id, "project_dir", project_dir)
}

/// Danh sách project của `/dir` (JSON mảng tên); đặt lại trang về 1 và loại danh sách là project
pub fn telegram_user_set_project_list(user_id: &str, json: &str) -> bool {
    telegram_user_set_list(user_id, "project_list", json, "project")
}

/// Danh sách conversation của `/l` (JSON mảng `{id,title}`)
pub fn telegram_user_set_conversation_list(user_id: &str, json: &str) -> bool {
    telegram_user_set_list(user_id, "conversation_list", json, "conversation")
}

/// Danh sách nhóm model (`/m`) hoặc mức suy nghĩ (`kind` = `model` | `model_effort`)
pub fn telegram_user_set_model_list(user_id: &str, json: &str, kind: &str) -> bool {
    telegram_user_set_list(user_id, "model_list", json, kind)
}

fn telegram_user_set_list(user_id: &str, column: &str, json: &str, kind: &str) -> bool {
    with_db(|c| {
        c.execute(
            &format!(
                "UPDATE telegram_users SET {column} = ?2, last_list_kind = ?3, list_page = 1, updated_at = ?4
                 WHERE user_id = ?1"
            ),
            params![user_id, json, kind, chrono::Utc::now().to_rfc3339()],
        )
        .ok()
    })
    .is_some_and(|n| n == 1)
}

pub fn telegram_user_set_list_page(user_id: &str, page: i64) -> bool {
    with_db(|c| {
        c.execute(
            "UPDATE telegram_users SET list_page = ?2 WHERE user_id = ?1",
            params![user_id, page],
        )
        .ok()
    })
    .is_some_and(|n| n == 1)
}

/// Sau `/s` chọn project, số trong `/s` hiểu theo danh sách project
pub fn telegram_user_set_list_kind_project(user_id: &str) -> bool {
    with_db(|c| {
        c.execute(
            "UPDATE telegram_users SET last_list_kind = 'project' WHERE user_id = ?1",
            params![user_id],
        )
        .ok()
    })
    .is_some_and(|n| n == 1)
}

fn telegram_user_update(user_id: &str, column: &str, value: &str) -> bool {
    with_db(|c| {
        c.execute(
            &format!("UPDATE telegram_users SET {column} = ?2, updated_at = ?3 WHERE user_id = ?1"),
            params![user_id, value, chrono::Utc::now().to_rfc3339()],
        )
        .ok()
    })
    .is_some_and(|n| n == 1)
}

/// Lượt Telegram đang chờ (ghi lúc lượt bắt đầu, trước khi biết conversation)
#[derive(Debug, Clone)]
pub struct TelegramPendingReply {
    pub client_id: String,
    pub chat_id: String,
    pub project: String,
    pub footer: String,
    /// Conversation của lượt (rỗng tới khi lượt được tạo)
    pub conversation_id: String,
    /// Tin "Đang xử lý…" đã gửi trong chat (0 = chưa có)
    pub placeholder_message_id: i64,
    /// Model và thư mục làm việc của lượt (để lượt trả lời câu hỏi chạy đúng như lượt gốc)
    pub model: String,
    pub project_path: String,
}

const TELEGRAM_PENDING_COLUMNS: &str =
    "client_id, chat_id, project, footer, conversation_id, placeholder_message_id, model, project_path";

fn telegram_pending_row(r: &rusqlite::Row) -> rusqlite::Result<TelegramPendingReply> {
    Ok(TelegramPendingReply {
        client_id: r.get(0)?,
        chat_id: r.get(1)?,
        project: r.get(2)?,
        footer: r.get(3)?,
        conversation_id: r.get(4)?,
        placeholder_message_id: r.get(5)?,
        model: r.get(6)?,
        project_path: r.get(7)?,
    })
}

/// Bản chờ của lượt theo conversation, KHÔNG xóa (`None` nếu không phải lượt Telegram)
pub fn telegram_pending_by_conversation(conversation_id: &str) -> Option<TelegramPendingReply> {
    with_db(|c| {
        c.query_row(
            &format!(
                "SELECT {TELEGRAM_PENDING_COLUMNS} FROM telegram_pending_replies
                 WHERE conversation_id = ?1 LIMIT 1"
            ),
            params![conversation_id],
            telegram_pending_row,
        )
        .ok()
    })
}

/// Câu hỏi của AI gửi qua Telegram, chờ người dùng trả lời (hoặc đã trả lời/đóng)
#[derive(Debug, Clone)]
pub struct TelegramQuestion {
    pub id: i64,
    pub chat_id: String,
    pub client_id: String,
    pub conversation_id: String,
    /// `claude` (lượt còn chạy, đáp án vào tiến trình) hoặc `agy` (lượt đã kết thúc, đáp án là lượt mới)
    pub source: String,
    pub specs_json: String,
    pub answers_json: String,
    pub message_id: i64,
    pub status: String,
    pub model: String,
    pub project_path: String,
}

const TELEGRAM_QUESTION_COLUMNS: &str =
    "id, chat_id, client_id, conversation_id, source, specs_json, answers_json, message_id, status, model, project_path";

fn telegram_question_row(r: &rusqlite::Row) -> rusqlite::Result<TelegramQuestion> {
    Ok(TelegramQuestion {
        id: r.get(0)?,
        chat_id: r.get(1)?,
        client_id: r.get(2)?,
        conversation_id: r.get(3)?,
        source: r.get(4)?,
        specs_json: r.get(5)?,
        answers_json: r.get(6)?,
        message_id: r.get(7)?,
        status: r.get(8)?,
        model: r.get(9)?,
        project_path: r.get(10)?,
    })
}

/// Thêm câu hỏi mới của chat; câu hỏi đang mở của chat đó được đóng (chỉ một câu hỏi mở mỗi chat)
pub fn telegram_question_insert(
    chat_id: &str,
    client_id: &str,
    conversation_id: &str,
    source: &str,
    specs_json: &str,
    model: &str,
    project_path: &str,
) -> Option<i64> {
    with_db(|c| {
        c.execute(
            "UPDATE telegram_questions SET status = 'closed' WHERE chat_id = ?1 AND status = 'open'",
            params![chat_id],
        )
        .ok()?;
        c.execute(
            "INSERT INTO telegram_questions
                (chat_id, client_id, conversation_id, source, specs_json, answers_json, status, created_at, model, project_path)
             VALUES (?1, ?2, ?3, ?4, ?5, '[]', 'open', ?6, ?7, ?8)",
            params![
                chat_id,
                client_id,
                conversation_id,
                source,
                specs_json,
                chrono::Utc::now().to_rfc3339(),
                model,
                project_path
            ],
        )
        .ok()?;
        Some(c.last_insert_rowid())
    })
}

/// Câu hỏi đang mở của chat (nếu có)
pub fn telegram_question_open_for_chat(chat_id: &str) -> Option<TelegramQuestion> {
    with_db(|c| {
        c.query_row(
            &format!(
                "SELECT {TELEGRAM_QUESTION_COLUMNS} FROM telegram_questions
                 WHERE chat_id = ?1 AND status = 'open' ORDER BY id DESC LIMIT 1"
            ),
            params![chat_id],
            telegram_question_row,
        )
        .ok()
    })
}

pub fn telegram_question_by_id(id: i64) -> Option<TelegramQuestion> {
    with_db(|c| {
        c.query_row(
            &format!("SELECT {TELEGRAM_QUESTION_COLUMNS} FROM telegram_questions WHERE id = ?1"),
            params![id],
            telegram_question_row,
        )
        .ok()
    })
}

/// Ghi đáp án hiện có (JSON mảng, phần tử `null` là câu chưa trả lời)
pub fn telegram_question_set_answers(id: i64, answers_json: &str) -> bool {
    with_db(|c| {
        c.execute(
            "UPDATE telegram_questions SET answers_json = ?2 WHERE id = ?1",
            params![id, answers_json],
        )
        .ok()
    })
    .is_some()
}

pub fn telegram_question_set_message(id: i64, message_id: i64) -> bool {
    with_db(|c| {
        c.execute(
            "UPDATE telegram_questions SET message_id = ?2 WHERE id = ?1",
            params![id, message_id],
        )
        .ok()
    })
    .is_some()
}

pub fn telegram_question_set_status(id: i64, status: &str) -> bool {
    with_db(|c| {
        c.execute(
            "UPDATE telegram_questions SET status = ?2 WHERE id = ?1",
            params![id, status],
        )
        .ok()
    })
    .is_some()
}

/// Lượt Telegram đang chờ theo mã tin nhắn (`None` nếu không có)
pub fn telegram_pending_get(client_id: &str) -> Option<TelegramPendingReply> {
    with_db(|c| {
        c.query_row(
            &format!(
                "SELECT {TELEGRAM_PENDING_COLUMNS} FROM telegram_pending_replies WHERE client_id = ?1"
            ),
            params![client_id],
            telegram_pending_row,
        )
        .ok()
    })
}

/// Ghi id của tin "Đang xử lý…" đã gửi cho lượt
pub fn telegram_pending_set_placeholder(client_id: &str, message_id: i64) -> bool {
    with_db(|c| {
        c.execute(
            "UPDATE telegram_pending_replies SET placeholder_message_id = ?2 WHERE client_id = ?1",
            params![client_id, message_id],
        )
        .ok()
    })
    .is_some()
}

pub fn telegram_pending_upsert(
    client_id: &str,
    chat_id: &str,
    project: &str,
    footer: &str,
    model: &str,
    project_path: &str,
) -> bool {
    with_db(|c| {
        c.execute(
            "INSERT OR REPLACE INTO telegram_pending_replies
                (client_id, chat_id, project, footer, conversation_id, created_at, model, project_path)
             VALUES (?1, ?2, ?3, ?4, '', ?5, ?6, ?7)",
            params![
                client_id,
                chat_id,
                project,
                footer,
                chrono::Utc::now().to_rfc3339(),
                model,
                project_path
            ],
        )
        .ok()
    })
    .is_some()
}

pub fn telegram_pending_set_conversation(client_id: &str, conversation_id: &str) -> bool {
    with_db(|c| {
        c.execute(
            "UPDATE telegram_pending_replies SET conversation_id = ?2 WHERE client_id = ?1",
            params![client_id, conversation_id],
        )
        .ok()
    })
    .is_some()
}

/// Lấy và xóa lượt Telegram đang chờ của một conversation (`None` nếu không phải lượt Telegram)
pub fn telegram_pending_take_by_conversation(
    conversation_id: &str,
) -> Option<TelegramPendingReply> {
    with_db(|c| {
        let row = c
            .query_row(
                &format!(
                    "SELECT {TELEGRAM_PENDING_COLUMNS} FROM telegram_pending_replies
                     WHERE conversation_id = ?1 LIMIT 1"
                ),
                params![conversation_id],
                telegram_pending_row,
            )
            .ok()?;
        c.execute(
            "DELETE FROM telegram_pending_replies WHERE client_id = ?1",
            params![row.client_id],
        )
        .ok()?;
        Some(row)
    })
}

pub fn telegram_pending_delete(client_id: &str) -> bool {
    with_db(|c| {
        c.execute(
            "DELETE FROM telegram_pending_replies WHERE client_id = ?1",
            params![client_id],
        )
        .ok()
    })
    .is_some()
}

/// Sự kiện webhook Telegram đã lưu (để xem trên màn Cài đặt khi gỡ lỗi)
#[derive(Debug, Clone)]
pub struct TelegramEventRow {
    pub id: i64,
    pub received_at: String,
    pub authorized: bool,
    pub event_name: String,
    pub chat_id: String,
    pub from_id: String,
    pub outcome: String,
    pub payload_json: String,
}

const TELEGRAM_EVENT_KEEP: i64 = 5000;
const TELEGRAM_EVENT_PAYLOAD_MAX: usize = 64 * 1024;

/// Lưu một sự kiện webhook Telegram trước khi xử lý; trả về id để cập nhật kết quả sau này.
/// Thời điểm (unix giây) của lần webhook Telegram gần nhất đã qua xác thực secret; `None` nếu chưa có
pub fn telegram_last_accepted_at() -> Option<i64> {
    let raw = with_db(|c| {
        c.query_row(
            "SELECT received_at FROM telegram_webhook_events WHERE authorized = 1
             ORDER BY id DESC LIMIT 1",
            [],
            |r| r.get::<_, String>(0),
        )
        .ok()
    })?;
    chrono::DateTime::parse_from_rfc3339(&raw)
        .ok()
        .map(|t| t.timestamp())
}

pub fn insert_telegram_event(
    authorized: bool,
    event_name: &str,
    chat_id: &str,
    from_id: &str,
    outcome: &str,
    payload_json: &str,
) -> Option<i64> {
    let payload = if payload_json.len() > TELEGRAM_EVENT_PAYLOAD_MAX {
        let mut cut = TELEGRAM_EVENT_PAYLOAD_MAX;
        while !payload_json.is_char_boundary(cut) {
            cut -= 1;
        }
        format!(
            "{}…[đã cắt, gốc {} byte]",
            &payload_json[..cut],
            payload_json.len()
        )
    } else {
        payload_json.to_string()
    };
    with_db(|c| {
        c.execute(
            "INSERT INTO telegram_webhook_events
                 (received_at, authorized, event_name, chat_id, from_id, outcome, payload_json)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                chrono::Utc::now().to_rfc3339(),
                authorized as i64,
                event_name,
                chat_id,
                from_id,
                outcome,
                payload
            ],
        )
        .ok()?;
        let id = c.last_insert_rowid();
        c.execute(
            "DELETE FROM telegram_webhook_events WHERE id <= ?1",
            params![id - TELEGRAM_EVENT_KEEP],
        )
        .ok()?;
        Some(id)
    })
}

pub fn set_telegram_event_outcome(id: i64, outcome: &str) {
    with_db(|c| {
        c.execute(
            "UPDATE telegram_webhook_events SET outcome = ?2 WHERE id = ?1",
            params![id, outcome],
        )
        .ok()
    });
}

/// Sự kiện mới nhất trước, tối đa `limit`
pub fn list_telegram_events(limit: i64) -> Vec<TelegramEventRow> {
    with_db(|c| {
        let mut stmt = c
            .prepare(
                "SELECT id, received_at, authorized, event_name, chat_id, from_id, outcome, payload_json
                 FROM telegram_webhook_events ORDER BY id DESC LIMIT ?1",
            )
            .ok()?;
        let rows = stmt
            .query_map(params![limit], |r| {
                Ok(TelegramEventRow {
                    id: r.get(0)?,
                    received_at: r.get(1)?,
                    authorized: r.get::<_, i64>(2)? != 0,
                    event_name: r.get(3)?,
                    chat_id: r.get(4)?,
                    from_id: r.get(5)?,
                    outcome: r.get(6)?,
                    payload_json: r.get(7)?,
                })
            })
            .ok()?
            .filter_map(Result::ok)
            .collect();
        Some(rows)
    })
    .unwrap_or_default()
}

pub fn get_local_handoff(
    src_conversation_id: &str,
    target_provider: &str,
) -> Option<LocalHandoffRow> {
    with_db(|c| {
        c.query_row(
            "SELECT src_conversation_id, target_provider, target_conversation_id, src_synced_step,
                    created_at, updated_at
             FROM local_handoffs WHERE src_conversation_id = ?1 AND target_provider = ?2",
            params![src_conversation_id, target_provider],
            |r| {
                Ok(LocalHandoffRow {
                    src_conversation_id: r.get(0)?,
                    target_provider: r.get(1)?,
                    target_conversation_id: r.get(2)?,
                    src_synced_step: r.get(3)?,
                    created_at: r.get(4)?,
                    updated_at: r.get(5)?,
                })
            },
        )
        .ok()
    })
}

/// Ghi (hoặc cập nhật) một liên kết chuyển provider. Giữ nguyên `created_at` khi đã có.
pub fn upsert_local_handoff(row: &LocalHandoffRow) -> bool {
    with_db(|c| {
        c.execute(
            "INSERT INTO local_handoffs
                 (src_conversation_id, target_provider, target_conversation_id, src_synced_step, created_at, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT (src_conversation_id, target_provider) DO UPDATE SET
                 target_conversation_id = excluded.target_conversation_id,
                 src_synced_step = excluded.src_synced_step,
                 updated_at = excluded.updated_at",
            params![
                row.src_conversation_id,
                row.target_provider,
                row.target_conversation_id,
                row.src_synced_step,
                row.created_at,
                row.updated_at,
            ],
        )
        .ok()
    })
    .is_some()
}

/// Số sự kiện webhook Zalo giữ lại trong DB (cũ hơn bị xóa khi có sự kiện mới)
const ZALO_EVENT_KEEP: i64 = 5000;
/// Giới hạn kích thước payload lưu (byte); payload lớn hơn được cắt và ghi chú
const ZALO_EVENT_PAYLOAD_MAX: usize = 64 * 1024;

/// Một sự kiện webhook Zalo đã nhận (mọi request tới endpoint, kể cả bị từ chối)
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ZaloEventRow {
    pub id: i64,
    pub received_at: String,
    pub authorized: bool,
    pub event_name: String,
    pub chat_id: String,
    pub from_id: String,
    pub outcome: String,
    pub payload_json: String,
}

/// Lưu một sự kiện webhook trước khi xử lý; trả về id để cập nhật kết quả sau này.
pub fn insert_zalo_event(
    authorized: bool,
    event_name: &str,
    chat_id: &str,
    from_id: &str,
    outcome: &str,
    payload_json: &str,
) -> Option<i64> {
    let payload = if payload_json.len() > ZALO_EVENT_PAYLOAD_MAX {
        let mut cut = ZALO_EVENT_PAYLOAD_MAX;
        while !payload_json.is_char_boundary(cut) {
            cut -= 1;
        }
        format!(
            "{}…[đã cắt, gốc {} byte]",
            &payload_json[..cut],
            payload_json.len()
        )
    } else {
        payload_json.to_string()
    };
    with_db(|c| {
        c.execute(
            "INSERT INTO zalo_webhook_events
                 (received_at, authorized, event_name, chat_id, from_id, outcome, payload_json)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
            params![
                chrono::Utc::now().to_rfc3339(),
                authorized as i64,
                event_name,
                chat_id,
                from_id,
                outcome,
                payload
            ],
        )
        .ok()?;
        let id = c.last_insert_rowid();
        c.execute(
            "DELETE FROM zalo_webhook_events WHERE id <= ?1",
            params![id - ZALO_EVENT_KEEP],
        )
        .ok()?;
        Some(id)
    })
}

/// Cập nhật kết quả xử lý của một sự kiện (ví dụ `started`, `busy`, `error:...`)
pub fn set_zalo_event_outcome(id: i64, outcome: &str) {
    with_db(|c| {
        c.execute(
            "UPDATE zalo_webhook_events SET outcome = ?2 WHERE id = ?1",
            params![id, outcome],
        )
        .ok()
    });
}

/// Sự kiện mới nhất trước, tối đa `limit`
pub fn list_zalo_events(limit: i64) -> Vec<ZaloEventRow> {
    with_db(|c| {
        let mut stmt = c
            .prepare(
                "SELECT id, received_at, authorized, event_name, chat_id, from_id, outcome, payload_json
                 FROM zalo_webhook_events ORDER BY id DESC LIMIT ?1",
            )
            .ok()?;
        let rows = stmt
            .query_map(params![limit], |r| {
                Ok(ZaloEventRow {
                    id: r.get(0)?,
                    received_at: r.get(1)?,
                    authorized: r.get::<_, i64>(2)? != 0,
                    event_name: r.get(3)?,
                    chat_id: r.get(4)?,
                    from_id: r.get(5)?,
                    outcome: r.get(6)?,
                    payload_json: r.get(7)?,
                })
            })
            .ok()?
            .filter_map(Result::ok)
            .collect();
        Some(rows)
    })
    .unwrap_or_default()
}

/// Chọn thư mục project cho chat riêng. Đổi sang thư mục khác thì cuộc trò chuyện hiện tại được reset
/// (conversation mới sẽ bắt đầu trong thư mục mới). Chọn lại đúng thư mục đó thì giữ nguyên conversation.
pub fn zalo_group_set_project_dir(chat_id: &str, project_dir: &str) -> bool {
    with_db(|c| {
        c.execute(
            "UPDATE zalo_groups
             SET conversation_id = CASE WHEN project_dir = ?2 THEN conversation_id ELSE '' END,
                 project_dir = ?2,
                 updated_at = ?3
             WHERE chat_id = ?1",
            params![chat_id, project_dir, chrono::Utc::now().to_rfc3339()],
        )
        .ok()
    })
    .is_some_and(|n| n == 1)
}

/// Lưu danh sách project (JSON mảng tên) của lần `/start` gần nhất; từ đó `/select <số>` chọn project
pub fn zalo_group_set_project_list(chat_id: &str, project_list_json: &str) -> bool {
    with_db(|c| {
        c.execute(
            "UPDATE zalo_groups SET project_list = ?2, last_list_kind = 'project', list_page = 1 WHERE chat_id = ?1",
            params![chat_id, project_list_json],
        )
        .ok()
    })
    .is_some_and(|n| n == 1)
}

/// Lưu danh sách conversation (JSON mảng `{id, title}`) của lần `/list` gần nhất;
/// từ đó `/select <số>` chọn conversation
pub fn zalo_group_set_conversation_list(chat_id: &str, conversation_list_json: &str) -> bool {
    with_db(|c| {
        c.execute(
            "UPDATE zalo_groups SET conversation_list = ?2, last_list_kind = 'conversation', list_page = 1 WHERE chat_id = ?1",
            params![chat_id, conversation_list_json],
        )
        .ok()
    })
    .is_some_and(|n| n == 1)
}

/// Lưu danh sách model (JSON mảng `{id, label}`) và loại của nó (`model` là nhóm model,
/// `model_effort` là mức suy nghĩ của một nhóm); từ đó `/s <số>` chọn theo loại đó
pub fn zalo_group_set_model_list(chat_id: &str, model_list_json: &str, kind: &str) -> bool {
    with_db(|c| {
        c.execute(
            "UPDATE zalo_groups SET model_list = ?2, last_list_kind = ?3, list_page = 1 WHERE chat_id = ?1",
            params![chat_id, model_list_json, kind],
        )
        .ok()
    })
    .is_some_and(|n| n == 1)
}

/// Đặt trang đang hiện của danh sách gần nhất (từ 1)
pub fn zalo_group_set_list_page(chat_id: &str, page: i64) -> bool {
    with_db(|c| {
        c.execute(
            "UPDATE zalo_groups SET list_page = ?2 WHERE chat_id = ?1",
            params![chat_id, page],
        )
        .ok()
    })
    .is_some_and(|n| n == 1)
}

/// Đánh dấu danh sách gần nhất là project (sau khi chọn project bằng tên, số sẽ hiểu theo `/start`)
pub fn zalo_group_set_list_kind_project(chat_id: &str) -> bool {
    with_db(|c| {
        c.execute(
            "UPDATE zalo_groups SET last_list_kind = 'project' WHERE chat_id = ?1",
            params![chat_id],
        )
        .ok()
    })
    .is_some_and(|n| n == 1)
}

// ---------------------------------------------------------------------------
// Delegation & PM Mode persistence
// ---------------------------------------------------------------------------

const DELEGATION_SETTINGS_KEY: &str = "delegation_config";

#[derive(Debug, Clone)]
pub struct PmStateRow {
    pub enabled: bool,
    pub last_context_hash: String,
    pub last_snapshot_json: String,
    pub last_provider: String,
}

#[derive(Debug, Clone)]
pub struct DelegatedTaskRow {
    pub task_id: String,
    pub root_conversation_id: String,
    pub parent_conversation_id: String,
    pub parent_member_source: String,
    pub parent_step_index: usize,
    pub depth: u8,
    pub child_conversation_id: String,
    pub child_provider: String,
    pub requested_model: String,
    pub assigned_model: String,
    pub title: String,
    pub role: String,
    pub prompt_brief: String,
    pub project_path: String,
    pub status: String,
    pub summary: String,
    pub error: String,
    pub fallback_attempts: u32,
    pub fallback_history_json: String,
    pub retries_used: u32,
    pub spawned_at: String,
    pub finished_at: Option<String>,
    pub updated_at: String,
}

fn map_delegated_task_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<DelegatedTaskRow> {
    Ok(DelegatedTaskRow {
        task_id: r.get(0)?,
        root_conversation_id: r.get(1)?,
        parent_conversation_id: r.get(2)?,
        parent_member_source: r.get(3)?,
        parent_step_index: r.get::<_, i64>(4)?.max(0) as usize,
        depth: r.get::<_, i64>(5)?.clamp(0, 255) as u8,
        child_conversation_id: r.get(6)?,
        child_provider: r.get(7)?,
        requested_model: r.get(8)?,
        assigned_model: r.get(9)?,
        title: r.get(10)?,
        role: r.get(11)?,
        prompt_brief: r.get(12)?,
        project_path: r.get(13)?,
        status: r.get(14)?,
        summary: r.get(15)?,
        error: r.get(16)?,
        fallback_attempts: r.get::<_, i64>(17)?.max(0) as u32,
        fallback_history_json: r.get(18)?,
        spawned_at: r.get(19)?,
        finished_at: r.get(20)?,
        updated_at: r.get(21)?,
        retries_used: r.get(22)?,
    })
}

const DELEGATED_TASK_SELECT: &str = "SELECT task_id, root_conversation_id, parent_conversation_id,
    parent_member_source, parent_step_index, depth, child_conversation_id, child_provider,
    requested_model, assigned_model, title, role, prompt_brief, project_path, status,
    summary, error, fallback_attempts, fallback_history_json, spawned_at, finished_at, updated_at, retries_used
    FROM delegated_tasks";

pub fn delegation_settings() -> crate::models::DelegationSettings {
    get_app_setting(DELEGATION_SETTINGS_KEY)
        .and_then(|raw| serde_json::from_str(&raw).ok())
        .unwrap_or_default()
}

pub fn set_delegation_settings(settings: &crate::models::DelegationSettings) -> bool {
    let Ok(raw) = serde_json::to_string(settings) else {
        return false;
    };
    set_app_setting(DELEGATION_SETTINGS_KEY, &raw)
}

pub fn pm_state(conversation_id: &str) -> Option<PmStateRow> {
    with_db(|c| {
        c.query_row(
            "SELECT enabled, last_context_hash, last_snapshot_json, last_provider
             FROM conversation_pm_state WHERE conversation_id = ?1",
            params![conversation_id],
            |r| {
                Ok(PmStateRow {
                    enabled: r.get::<_, i64>(0)? != 0,
                    last_context_hash: r.get(1)?,
                    last_snapshot_json: r.get(2)?,
                    last_provider: r.get(3)?,
                })
            },
        )
        .ok()
    })
}

pub fn set_pm_mode_enabled(conversation_id: &str, enabled: bool) -> bool {
    let now = chrono::Utc::now().to_rfc3339();
    let en = if enabled { 1_i64 } else { 0_i64 };
    with_db(|c| {
        c.execute(
            "INSERT INTO conversation_pm_state (conversation_id, enabled, last_context_hash, last_snapshot_json, last_provider, updated_at)
             VALUES (?1, ?2, '', '', '', ?3)
             ON CONFLICT(conversation_id) DO UPDATE SET
               enabled = excluded.enabled,
               last_context_hash = CASE WHEN excluded.enabled = 0 THEN '' ELSE conversation_pm_state.last_context_hash END,
               last_snapshot_json = CASE WHEN excluded.enabled = 0 THEN '' ELSE conversation_pm_state.last_snapshot_json END,
               updated_at = excluded.updated_at",
            params![conversation_id, en, now],
        )
        .ok()
    })
    .is_some()
}

pub fn save_pm_context_snapshot(
    conversation_id: &str,
    context_hash: &str,
    snapshot_json: &str,
    provider: &str,
) -> bool {
    let now = chrono::Utc::now().to_rfc3339();
    with_db(|c| {
        c.execute(
            "INSERT INTO conversation_pm_state (conversation_id, enabled, last_context_hash, last_snapshot_json, last_provider, updated_at)
             VALUES (?1, 1, ?2, ?3, ?4, ?5)
             ON CONFLICT(conversation_id) DO UPDATE SET
               enabled = 1,
               last_context_hash = excluded.last_context_hash,
               last_snapshot_json = excluded.last_snapshot_json,
               last_provider = excluded.last_provider,
               updated_at = excluded.updated_at",
            params![conversation_id, context_hash, snapshot_json, provider, now],
        )
        .ok()
    })
    .is_some()
}

pub fn insert_delegated_task(row: &DelegatedTaskRow) -> bool {
    with_db(|c| insert_delegated_task_on(c, row).ok()).is_some()
}

fn insert_delegated_task_on(c: &Connection, row: &DelegatedTaskRow) -> rusqlite::Result<()> {
    c.execute(
            "INSERT INTO delegated_tasks (
                task_id, root_conversation_id, parent_conversation_id,
                parent_member_source, parent_step_index, depth, child_conversation_id,
                child_provider, requested_model, assigned_model, title, role,
                prompt_brief, project_path, status, summary, error,
                fallback_attempts, fallback_history_json, spawned_at, finished_at, updated_at
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, ?20, ?21, ?22)",
            params![
                row.task_id,
                row.root_conversation_id,
                row.parent_conversation_id,
                row.parent_member_source,
                row.parent_step_index as i64,
                row.depth as i64,
                row.child_conversation_id,
                row.child_provider,
                row.requested_model,
                row.assigned_model,
                row.title,
                row.role,
                row.prompt_brief,
                row.project_path,
                row.status,
                row.summary,
                row.error,
                row.fallback_attempts as i64,
                row.fallback_history_json,
                row.spawned_at,
                row.finished_at,
                row.updated_at,
            ],
        )
        .map(|_| ())
}

pub fn delegated_task_by_id(task_id: &str) -> Option<DelegatedTaskRow> {
    with_db(|c| {
        c.query_row(
            &format!("{DELEGATED_TASK_SELECT} WHERE task_id = ?1"),
            params![task_id],
            map_delegated_task_row,
        )
        .ok()
    })
}

pub fn delegated_task_by_child(child_id: &str) -> Option<DelegatedTaskRow> {
    with_db(|c| {
        c.query_row(
            &format!("{DELEGATED_TASK_SELECT} WHERE child_conversation_id = ?1"),
            params![child_id],
            map_delegated_task_row,
        )
        .ok()
    })
}

pub fn delegated_tasks_by_root(root_id: &str) -> Vec<DelegatedTaskRow> {
    with_db(|c| {
        let mut stmt = c
            .prepare(&format!(
                "{DELEGATED_TASK_SELECT} WHERE root_conversation_id = ?1 ORDER BY spawned_at ASC"
            ))
            .ok()?;
        let rows = stmt
            .query_map(params![root_id], map_delegated_task_row)
            .ok()?;
        Some(rows.filter_map(Result::ok).collect())
    })
    .unwrap_or_default()
}

pub fn delegated_child_ids() -> std::collections::HashSet<String> {
    with_db(|c| {
        let mut stmt = c
            .prepare("SELECT child_conversation_id FROM delegated_tasks")
            .ok()?;
        let rows = stmt.query_map([], |r| r.get::<_, String>(0)).ok()?;
        Some(rows.filter_map(Result::ok).collect())
    })
    .unwrap_or_default()
}

/// Bản đồ `child_conversation_id -> root_conversation_id` để giữ trạng thái `running` của cha ở sidebar.
pub fn delegated_child_roots() -> HashMap<String, String> {
    with_db(|c| {
        let mut stmt = c
            .prepare("SELECT child_conversation_id, root_conversation_id FROM delegated_tasks")
            .ok()?;
        let rows = stmt
            .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
            .ok()?;
        Some(rows.filter_map(Result::ok).collect())
    })
    .unwrap_or_default()
}

pub fn count_delegated_running_by_model(model: &str) -> u32 {
    with_db(|c| {
        c.query_row(
            "SELECT COUNT(*) FROM delegated_tasks WHERE status IN ('queued', 'running') AND assigned_model = ?1",
            params![model],
            |r| r.get::<_, i64>(0),
        )
        .ok()
    })
    .unwrap_or(0)
    .max(0) as u32
}

pub fn count_delegated_running_by_root(root_id: &str) -> u32 {
    with_db(|c| {
        c.query_row(
            "SELECT COUNT(*) FROM delegated_tasks WHERE root_conversation_id = ?1 AND status IN ('queued', 'running')",
            params![root_id],
            |r| r.get::<_, i64>(0),
        )
        .ok()
    })
    .unwrap_or(0)
    .max(0) as u32
}

pub fn update_delegated_task_status(
    task_id: &str,
    status: &str,
    summary: &str,
    error: &str,
    finished_at: Option<&str>,
) -> bool {
    let now = chrono::Utc::now().to_rfc3339();
    with_db(|c| {
        c.execute(
            "UPDATE delegated_tasks
             SET status = ?2, summary = ?3, error = ?4, finished_at = ?5, updated_at = ?6
             WHERE task_id = ?1 AND (?2 <> 'cancelled' OR status NOT IN ('cancelled', 'skipped', 'superseded'))",
            params![task_id, status, summary, error, finished_at, now],
        )
        .ok()
    })
    .is_some_and(|n| n == 1)
}

pub fn resume_delegated_task(row: &DelegatedTaskRow, model: &str) -> bool {
    with_db(|c| {
        c.execute(
            "UPDATE delegated_tasks
             SET status = 'running', assigned_model = ?2, retries_used = retries_used + 1,
                 error = '', finished_at = NULL, updated_at = ?3
             WHERE task_id = ?1 AND status = ?4 AND retries_used = ?5",
            params![
                row.task_id,
                model,
                chrono::Utc::now().to_rfc3339(),
                row.status,
                row.retries_used
            ],
        )
        .ok()
    })
    .is_some_and(|n| n == 1)
}

pub fn rollback_delegated_reply(row: &DelegatedTaskRow) {
    let _ = with_db(|c| {
        c.execute(
            "UPDATE delegated_tasks
             SET status = ?2, assigned_model = ?3, retries_used = ?4, error = ?5,
                 finished_at = ?6, updated_at = ?7
             WHERE task_id = ?1 AND status = 'running' AND retries_used = ?4 + 1",
            params![
                row.task_id,
                row.status,
                row.assigned_model,
                row.retries_used,
                row.error,
                row.finished_at,
                chrono::Utc::now().to_rfc3339(),
            ],
        )
        .ok()
    });
}

pub fn finish_active_delegated_task(
    row: &DelegatedTaskRow,
    status: &str,
    summary: &str,
    error: &str,
    finished_at: &str,
) -> bool {
    with_db(|c| {
        c.execute(
            "UPDATE delegated_tasks
             SET status = ?3, summary = ?4, error = ?5, finished_at = ?6, updated_at = ?6
             WHERE task_id = ?1 AND child_conversation_id = ?2 AND status IN ('queued', 'running')
               AND retries_used = ?7 AND fallback_attempts = ?8",
            params![
                row.task_id,
                row.child_conversation_id,
                status,
                summary,
                error,
                finished_at,
                row.retries_used,
                row.fallback_attempts,
            ],
        )
        .ok()
    })
    .is_some_and(|n| n == 1)
}

pub fn update_delegated_task_fallback(
    row: &DelegatedTaskRow,
    new_child_id: &str,
    new_provider: &str,
    new_model: &str,
    fallback_attempts: u32,
    fallback_history_json: &str,
) -> bool {
    let now = chrono::Utc::now().to_rfc3339();
    with_db(|c| {
        c.execute(
            "UPDATE delegated_tasks
             SET child_conversation_id = ?2,
                 child_provider = ?3,
                 assigned_model = ?4,
                 fallback_attempts = ?5,
                 fallback_history_json = ?6,
                 status = 'running',
                 error = '',
                 finished_at = NULL,
                 updated_at = ?7
             WHERE task_id = ?1 AND status IN ('queued', 'running') AND fallback_attempts = ?8
               AND retries_used = ?9 AND child_conversation_id = ?10",
            params![
                row.task_id,
                new_child_id,
                new_provider,
                new_model,
                fallback_attempts as i64,
                fallback_history_json,
                now,
                row.fallback_attempts,
                row.retries_used,
                row.child_conversation_id,
            ],
        )
        .ok()
    })
    .is_some_and(|n| n == 1)
}

pub const DELEGATED_TASK_RESTART_ERROR: &str = "Máy chủ khởi động lại khi sub-agent đang chạy";

#[cfg(test)]
thread_local! {
    static PM_RECOVERY_ROOT: std::cell::RefCell<Option<String>> = const { std::cell::RefCell::new(None) };
}

#[cfg(test)]
pub(crate) fn with_pm_recovery_root(root: &str, reconcile: impl FnOnce()) {
    struct Reset;
    impl Drop for Reset {
        fn drop(&mut self) {
            PM_RECOVERY_ROOT.set(None);
        }
    }
    assert!(PM_RECOVERY_ROOT.replace(Some(root.to_owned())).is_none());
    let _reset = Reset;
    reconcile();
}

fn pm_recovery_root() -> Option<String> {
    #[cfg(test)]
    return PM_RECOVERY_ROOT.with(|root| root.borrow().clone());
    #[cfg(not(test))]
    None
}

pub fn mark_running_delegated_tasks_interrupted() -> Vec<DelegatedTaskRow> {
    let now = chrono::Utc::now().to_rfc3339();
    let root = pm_recovery_root();
    with_db(|c| {
        let tx = c.unchecked_transaction().ok()?;
        let rows = {
            let mut stmt = tx
                .prepare(&format!(
                    "{DELEGATED_TASK_SELECT} WHERE status IN ('queued', 'running')
                     AND (?1 IS NULL OR root_conversation_id = ?1)"
                ))
                .ok()?;
            let mapped = stmt.query_map([&root], map_delegated_task_row).ok()?;
            mapped.collect::<rusqlite::Result<Vec<_>>>().ok()?
        };
        tx.execute(
            "UPDATE delegated_tasks
             SET status = 'interrupted',
                 error = ?2,
                 finished_at = ?1,
                 updated_at = ?1
             WHERE status IN ('queued', 'running') AND (?3 IS NULL OR root_conversation_id = ?3)",
            params![now, DELEGATED_TASK_RESTART_ERROR, root],
        )
        .ok()?;
        tx.commit().ok()?;
        Some(rows)
    })
    .unwrap_or_default()
}

/// Xóa cùng lúc cả cây task và dữ liệu PM để không mất liên kết tới các parent
/// con nếu một thao tác trong giao dịch thất bại.
pub fn delete_pm_data_for_root(root_id: &str, parent_ids: &[String]) -> bool {
    with_db(|c| {
        let tx = c.unchecked_transaction().ok()?;
        for sql in [
            "DELETE FROM pm_events WHERE parent_conversation_id = ?1",
            "DELETE FROM pm_event_cursor WHERE parent_conversation_id = ?1",
            "DELETE FROM conversation_pm_state WHERE conversation_id = ?1",
        ] {
            let mut stmt = tx.prepare(sql).ok()?;
            stmt.execute([root_id]).ok()?;
            for parent in parent_ids {
                stmt.execute([parent]).ok()?;
            }
        }
        tx.execute(
            "DELETE FROM pm_plans WHERE root_conversation_id = ?1",
            [root_id],
        )
        .ok()?;
        tx.execute(
            "DELETE FROM delegated_tasks WHERE root_conversation_id = ?1",
            [root_id],
        )
        .ok()?;
        tx.commit().ok()
    })
    .is_some()
}

// ---------------------------------------------------------------------------
// PM Decomposition Plans persistence
// ---------------------------------------------------------------------------

pub fn upsert_pm_plan(
    plan: &crate::models::PmPlanDto,
    new_worker: Option<&DelegatedTaskRow>,
    resolved_workers: &[&str],
) -> bool {
    let Ok(raw) = serde_json::to_string(plan) else {
        return false;
    };
    with_db(|c| {
        let tx = c.unchecked_transaction().ok()?;
        if let Some(row) = new_worker {
            insert_delegated_task_on(&tx, row).ok()?;
        }
        tx.execute(
            "INSERT INTO pm_plans (plan_id, root_conversation_id, parent_conversation_id, status, plan_json, created_at, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
             ON CONFLICT(plan_id) DO UPDATE SET
               status = excluded.status,
               plan_json = excluded.plan_json,
               updated_at = excluded.updated_at",
            params![
                plan.plan_id,
                plan.root_conversation_id,
                plan.parent_conversation_id,
                plan.status,
                raw,
                plan.created_at,
                plan.updated_at
            ],
        )
        .ok()?;
        for task in plan.tasks.iter().filter(|task| resolved_workers.contains(&task.task_id.as_str())) {
            tx.execute(
                "UPDATE delegated_tasks SET status = ?2, error = ?3,
                     finished_at = ?4, updated_at = ?4 WHERE task_id = ?1",
                params![task.task_id, task.status, task.error, plan.updated_at],
            ).ok()?;
        }
        tx.commit().ok()
    })
    .is_some()
}

pub fn pm_plan_by_id(plan_id: &str) -> Option<crate::models::PmPlanDto> {
    with_db(|c| {
        c.query_row(
            "SELECT plan_json FROM pm_plans WHERE plan_id = ?1",
            params![plan_id],
            |r| r.get::<_, String>(0),
        )
        .ok()
    })
    .and_then(|raw| serde_json::from_str(&raw).ok())
}

pub fn latest_pm_plan_for_root(root_id: &str) -> Option<crate::models::PmPlanDto> {
    with_db(|c| {
        c.query_row(
            "SELECT plan_json FROM pm_plans WHERE root_conversation_id = ?1 ORDER BY updated_at DESC LIMIT 1",
            params![root_id],
            |r| r.get::<_, String>(0),
        )
        .ok()
    })
    .and_then(|raw| serde_json::from_str(&raw).ok())
}

pub fn list_pm_plans_for_root(root_id: &str) -> Vec<crate::models::PmPlanDto> {
    with_db(|c| {
        let mut stmt = c
            .prepare(
                "SELECT plan_json FROM pm_plans WHERE root_conversation_id = ?1 ORDER BY updated_at DESC",
            )
            .ok()?;
        let rows = stmt.query_map(params![root_id], |r| r.get::<_, String>(0)).ok()?;
        Some(
            rows.filter_map(Result::ok)
                .filter_map(|raw| serde_json::from_str(&raw).ok())
                .collect(),
        )
    })
    .unwrap_or_default()
}

pub fn active_pm_plans() -> Vec<crate::models::PmPlanDto> {
    with_db(|c| {
        let mut stmt = c
            .prepare(
                "SELECT plan_json FROM pm_plans WHERE status IN ('approved', 'executing', 'verifying', 'needs_fix')
                 AND (?1 IS NULL OR root_conversation_id = ?1) ORDER BY updated_at DESC",
            )
            .ok()?;
        let rows = stmt.query_map([pm_recovery_root()], |r| r.get::<_, String>(0)).ok()?;
        Some(
            rows.filter_map(Result::ok)
                .filter_map(|raw| serde_json::from_str(&raw).ok())
                .collect(),
        )
    })
    .unwrap_or_default()
}

pub fn pm_event_append(
    parent: &str,
    plan_id: &str,
    kind: &str,
    task_id: &str,
    payload: Value,
) -> Option<PmEventDto> {
    if !payload.is_object()
        || !matches!(
            kind,
            "plan_approved"
                | "plan_rejected"
                | "task_started"
                | "task_completed"
                | "task_failed"
                | "task_blocked"
                | "task_fallback"
                | "task_cancelled"
                | "task_superseded"
                | "task_skipped"
                | "decision_required"
                | "verify_requested"
                | "plan_closed"
                | "coordinator_changed"
                | "plan_revision_requested"
                | "plan_revised"
                | "health_check"
        )
    {
        return None;
    }
    let mut event = PmEventDto {
        seq: 0,
        parent_conversation_id: parent.to_string(),
        plan_id: plan_id.to_string(),
        kind: kind.to_string(),
        task_id: task_id.to_string(),
        created_at: chrono::Utc::now().to_rfc3339(),
        payload,
    };
    event.seq = with_db(|c| insert_pm_event(c, &event).ok())?;
    Some(event)
}

fn insert_pm_event(c: &Connection, event: &PmEventDto) -> rusqlite::Result<i64> {
    let tx = c.unchecked_transaction()?;
    tx.execute(
        "INSERT INTO pm_events (parent_conversation_id, plan_id, kind, task_id, payload_json, created_at)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        params![event.parent_conversation_id, event.plan_id, event.kind, event.task_id,
            event.payload.to_string(), event.created_at],
    )?;
    let seq = tx.last_insert_rowid();
    if seq <= read_pm_event_cursor(&tx, &event.parent_conversation_id)? {
        prune_pm_events(&tx, &event.parent_conversation_id)?;
    }
    tx.commit()?;
    Ok(seq)
}

pub fn pm_events_after(parent: &str, after_seq: i64, limit: usize) -> Vec<PmEventDto> {
    with_db(|c| read_pm_events(c, parent, after_seq, limit).ok()).unwrap_or_default()
}

fn read_pm_events(
    c: &Connection,
    parent: &str,
    after_seq: i64,
    limit: usize,
) -> rusqlite::Result<Vec<PmEventDto>> {
    let mut stmt = c.prepare(
        "SELECT seq, parent_conversation_id, plan_id, kind, task_id, created_at, payload_json
         FROM pm_events WHERE parent_conversation_id = ?1 AND seq > ?2 ORDER BY seq LIMIT ?3",
    )?;
    let limit = i64::try_from(limit).unwrap_or(i64::MAX);
    let rows = stmt.query_map(params![parent, after_seq, limit], |r| {
        let raw: String = r.get(6)?;
        let payload = serde_json::from_str(&raw).map_err(|err| {
            rusqlite::Error::FromSqlConversionFailure(6, rusqlite::types::Type::Text, Box::new(err))
        })?;
        Ok(PmEventDto {
            seq: r.get(0)?,
            parent_conversation_id: r.get(1)?,
            plan_id: r.get(2)?,
            kind: r.get(3)?,
            task_id: r.get(4)?,
            created_at: r.get(5)?,
            payload,
        })
    })?;
    rows.collect()
}

pub fn pm_event_ack(parent: &str, seq: i64) -> bool {
    with_db(|c| ack_pm_event(c, parent, seq).ok()).is_some()
}

fn ack_pm_event(c: &Connection, parent: &str, seq: i64) -> rusqlite::Result<()> {
    let tx = c.unchecked_transaction()?;
    tx.execute(
        "INSERT INTO pm_event_cursor (parent_conversation_id, acked_seq) VALUES (?1, ?2)
         ON CONFLICT(parent_conversation_id) DO UPDATE
         SET acked_seq = MAX(acked_seq, excluded.acked_seq)",
        params![parent, seq.max(0)],
    )?;
    prune_pm_events(&tx, parent)?;
    tx.commit()
}

fn prune_pm_events(c: &Connection, parent: &str) -> rusqlite::Result<()> {
    c.execute(
        "DELETE FROM pm_events WHERE parent_conversation_id = ?1 AND seq < (
           SELECT seq FROM pm_events WHERE parent_conversation_id = ?1
             AND seq <= (SELECT acked_seq FROM pm_event_cursor WHERE parent_conversation_id = ?1)
           ORDER BY seq DESC LIMIT 1 OFFSET 499
         )",
        params![parent],
    )?;
    Ok(())
}

pub fn pm_event_cursor(parent: &str) -> i64 {
    with_db(|c| read_pm_event_cursor(c, parent).ok()).unwrap_or(0)
}

fn read_pm_event_cursor(c: &Connection, parent: &str) -> rusqlite::Result<i64> {
    c.query_row(
        "SELECT COALESCE((SELECT acked_seq FROM pm_event_cursor WHERE parent_conversation_id = ?1), 0)",
        params![parent],
        |r| r.get(0),
    )
}

#[cfg(test)]
pub(crate) fn pm_journal_from_reopened_db(parent: &str) -> (i64, Vec<PmEventDto>) {
    let path = with_db(|c| c.path().map(str::to_owned)).expect("SQLite test path");
    let c = Connection::open_with_flags(path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
        .expect("reopen SQLite test database");
    (
        read_pm_event_cursor(&c, parent).unwrap(),
        read_pm_events(&c, parent, 0, usize::MAX).unwrap(),
    )
}

#[cfg(test)]
pub(crate) fn cleanup_pm_recovery_test(root: &str, children: &[String]) {
    with_db(|c| {
        let tx = c.unchecked_transaction().ok()?;
        for child in children {
            tx.execute(
                "DELETE FROM running_turns WHERE conversation_id = ?1",
                [child],
            )
            .ok()?;
        }
        for statement in [
            "DELETE FROM delegated_tasks WHERE root_conversation_id = ?1",
            "DELETE FROM pm_plans WHERE root_conversation_id = ?1",
        ] {
            tx.execute(statement, [root]).ok()?;
        }
        for statement in [
            "DELETE FROM pm_events WHERE parent_conversation_id = ?1",
            "DELETE FROM pm_event_cursor WHERE parent_conversation_id = ?1",
            "DELETE FROM conversation_pm_state WHERE conversation_id = ?1",
        ] {
            for parent in std::iter::once(root).chain(children.iter().map(String::as_str)) {
                tx.execute(statement, [parent]).ok()?;
            }
        }
        tx.commit().ok()
    })
    .expect("clean up PM recovery fixture");
}

#[cfg(test)]
mod pm_event_tests {
    use super::*;

    fn append(c: &Connection, parent: &str) -> i64 {
        insert_pm_event(
            c,
            &PmEventDto {
                seq: 0,
                parent_conversation_id: parent.to_string(),
                plan_id: "plan".to_string(),
                kind: "task_completed".to_string(),
                task_id: "task".to_string(),
                created_at: chrono::Utc::now().to_rfc3339(),
                payload: serde_json::json!({"planTaskId": "T1"}),
            },
        )
        .unwrap()
    }

    #[test]
    fn events_are_ordered_and_scoped_to_parent() {
        let c = Connection::open_in_memory().unwrap();
        c.execute_batch(PM_EVENT_SCHEMA).unwrap();
        let first = append(&c, "parent-a");
        let other = append(&c, "parent-b");
        let second = append(&c, "parent-a");
        assert!(first < other && other < second);
        let events = read_pm_events(&c, "parent-a", 0, 2).unwrap();
        assert_eq!(
            events.iter().map(|event| event.seq).collect::<Vec<_>>(),
            [first, second]
        );
        let event = &read_pm_events(&c, "parent-a", first, 1).unwrap()[0];
        let json = serde_json::to_value(event).unwrap();
        assert_eq!(json["seq"], second);
        assert_eq!(json["parentConversationId"], "parent-a");
        assert_eq!(json["planId"], "plan");
        assert_eq!(json["taskId"], "task");
        assert_eq!(json["payload"]["planTaskId"], "T1");
        assert!(chrono::DateTime::parse_from_rfc3339(&event.created_at).is_ok());
    }

    #[test]
    fn ack_only_advances_and_retains_latest_500_acknowledged_events() {
        let c = Connection::open_in_memory().unwrap();
        c.execute_batch(PM_EVENT_SCHEMA).unwrap();
        assert_eq!(read_pm_event_cursor(&c, "parent-a").unwrap(), 0);
        let other = append(&c, "parent-b");
        let acked: Vec<_> = (0..505).map(|_| append(&c, "parent-a")).collect();
        let latest_acked = acked[504];
        let unacked = append(&c, "parent-a");
        ack_pm_event(&c, "parent-a", latest_acked).unwrap();
        ack_pm_event(&c, "parent-a", acked[10]).unwrap();
        assert_eq!(read_pm_event_cursor(&c, "parent-a").unwrap(), latest_acked);
        let events = read_pm_events(&c, "parent-a", 0, 600).unwrap();
        assert_eq!(events.len(), 501);
        assert_eq!(events[0].seq, acked[5]);
        assert_eq!(events[500].seq, unacked);
        assert_eq!(read_pm_events(&c, "parent-b", 0, 1).unwrap()[0].seq, other);
        assert_eq!(read_pm_event_cursor(&c, "parent-b").unwrap(), 0);
    }
}

#[cfg(test)]
mod agy_sandbox_account_tests {
    use super::*;

    fn mem() -> Connection {
        let c = Connection::open_in_memory().unwrap();
        c.execute_batch(AGY_SANDBOX_SCHEMA).unwrap();
        c
    }

    fn row(id: &str, label: &str) -> AgySandboxAccountRow {
        AgySandboxAccountRow {
            id: id.to_string(),
            label: label.to_string(),
            email: String::new(),
            plan: String::new(),
            created_at: "2026-12-26T10:00:00+00:00".to_string(),
            enabled: true,
            share_git: false,
            share_ssh: false,
        }
    }

    #[test]
    fn create_list_get_rename_delete() {
        let c = mem();
        insert_agy_sandbox_account_on(&c, &row("acc-1", "Chính")).unwrap();
        insert_agy_sandbox_account_on(&c, &row("acc-2", "Phụ")).unwrap();
        let all = list_agy_sandbox_accounts_on(&c).unwrap();
        assert_eq!(
            all.iter().map(|a| a.id.as_str()).collect::<Vec<_>>(),
            ["acc-1", "acc-2"]
        );
        assert_eq!(
            get_agy_sandbox_account_on(&c, "acc-1")
                .unwrap()
                .unwrap()
                .label,
            "Chính"
        );
        assert!(get_agy_sandbox_account_on(&c, "nope").unwrap().is_none());

        assert_eq!(
            c.execute(
                "UPDATE agy_sandbox_account SET label = ?2 WHERE id = ?1",
                params!["acc-1", "Mới"]
            )
            .unwrap(),
            1
        );
        assert_eq!(
            get_agy_sandbox_account_on(&c, "acc-1")
                .unwrap()
                .unwrap()
                .label,
            "Mới"
        );

        assert!(delete_agy_sandbox_account_on(&c, "acc-1").unwrap());
        assert!(!delete_agy_sandbox_account_on(&c, "acc-1").unwrap());
        assert_eq!(list_agy_sandbox_accounts_on(&c).unwrap().len(), 1);
    }

    #[test]
    fn duplicate_id_is_rejected_without_overwriting() {
        let c = mem();
        insert_agy_sandbox_account_on(&c, &row("acc-1", "Chính")).unwrap();
        let err = insert_agy_sandbox_account_on(&c, &row("acc-1", "Khác")).unwrap_err();
        assert!(err.contains("đã tồn tại"), "{err}");
        assert_eq!(
            get_agy_sandbox_account_on(&c, "acc-1")
                .unwrap()
                .unwrap()
                .label,
            "Chính"
        );
    }

    #[test]
    fn conversation_link_set_replace_clear_and_cascade_on_delete() {
        let c = mem();
        insert_agy_sandbox_account_on(&c, &row("acc-1", "A")).unwrap();
        insert_agy_sandbox_account_on(&c, &row("acc-2", "B")).unwrap();
        assert!(set_conversation_agy_account_on(&c, "conv", "ghost").is_err());

        set_conversation_agy_account_on(&c, "conv", "acc-1").unwrap();
        set_conversation_agy_account_on(&c, "conv", "acc-2").unwrap();
        let linked = |cid: &str| -> Option<String> {
            c.query_row(
                "SELECT account_id FROM conversation_agy_account WHERE conversation_id = ?1",
                params![cid],
                |r| r.get(0),
            )
            .ok()
        };
        assert_eq!(linked("conv").as_deref(), Some("acc-2"));

        assert!(delete_agy_sandbox_account_on(&c, "acc-2").unwrap());
        assert_eq!(linked("conv"), None);
    }

    #[test]
    fn sharing_flags_default_off_and_patch_keeps_unset() {
        let c = mem();
        insert_agy_sandbox_account_on(&c, &row("acc-1", "A")).unwrap();
        let got = get_agy_sandbox_account_on(&c, "acc-1").unwrap().unwrap();
        assert!(!got.share_git && !got.share_ssh);
        assert!(set_agy_sandbox_sharing_on(&c, "acc-1", Some(true), None).unwrap());
        let got = get_agy_sandbox_account_on(&c, "acc-1").unwrap().unwrap();
        assert!(got.share_git && !got.share_ssh);
        assert!(set_agy_sandbox_sharing_on(&c, "acc-1", None, Some(true)).unwrap());
        let got = get_agy_sandbox_account_on(&c, "acc-1").unwrap().unwrap();
        assert!(got.share_git && got.share_ssh);
        assert!(set_agy_sandbox_sharing_on(&c, "acc-1", Some(false), None).unwrap());
        let got = get_agy_sandbox_account_on(&c, "acc-1").unwrap().unwrap();
        assert!(!got.share_git && got.share_ssh);
        assert!(!set_agy_sandbox_sharing_on(&c, "nope", Some(true), None).unwrap());
    }

    #[test]
    fn migration_adds_sharing_columns_once_and_keeps_rows() {
        let c = Connection::open_in_memory().unwrap();
        c.execute_batch(
            "CREATE TABLE agy_sandbox_account (
                id TEXT PRIMARY KEY, label TEXT NOT NULL, email TEXT NOT NULL DEFAULT '',
                plan TEXT NOT NULL DEFAULT '', created_at TEXT NOT NULL,
                enabled INTEGER NOT NULL DEFAULT 1);
             INSERT INTO agy_sandbox_account (id, label, created_at) VALUES ('old', 'Cũ', 'x');",
        )
        .unwrap();
        for _ in 0..3 {
            add_missing_columns(&c, "agy_sandbox_account", AGY_SANDBOX_EXTRA_COLUMNS);
        }
        let got = get_agy_sandbox_account_on(&c, "old").unwrap().unwrap();
        assert_eq!(got.label, "Cũ");
        assert!(!got.share_git && !got.share_ssh);
        // Cột chỉ được thêm đúng một lần
        let n: i64 = c
            .query_row(
                "SELECT COUNT(*) FROM pragma_table_info('agy_sandbox_account') WHERE name = 'share_git'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(n, 1);
    }

    #[test]
    fn accounts_and_links_survive_reopen() {
        let path = std::env::temp_dir().join(format!(
            "muop-agy-sandbox-test-{}-{}.db",
            std::process::id(),
            chrono::Utc::now().timestamp_nanos_opt().unwrap_or_default()
        ));
        {
            let c = Connection::open(&path).unwrap();
            c.execute_batch(AGY_SANDBOX_SCHEMA).unwrap();
            insert_agy_sandbox_account_on(&c, &row("acc-1", "A")).unwrap();
            set_conversation_agy_account_on(&c, "conv", "acc-1").unwrap();
        }
        let c = Connection::open(&path).unwrap();
        c.execute_batch(AGY_SANDBOX_SCHEMA).unwrap();
        assert_eq!(list_agy_sandbox_accounts_on(&c).unwrap().len(), 1);
        let acc: String = c
            .query_row(
                "SELECT account_id FROM conversation_agy_account WHERE conversation_id = 'conv'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(acc, "acc-1");
        drop(c);
        let _ = fs::remove_file(&path);
        let _ = fs::remove_file(path.with_extension("db-wal"));
        let _ = fs::remove_file(path.with_extension("db-shm"));
    }
}

#[cfg(test)]
mod cli_sandbox_account_tests {
    use super::*;

    fn mem() -> Connection {
        let c = Connection::open_in_memory().unwrap();
        c.execute_batch(CLI_SANDBOX_SCHEMA).unwrap();
        c
    }

    fn row(provider: &str, id: &str, label: &str) -> CliSandboxAccountRow {
        CliSandboxAccountRow {
            provider: provider.to_string(),
            id: id.to_string(),
            label: label.to_string(),
            created_at: "2026-12-28T10:00:00+00:00".to_string(),
            share_git: false,
            share_ssh: false,
        }
    }

    #[test]
    fn crud_is_scoped_by_provider_and_rejects_duplicate() {
        let c = mem();
        insert_cli_sandbox_account_on(&c, &row("claude-cli", "sb-000000000001", "Work")).unwrap();
        insert_cli_sandbox_account_on(&c, &row("claude-cli", "sb-000000000002", "Personal"))
            .unwrap();
        // Cùng id nhưng khác provider được phép vì khóa chính là (provider, id)
        insert_cli_sandbox_account_on(&c, &row("codex", "sb-000000000001", "Codex Work")).unwrap();

        let claude = list_cli_sandbox_accounts_on(&c, "claude-cli").unwrap();
        assert_eq!(
            claude.iter().map(|a| a.id.as_str()).collect::<Vec<_>>(),
            ["sb-000000000001", "sb-000000000002"]
        );
        let codex = list_cli_sandbox_accounts_on(&c, "codex").unwrap();
        assert_eq!(codex.len(), 1);
        assert_eq!(codex[0].label, "Codex Work");
        assert_eq!(list_all_cli_sandbox_accounts_on(&c).unwrap().len(), 3);

        // Trùng (provider, id) bị từ chối và không ghi đè
        let err =
            insert_cli_sandbox_account_on(&c, &row("claude-cli", "sb-000000000001", "Ghi đè"))
                .unwrap_err();
        assert!(err.contains("đã tồn tại"), "{err}");
        assert_eq!(
            get_cli_sandbox_account_on(&c, "claude-cli", "sb-000000000001")
                .unwrap()
                .unwrap()
                .label,
            "Work"
        );
        assert!(get_cli_sandbox_account_on(&c, "claude-cli", "nope")
            .unwrap()
            .is_none());

        // Đổi tên chỉ ảnh hưởng đúng (provider, id)
        assert!(
            rename_cli_sandbox_account_on(&c, "claude-cli", "sb-000000000001", "Work Mới").unwrap()
        );
        assert!(!rename_cli_sandbox_account_on(&c, "codex", "missing", "X").unwrap());
        assert_eq!(
            get_cli_sandbox_account_on(&c, "claude-cli", "sb-000000000001")
                .unwrap()
                .unwrap()
                .label,
            "Work Mới"
        );
        assert_eq!(
            get_cli_sandbox_account_on(&c, "codex", "sb-000000000001")
                .unwrap()
                .unwrap()
                .label,
            "Codex Work"
        );

        // Xóa đúng (provider, id)
        assert!(delete_cli_sandbox_account_on(&c, "claude-cli", "sb-000000000001").unwrap());
        assert!(!delete_cli_sandbox_account_on(&c, "claude-cli", "sb-000000000001").unwrap());
        assert_eq!(
            list_cli_sandbox_accounts_on(&c, "claude-cli")
                .unwrap()
                .len(),
            1
        );
        assert_eq!(list_cli_sandbox_accounts_on(&c, "codex").unwrap().len(), 1);
    }

    #[test]
    fn sharing_flags_default_off_and_preserve_unset() {
        let c = mem();
        insert_cli_sandbox_account_on(&c, &row("claude-cli", "sb-111111111111", "A")).unwrap();
        insert_cli_sandbox_account_on(&c, &row("codex", "sb-111111111111", "B")).unwrap();

        let got = get_cli_sandbox_account_on(&c, "claude-cli", "sb-111111111111")
            .unwrap()
            .unwrap();
        assert!(!got.share_git && !got.share_ssh);

        assert!(
            set_cli_sandbox_sharing_on(&c, "claude-cli", "sb-111111111111", Some(true), None)
                .unwrap()
        );
        let got = get_cli_sandbox_account_on(&c, "claude-cli", "sb-111111111111")
            .unwrap()
            .unwrap();
        assert!(got.share_git && !got.share_ssh);
        // Provider khác cùng id không bị đổi
        let other = get_cli_sandbox_account_on(&c, "codex", "sb-111111111111")
            .unwrap()
            .unwrap();
        assert!(!other.share_git && !other.share_ssh);

        assert!(
            set_cli_sandbox_sharing_on(&c, "claude-cli", "sb-111111111111", None, Some(true))
                .unwrap()
        );
        let got = get_cli_sandbox_account_on(&c, "claude-cli", "sb-111111111111")
            .unwrap()
            .unwrap();
        assert!(got.share_git && got.share_ssh);

        assert!(
            set_cli_sandbox_sharing_on(&c, "claude-cli", "sb-111111111111", Some(false), None)
                .unwrap()
        );
        let got = get_cli_sandbox_account_on(&c, "claude-cli", "sb-111111111111")
            .unwrap()
            .unwrap();
        assert!(!got.share_git && got.share_ssh);
        assert!(!set_cli_sandbox_sharing_on(&c, "claude-cli", "nope", Some(true), None).unwrap());
    }

    #[test]
    fn conversation_link_set_replace_clear_and_cascade_on_delete() {
        let c = mem();
        insert_cli_sandbox_account_on(&c, &row("claude-cli", "sb-aaaaaaaaaaaa", "C1")).unwrap();
        insert_cli_sandbox_account_on(&c, &row("codex", "sb-aaaaaaaaaaaa", "X1")).unwrap();
        insert_cli_sandbox_account_on(&c, &row("claude-cli", "sb-bbbbbbbbbbbb", "C2")).unwrap();

        // Từ chối tài khoản không tồn tại
        assert!(set_conversation_cli_account_on(&c, "conv-1", "claude-cli", "ghost").is_err());

        // Gắn và ghi đè liên kết
        set_conversation_cli_account_on(&c, "conv-1", "claude-cli", "sb-aaaaaaaaaaaa").unwrap();
        set_conversation_cli_account_on(&c, "conv-1", "claude-cli", "sb-bbbbbbbbbbbb").unwrap();
        set_conversation_cli_account_on(&c, "conv-2", "claude-cli", "sb-aaaaaaaaaaaa").unwrap();
        set_conversation_cli_account_on(&c, "conv-3", "codex", "sb-aaaaaaaaaaaa").unwrap();

        assert_eq!(
            get_conversation_cli_account_on(&c, "conv-1"),
            Some(ConversationCliAccount {
                provider: "claude-cli".into(),
                account_id: "sb-bbbbbbbbbbbb".into(),
            })
        );
        assert_eq!(
            conversations_for_cli_account_on(&c, "claude-cli", "sb-aaaaaaaaaaaa").unwrap(),
            vec!["conv-2".to_string()]
        );

        // Xóa tài khoản Claude sb-aaaa... xóa luôn liên kết conv-2 nhưng GIỮ conv-3 của Codex cùng id
        assert!(delete_cli_sandbox_account_on(&c, "claude-cli", "sb-aaaaaaaaaaaa").unwrap());
        assert_eq!(get_conversation_cli_account_on(&c, "conv-2"), None);
        assert_eq!(
            get_conversation_cli_account_on(&c, "conv-3"),
            Some(ConversationCliAccount {
                provider: "codex".into(),
                account_id: "sb-aaaaaaaaaaaa".into(),
            })
        );

        // Gỡ liên kết thủ công
        clear_conversation_cli_account_on(&c, "conv-1").unwrap();
        assert_eq!(get_conversation_cli_account_on(&c, "conv-1"), None);
    }

    #[test]
    fn migration_runs_repeatedly_without_error_and_preserves_rows() {
        let c = Connection::open_in_memory().unwrap();
        // Bảng đời cũ chưa có share_git / share_ssh
        c.execute_batch(
            "CREATE TABLE cli_sandbox_account (
                provider TEXT NOT NULL,
                id TEXT NOT NULL,
                label TEXT NOT NULL,
                created_at TEXT NOT NULL,
                PRIMARY KEY (provider, id));
             INSERT INTO cli_sandbox_account (provider, id, label, created_at)
             VALUES ('claude-cli', 'sb-123456789abc', 'Cũ', '2026-12-28T00:00:00Z');",
        )
        .unwrap();

        // Chạy schema + migration lặp lại 3 lần đều không lỗi
        for _ in 0..3 {
            c.execute_batch(CLI_SANDBOX_SCHEMA).unwrap();
            add_missing_columns(&c, "cli_sandbox_account", CLI_SANDBOX_EXTRA_COLUMNS);
        }

        let got = get_cli_sandbox_account_on(&c, "claude-cli", "sb-123456789abc")
            .unwrap()
            .unwrap();
        assert_eq!(got.label, "Cũ");
        assert!(!got.share_git && !got.share_ssh);

        let col_count: i64 = c
            .query_row(
                "SELECT COUNT(*) FROM pragma_table_info('cli_sandbox_account') WHERE name = 'share_git'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(col_count, 1);

        let idx_count: i64 = c
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name = 'idx_conversation_cli_account_provider_account'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(idx_count, 1);
    }

    #[test]
    fn accounts_and_links_survive_reopen() {
        let path = std::env::temp_dir().join(format!(
            "muop-cli-sandbox-test-{}-{}.db",
            std::process::id(),
            chrono::Utc::now().timestamp_nanos_opt().unwrap_or_default()
        ));
        {
            let c = Connection::open(&path).unwrap();
            c.execute_batch(CLI_SANDBOX_SCHEMA).unwrap();
            insert_cli_sandbox_account_on(&c, &row("codex", "sb-abcdef012345", "Dev")).unwrap();
            set_conversation_cli_account_on(&c, "conv-x", "codex", "sb-abcdef012345").unwrap();
        }
        let c = Connection::open(&path).unwrap();
        c.execute_batch(CLI_SANDBOX_SCHEMA).unwrap();
        assert_eq!(list_cli_sandbox_accounts_on(&c, "codex").unwrap().len(), 1);
        assert_eq!(
            get_conversation_cli_account_on(&c, "conv-x"),
            Some(ConversationCliAccount {
                provider: "codex".into(),
                account_id: "sb-abcdef012345".into(),
            })
        );
        drop(c);
        let _ = fs::remove_file(&path);
        let _ = fs::remove_file(path.with_extension("db-wal"));
        let _ = fs::remove_file(path.with_extension("db-shm"));
    }
}
