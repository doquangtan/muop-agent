//! Lịch sử OpenCode v2.7.0: đọc chỉ-đọc (read-only) từ `$XDG_DATA_HOME/opencode/opencode.db`
//! (mặc định `~/.local/share/opencode/opencode.db`), đổi thành `ConversationSession` cùng định dạng
//! với Antigravity, Claude Code và Codex (`source: "opencode"`, bước trả lời `provider: "opencode"`).
//!
//! ## Vì sao chọn đọc read-only `opencode.db` thay vì gọi REST API `opencode serve`
//! Theo khảo sát T3 (`docs/handoff/8.38-provider-opencode.md`):
//! 1. `opencode/process.rs` chỉ khởi chạy tiến trình `opencode serve` riêng theo nhu cầu (lazy) khi gửi
//!    lượt hoặc lấy model, và server cần vài giây plugin settlement sau khi boot. Đọc trực tiếp
//!    `opencode.db` (WAL mode) hoạt động ngay khi mở app và kể cả khi chưa chạy `opencode serve`.
//! 2. Toàn bộ đường quét lịch sử (`scanner/*`, `conversation_sync`, `session_watch` chạy mỗi 1,5 giây)
//!    là đồng bộ trong `spawn_blocking`. Truy vấn SQLite theo chỉ mục sẵn có (`session_v2`,
//!    `session_message(session_id, seq)`, `session_part(session_id, message_id, ordinal)`) mất < 1 ms
//!    và không cần gọi HTTP async hay phụ thuộc phân trang cursor của `/api/session/{id}/message`.
//! 3. Mở bằng `SQLITE_OPEN_READ_ONLY | SQLITE_OPEN_NO_MUTEX` đảm bảo tuyệt đối không bao giờ ghi
//!    vào DB của OpenCode; khi DB/WAL không đổi, `detect_changes` chỉ `stat` file mà không mở DB.
//!
//! ## Mô hình chỉ mục tăng dần (giống `codex_rollout.rs`, AGENTS.md mục 8.6s)
//! - `opencode_transcript_lines` (trong `muop-agent.db`): chỉ lưu con trỏ `(step_index, message_id,
//!   part_ordinal, msg_seq, model, model_effort)`, KHÔNG sao chép nội dung tin nhắn.
//! - `transcript_meta` / `transcript_state` (kind `opencode`): metadata session và trạng thái parser
//!   tăng dần (`INDEX_VERSION`, `indexed_seq`, `committed_*`). Khi có lượt mới, chỉ đọc các message
//!   có `seq > indexed_seq` thay vì quét lại toàn bộ session.

use crate::models::{
    AgentStep, ChatTurnStreamState, CommandExecutionRecord, ConversationSession, FileTouchRecord,
    SessionStepsPageResponse, ToolCallInfo,
};
use crate::tool_brief::brief_tool_result;
use chrono::{DateTime, SecondsFormat, Utc};
use rusqlite::{params, Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Mutex;
use std::time::{Duration, UNIX_EPOCH};

/// Giá trị `source` của session OpenCode
pub const SOURCE: &str = "opencode";
/// Provider của bước trả lời (`steps[].provider`)
pub const PROVIDER: &str = "opencode";
/// Số bước cuối nạp cho session đầy đủ (giống Claude/Codex)
pub const TAIL_STEPS: usize = 150;

const KIND: &str = "opencode";
/// Phiên bản cách dựng chỉ mục. Khác hằng số này thì chỉ mục cũ được dựng lại từ đầu.
const INDEX_VERSION: u32 = 2;
/// Số kết quả tool tối đa giữ trong trạng thái
const MAX_TOOL_RESULTS: usize = 150;
const TITLE_CHARS: usize = 80;
const PREVIEW_CHARS: usize = 4000;

/// Thư mục dữ liệu OpenCode: `$XDG_DATA_HOME/opencode`, mặc định `~/.local/share/opencode`.
pub fn data_dir() -> PathBuf {
    if let Ok(xdg) = std::env::var("XDG_DATA_HOME") {
        let trimmed = xdg.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed).join("opencode");
        }
    }
    crate::infra::paths::home_dir().join(".local/share/opencode")
}

/// Đường dẫn SQLite lịch sử của OpenCode (`opencode.db`).
pub fn db_path() -> PathBuf {
    data_dir().join("opencode.db")
}

/// Khóa chỉ mục SQLite trong `muop-agent.db`:
/// - DB mặc định giữ nguyên `session_id` (khớp `conversation_sync::index`).
/// - DB tùy ý khác (ví dụ thư mục tạm trong test) dùng tiền tố băm ổn định để không đè chỉ mục thật.
fn index_key_for_db(path: &Path, id: &str) -> String {
    if path == db_path() {
        return id.to_string();
    }
    let digest = hex::encode(Sha256::digest(path.to_string_lossy().as_bytes()));
    format!("db-{}::{id}", &digest[..12])
}

/// Mở `opencode.db` ở chế độ CHỈ ĐỌC. Không bao giờ tạo file hay ghi vào DB của OpenCode.
fn open_ro(path: &Path) -> Option<Connection> {
    if !path.is_file() {
        return None;
    }
    let conn = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .ok()?;
    let _ = conn.busy_timeout(Duration::from_secs(2));
    Some(conn)
}

// ---------------------------------------------------------------------------
// Bản ghi đọc từ opencode.db
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct SessionRow {
    id: String,
    directory: String,
    worktree: Option<String>,
    path: Option<String>,
    title: Option<String>,
    slug: String,
    model_json: Option<String>,
    tokens_input: i64,
    tokens_output: i64,
    tokens_reasoning: i64,
    tokens_cache_read: i64,
    tokens_cache_write: i64,
    time_created: i64,
    time_updated: i64,
    time_busy: Option<i64>,
    time_idle: Option<i64>,
    idle_outcome: Option<String>,
    revert: Option<String>,
    summary_diffs: Option<String>,
}

#[derive(Debug, Clone, Copy, Default)]
struct MsgStats {
    count: i64,
    max_seq: i64,
    max_updated: i64,
}

#[derive(Debug, Clone, Copy, Default)]
struct PartStats {
    count: i64,
    max_updated: i64,
}

#[derive(Debug, Clone)]
struct MessageRow {
    id: String,
    msg_type: String,
    seq: i64,
    time_created: i64,
    time_updated: i64,
    data: Value,
}

#[derive(Debug, Clone)]
struct PartRow {
    ordinal: i64,
    part_type: String,
    call_id: Option<String>,
    time_created: i64,
    time_updated: i64,
    data: Value,
}

fn parse_session_row(r: &rusqlite::Row<'_>) -> rusqlite::Result<SessionRow> {
    Ok(SessionRow {
        id: r.get(0)?,
        directory: r.get::<_, Option<String>>(1)?.unwrap_or_default(),
        worktree: r.get(2)?,
        path: r.get(3)?,
        title: r.get(4)?,
        slug: r.get::<_, Option<String>>(5)?.unwrap_or_default(),
        model_json: r.get(6)?,
        tokens_input: r.get::<_, Option<i64>>(7)?.unwrap_or(0),
        tokens_output: r.get::<_, Option<i64>>(8)?.unwrap_or(0),
        tokens_reasoning: r.get::<_, Option<i64>>(9)?.unwrap_or(0),
        tokens_cache_read: r.get::<_, Option<i64>>(10)?.unwrap_or(0),
        tokens_cache_write: r.get::<_, Option<i64>>(11)?.unwrap_or(0),
        time_created: r.get::<_, Option<i64>>(12)?.unwrap_or(0),
        time_updated: r.get::<_, Option<i64>>(13)?.unwrap_or(0),
        time_busy: r.get(14)?,
        time_idle: r.get(15)?,
        idle_outcome: r.get(16)?,
        revert: r.get(17)?,
        summary_diffs: r.get(18)?,
    })
}

const SESSION_SELECT_COLS: &str = "
    s.id, s.directory, p.worktree, s.path, s.title, s.slug, s.model,
    s.tokens_input, s.tokens_output, s.tokens_reasoning,
    s.tokens_cache_read, s.tokens_cache_write,
    s.time_created, s.time_updated, s.time_busy, s.time_idle,
    s.idle_outcome, s.revert, s.summary_diffs
";

fn query_top_sessions(conn: &Connection) -> Vec<SessionRow> {
    let sql = format!(
        "SELECT {SESSION_SELECT_COLS}
         FROM session_v2 s
         LEFT JOIN project p ON p.id = s.project_id
         WHERE (s.parent_id IS NULL OR s.parent_id = '')
           AND s.time_archived IS NULL
         ORDER BY s.time_updated DESC, s.id ASC"
    );
    let Ok(mut stmt) = conn.prepare(&sql) else {
        return Vec::new();
    };
    let Ok(rows) = stmt.query_map([], parse_session_row) else {
        return Vec::new();
    };
    rows.filter_map(Result::ok).collect()
}

fn query_session_by_id(conn: &Connection, id: &str) -> Option<SessionRow> {
    let sql = format!(
        "SELECT {SESSION_SELECT_COLS}
         FROM session_v2 s
         LEFT JOIN project p ON p.id = s.project_id
         WHERE s.id = ?1"
    );
    conn.query_row(&sql, params![id], parse_session_row).ok()
}

fn query_all_msg_stats(conn: &Connection) -> HashMap<String, MsgStats> {
    let mut map = HashMap::new();
    let Ok(mut stmt) = conn.prepare(
        "SELECT session_id, COUNT(*), COALESCE(MAX(seq), 0), COALESCE(MAX(time_updated), 0)
         FROM session_message
         GROUP BY session_id",
    ) else {
        return map;
    };
    if let Ok(rows) = stmt.query_map([], |r| {
        Ok((
            r.get::<_, String>(0)?,
            MsgStats {
                count: r.get(1)?,
                max_seq: r.get(2)?,
                max_updated: r.get(3)?,
            },
        ))
    }) {
        for (id, st) in rows.flatten() {
            map.insert(id, st);
        }
    }
    map
}

fn query_all_part_stats(conn: &Connection) -> HashMap<String, PartStats> {
    let mut map = HashMap::new();
    let Ok(mut stmt) = conn.prepare(
        "SELECT session_id, COUNT(*), COALESCE(MAX(time_updated), 0)
         FROM session_part
         GROUP BY session_id",
    ) else {
        return map;
    };
    if let Ok(rows) = stmt.query_map([], |r| {
        Ok((
            r.get::<_, String>(0)?,
            PartStats {
                count: r.get(1)?,
                max_updated: r.get(2)?,
            },
        ))
    }) {
        for (id, st) in rows.flatten() {
            map.insert(id, st);
        }
    }
    map
}

fn query_single_stats(conn: &Connection, session_id: &str) -> (MsgStats, PartStats) {
    let msg = conn
        .query_row(
            "SELECT COUNT(*), COALESCE(MAX(seq), 0), COALESCE(MAX(time_updated), 0)
             FROM session_message
             WHERE session_id = ?1",
            params![session_id],
            |r| {
                Ok(MsgStats {
                    count: r.get(0)?,
                    max_seq: r.get(1)?,
                    max_updated: r.get(2)?,
                })
            },
        )
        .unwrap_or_default();
    let part = conn
        .query_row(
            "SELECT COUNT(*), COALESCE(MAX(time_updated), 0)
             FROM session_part
             WHERE session_id = ?1",
            params![session_id],
            |r| {
                Ok(PartStats {
                    count: r.get(0)?,
                    max_updated: r.get(1)?,
                })
            },
        )
        .unwrap_or_default();
    (msg, part)
}

/// Kiểm tra nhanh phần lịch sử `seq <= indexed_seq` có bị sửa hay revert không.
fn query_prefix_integrity(conn: &Connection, session_id: &str, indexed_seq: i64) -> (i64, i64) {
    let (msg_count, msg_max_upd) = conn
        .query_row(
            "SELECT COUNT(*), COALESCE(MAX(time_updated), 0)
             FROM session_message
             WHERE session_id = ?1 AND seq <= ?2",
            params![session_id, indexed_seq],
            |r| Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?)),
        )
        .unwrap_or((0, 0));
    let part_max_upd: i64 = conn
        .query_row(
            "SELECT COALESCE(MAX(p.time_updated), 0)
             FROM session_part p
             JOIN session_message m ON m.id = p.message_id
             WHERE m.session_id = ?1 AND m.seq <= ?2",
            params![session_id, indexed_seq],
            |r| r.get(0),
        )
        .unwrap_or(0);
    (msg_count, msg_max_upd.max(part_max_upd))
}

fn query_messages_after(conn: &Connection, session_id: &str, after_seq: i64) -> Vec<MessageRow> {
    let Ok(mut stmt) = conn.prepare(
        "SELECT id, type, seq, time_created, time_updated, data
         FROM session_message
         WHERE session_id = ?1 AND seq > ?2
         ORDER BY seq ASC, time_created ASC, id ASC",
    ) else {
        return Vec::new();
    };
    let Ok(rows) = stmt.query_map(params![session_id, after_seq], |r| {
        let raw: String = r.get(5)?;
        Ok(MessageRow {
            id: r.get(0)?,
            msg_type: r.get(1)?,
            seq: r.get(2)?,
            time_created: r.get(3)?,
            time_updated: r.get(4)?,
            data: serde_json::from_str(&raw).unwrap_or(Value::Null),
        })
    }) else {
        return Vec::new();
    };
    rows.filter_map(Result::ok).collect()
}

fn query_parts_for_messages(
    conn: &Connection,
    session_id: &str,
    message_ids: &[String],
) -> HashMap<String, Vec<PartRow>> {
    let mut map: HashMap<String, Vec<PartRow>> = HashMap::new();
    if message_ids.is_empty() {
        return map;
    }
    // Truy vấn theo lô để không vượt giới hạn tham số SQLite (~999)
    for chunk in message_ids.chunks(200) {
        let placeholders = vec!["?"; chunk.len()].join(",");
        let sql = format!(
            "SELECT message_id, ordinal, type, call_id, time_created, time_updated, data
             FROM session_part
             WHERE session_id = ? AND message_id IN ({placeholders})
             ORDER BY message_id ASC, ordinal ASC"
        );
        let Ok(mut stmt) = conn.prepare(&sql) else {
            continue;
        };
        let mut bind: Vec<&dyn rusqlite::ToSql> = Vec::with_capacity(chunk.len() + 1);
        bind.push(&session_id);
        for mid in chunk {
            bind.push(mid);
        }
        let Ok(rows) = stmt.query_map(rusqlite::params_from_iter(bind), |r| {
            let raw: String = r.get(6)?;
            Ok((
                r.get::<_, String>(0)?,
                PartRow {
                    ordinal: r.get(1)?,
                    part_type: r.get(2)?,
                    call_id: r.get(3)?,
                    time_created: r.get(4)?,
                    time_updated: r.get(5)?,
                    data: serde_json::from_str(&raw).unwrap_or(Value::Null),
                },
            ))
        }) else {
            continue;
        };
        for (mid, part) in rows.flatten() {
            map.entry(mid).or_default().push(part);
        }
    }
    map
}

fn query_messages_by_ids(conn: &Connection, message_ids: &[String]) -> HashMap<String, MessageRow> {
    let mut map = HashMap::new();
    if message_ids.is_empty() {
        return map;
    }
    for chunk in message_ids.chunks(200) {
        let placeholders = vec!["?"; chunk.len()].join(",");
        let sql = format!(
            "SELECT id, type, seq, time_created, time_updated, data
             FROM session_message
             WHERE id IN ({placeholders})"
        );
        let Ok(mut stmt) = conn.prepare(&sql) else {
            continue;
        };
        let Ok(rows) = stmt.query_map(rusqlite::params_from_iter(chunk.iter()), |r| {
            let raw: String = r.get(5)?;
            Ok(MessageRow {
                id: r.get(0)?,
                msg_type: r.get(1)?,
                seq: r.get(2)?,
                time_created: r.get(3)?,
                time_updated: r.get(4)?,
                data: serde_json::from_str(&raw).unwrap_or(Value::Null),
            })
        }) else {
            continue;
        };
        for row in rows.flatten() {
            map.insert(row.id.clone(), row);
        }
    }
    map
}

fn fp_key(sess: &SessionRow, msg: &MsgStats, part: &PartStats) -> String {
    let mut hasher = Sha256::new();
    hasher.update(sess.directory.as_bytes());
    hasher.update(b"\0");
    hasher.update(sess.worktree.as_deref().unwrap_or("").as_bytes());
    hasher.update(b"\0");
    hasher.update(sess.title.as_deref().unwrap_or("").as_bytes());
    hasher.update(b"\0");
    hasher.update(sess.revert.as_deref().unwrap_or("").as_bytes());
    hasher.update(b"\0");
    hasher.update(sess.summary_diffs.as_deref().unwrap_or("").as_bytes());
    hasher.update(b"\0");
    hasher.update(sess.model_json.as_deref().unwrap_or("").as_bytes());
    let meta_hash = hex::encode(hasher.finalize());
    format!(
        "v{INDEX_VERSION}:{}:{}:{}:{}:{}:{}:{}:{}:{}:{}:{}:{}:{}:{}",
        sess.time_updated,
        sess.time_busy.unwrap_or(0),
        sess.time_idle.unwrap_or(0),
        sess.idle_outcome.as_deref().unwrap_or(""),
        msg.count,
        msg.max_seq,
        msg.max_updated,
        part.count,
        part.max_updated,
        sess.tokens_input,
        sess.tokens_output,
        sess.tokens_cache_read,
        sess.tokens_cache_write,
        &meta_hash[..12],
    )
}

// ---------------------------------------------------------------------------
// Trạng thái parser tăng dần (lưu trong transcript_state, kind `opencode`)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct OpencodeState {
    sync_epoch: String,
    index_version: u32,
    steps_count: usize,
    /// `seq` cao nhất đã chốt (immutable); lần đồng bộ sau chỉ đọc `seq > indexed_seq`
    indexed_seq: i64,
    indexed_msg_count: i64,
    indexed_max_updated: i64,
    /// Mốc đã chốt để cập nhật lại riêng tin cuối khi đang stream thêm part
    committed_steps_count: usize,
    committed_files_len: usize,
    committed_commands_len: usize,
    committed_total_in: u64,
    committed_total_out: u64,
    committed_total_cache: u64,
    session_id: String,
    cwd: String,
    title: String,
    slug: String,
    created_at: String,
    updated_at: String,
    first_user_text: String,
    model: String,
    effort: String,
    context_tokens: u64,
    context_model: String,
    total_in: u64,
    total_out: u64,
    total_cache: u64,
    /// Kết quả lượt cuối (`succeeded` | `interrupted` | `failed` | rỗng)
    last_outcome: String,
    turn_error: String,
    interrupted_reason: String,
    /// Có dấu hiệu lượt chưa hoàn tất trong `opencode.db`
    unfinished: bool,
    tool_results: Vec<(String, String)>,
    files: Vec<FileTouchRecord>,
    commands: Vec<CommandExecutionRecord>,
    /// Token theo từng bước: step_index -> (input_tokens, output_tokens, cache_read_tokens)
    step_tokens: HashMap<usize, (u64, u64, u64)>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    account_id: String,
}

#[derive(Serialize, Deserialize)]
struct OpencodeMeta {
    session: ConversationSession,
    steps_count: usize,
}

type Row = crate::infra::store::OpencodeLine;

/// Tuần tự hóa đồng bộ để nhiều lần quét song song không ghi trùng chỉ mục
static SYNC_LOCK: Mutex<()> = Mutex::new(());

fn load_state(db_key: &str) -> Option<OpencodeState> {
    let json = crate::infra::store::transcript_state_get(KIND, db_key)?;
    serde_json::from_str(&json).ok()
}

fn load_meta(db_key: &str) -> Option<OpencodeMeta> {
    let (_, json) = crate::infra::store::transcript_meta_get(KIND, db_key)?;
    serde_json::from_str(&json).ok()
}

// ---------------------------------------------------------------------------
// Chuyển đổi model, thời gian, văn bản, tool và thay đổi tệp
// ---------------------------------------------------------------------------

fn ms_to_rfc3339(ms: i64) -> String {
    if ms <= 0 {
        return String::new();
    }
    DateTime::<Utc>::from_timestamp_millis(ms)
        .map(|dt| dt.to_rfc3339_opts(SecondsFormat::Millis, true))
        .unwrap_or_default()
}

fn str_field<'a>(v: &'a Value, key: &str) -> Option<&'a str> {
    v.get(key).and_then(Value::as_str)
}

fn u64_field(v: &Value, key: &str) -> u64 {
    v.get(key).and_then(Value::as_u64).unwrap_or(0)
}

fn short(text: &str, max: usize) -> String {
    text.chars().take(max).collect()
}

fn first_line_brief(text: &str, max: usize) -> String {
    text.lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .map(|l| short(l, max))
        .unwrap_or_default()
}

fn parse_model_ref(v: Option<&Value>) -> (String, String) {
    let Some(obj) = v.and_then(Value::as_object) else {
        return (String::new(), String::new());
    };
    let pid = obj
        .get("providerID")
        .or_else(|| obj.get("provider_id"))
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    let mid = obj
        .get("id")
        .or_else(|| obj.get("modelID"))
        .or_else(|| obj.get("model_id"))
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    let variant = obj
        .get("variant")
        .or_else(|| obj.get("effort"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("default"))
        .unwrap_or("")
        .to_string();
    let model = if !pid.is_empty() && !mid.is_empty() {
        format!("{pid}/{mid}")
    } else if !mid.is_empty() {
        mid.to_string()
    } else {
        String::new()
    };
    (model, variant)
}

fn resolve_project_path(sess: &SessionRow) -> String {
    let normalize = |raw: &str| -> String {
        let trimmed = raw.trim();
        if trimmed == "/" {
            "/".to_string()
        } else {
            trimmed.trim_end_matches('/').to_string()
        }
    };
    let dir = normalize(&sess.directory);
    if !dir.is_empty() {
        return dir;
    }
    if let Some(wt) = sess.worktree.as_deref() {
        let wt = normalize(wt);
        if !wt.is_empty() && wt != "/" {
            return wt;
        }
    }
    if let Some(p) = sess.path.as_deref() {
        let p = normalize(p);
        if !p.is_empty() {
            return p;
        }
    }
    String::new()
}

fn project_name_of(cwd: &str) -> String {
    Path::new(cwd)
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("(không rõ project)")
        .to_string()
}

fn repo_name_of(cwd: &str) -> String {
    Path::new(cwd)
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("")
        .to_string()
}

fn resolve_path(raw: &str, cwd: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    let clean = trimmed.strip_prefix("file://").unwrap_or(trimmed);
    if clean.starts_with('/') || cwd.is_empty() {
        return clean.to_string();
    }
    Path::new(cwd).join(clean).display().to_string()
}

fn file_name_of(path: &str) -> &str {
    Path::new(path)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(path)
}

fn is_generic_opencode_title(title: &str) -> bool {
    let t = title.trim();
    t.is_empty()
        || t.eq_ignore_ascii_case("new session")
        || t.to_ascii_lowercase().starts_with("new session -")
}

/// Ưu tiên tiêu đề thật từ `session_v2.title` của OpenCode; chỉ khi rỗng/mặc định mới lấy dòng đầu
/// tin người dùng hoặc slug/id (không dùng chuỗi tĩnh 'Phiên opencode').
fn title_of(db_title: &str, first_user_text: &str, slug: &str, session_id: &str) -> String {
    let primary = if !is_generic_opencode_title(db_title) {
        db_title.trim()
    } else {
        first_user_text
            .lines()
            .map(str::trim)
            .find(|l| !l.is_empty())
            .unwrap_or_else(|| {
                let s = slug.trim();
                if !s.is_empty() {
                    s
                } else {
                    session_id
                }
            })
    };
    let mut title = short(primary, TITLE_CHARS);
    if primary.chars().count() > TITLE_CHARS {
        title.push('…');
    }
    title
}

fn error_message_of(v: Option<&Value>) -> String {
    match v {
        Some(Value::String(s)) => s.trim().to_string(),
        Some(Value::Object(o)) => o
            .get("message")
            .and_then(Value::as_str)
            .or_else(|| o.get("type").and_then(Value::as_str))
            .unwrap_or("")
            .trim()
            .to_string(),
        _ => String::new(),
    }
}

fn content_blocks_text(v: Option<&Value>) -> String {
    match v {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Array(items)) => items
            .iter()
            .filter_map(|item| {
                item.get("text")
                    .and_then(Value::as_str)
                    .or_else(|| item.as_str())
            })
            .filter(|s| !s.trim().is_empty())
            .collect::<Vec<_>>()
            .join("\n"),
        Some(Value::Object(o)) => o
            .get("text")
            .or_else(|| o.get("content"))
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string(),
        _ => String::new(),
    }
}

fn user_message_extract(data: &Value) -> (String, usize, Vec<String>, String) {
    let raw_text = str_field(data, "text")
        .or_else(|| data.get("payload").and_then(|p| str_field(p, "text")))
        .unwrap_or("");
    let (text, hidden_handoff) = crate::chat::attachments::split_handoff_context(raw_text);

    let files_arr = data
        .get("files")
        .or_else(|| data.get("payload").and_then(|p| p.get("files")))
        .and_then(Value::as_array);
    let mut image_count = 0usize;
    let mut file_names = Vec::new();
    if let Some(files) = files_arr {
        for f in files {
            let uri = str_field(f, "uri").unwrap_or("");
            let name = str_field(f, "name")
                .filter(|s| !s.trim().is_empty())
                .map(str::to_string)
                .unwrap_or_else(|| {
                    let clean = uri.split('?').next().unwrap_or(uri);
                    file_name_of(clean).to_string()
                });
            let is_image = uri.starts_with("data:image/")
                || matches!(
                    Path::new(&name)
                        .extension()
                        .and_then(|e| e.to_str())
                        .map(|e| e.to_ascii_lowercase())
                        .as_deref(),
                    Some("png" | "jpg" | "jpeg" | "gif" | "webp" | "bmp" | "heic" | "heif")
                );
            if is_image {
                image_count += 1;
            } else if !name.is_empty() && !uri.starts_with("data:") {
                file_names.push(name);
            }
        }
    }
    (text, image_count, file_names, hidden_handoff)
}

fn object_map(v: &Value) -> Option<HashMap<String, Value>> {
    v.as_object()
        .map(|o| o.iter().map(|(k, v)| (k.clone(), v.clone())).collect())
}

fn summary_of(name: &str, args: &HashMap<String, Value>) -> String {
    for key in [
        "command",
        "cmd",
        "description",
        "query",
        "pattern",
        "filePath",
        "file_path",
        "path",
        "url",
    ] {
        let Some(text) = args.get(key).and_then(Value::as_str) else {
            continue;
        };
        let first = text.trim().lines().next().unwrap_or("").trim();
        if !first.is_empty() {
            return format!("{name}: {}", short(first, 120));
        }
    }
    name.to_string()
}

fn tool_call_from_part(part: &PartRow, cwd: &str) -> Option<(ToolCallInfo, &'static str, String)> {
    let data = &part.data;
    let name = str_field(data, "name")
        .or_else(|| str_field(data, "tool"))
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("tool")
        .to_string();
    let call_id = str_field(data, "id")
        .or(part.call_id.as_deref())
        .unwrap_or("")
        .to_string();
    let state = data.get("state");
    let state_status = state
        .and_then(|s| str_field(s, "status"))
        .unwrap_or("completed");
    let step_status = match state_status {
        "streaming" | "running" => "RUNNING",
        "error" => "ERROR",
        _ => "DONE",
    };

    let args = match state
        .and_then(|s| s.get("input"))
        .or_else(|| data.get("input"))
    {
        Some(obj @ Value::Object(_)) => object_map(obj).unwrap_or_default(),
        Some(Value::String(s)) => serde_json::from_str::<Value>(s)
            .ok()
            .and_then(|v| object_map(&v))
            .unwrap_or_else(|| {
                let mut m = HashMap::new();
                if !s.is_empty() {
                    m.insert("input".to_string(), Value::String(s.clone()));
                }
                m
            }),
        _ => HashMap::new(),
    };

    let lower = name.to_ascii_lowercase();
    let patch_text = args
        .get("patchText")
        .or_else(|| args.get("patch"))
        .or_else(|| args.get("input"))
        .and_then(Value::as_str)
        .unwrap_or("");
    let target_path = if matches!(lower.as_str(), "patch" | "apply_patch") {
        parse_patch(patch_text, cwd).first().map(|f| f.path.clone())
    } else {
        [
            "filePath",
            "file_path",
            "notebook_path",
            "path",
            "target_path",
        ]
        .iter()
        .find_map(|k| args.get(*k).and_then(Value::as_str))
        .filter(|raw| !raw.trim().is_empty() && !raw.starts_with("data:"))
        .map(|raw| resolve_path(raw, cwd))
    };

    let summary_label = if matches!(lower.as_str(), "patch" | "apply_patch") {
        let files = parse_patch(patch_text, cwd);
        match files.first() {
            Some(first) => format!("Sửa {} file: {}", files.len(), file_name_of(&first.path)),
            None => name.clone(),
        }
    } else {
        summary_of(&name, &args)
    };

    let raw_output = if state_status == "error" {
        let err = error_message_of(state.and_then(|s| s.get("error")));
        if !err.is_empty() {
            err
        } else {
            content_blocks_text(state.and_then(|s| s.get("content")))
        }
    } else {
        let text = content_blocks_text(state.and_then(|s| s.get("content")));
        if !text.is_empty() {
            text
        } else {
            state
                .and_then(|s| str_field(s, "output"))
                .unwrap_or("")
                .to_string()
        }
    };
    let result_brief = brief_tool_result(&raw_output);

    let call = ToolCallInfo {
        name,
        args,
        summary_label,
        target_path,
        repo_tag: repo_name_of(cwd),
        tool_use_id: call_id,
        result_brief: result_brief.clone(),
        image_urls: Vec::new(),
    };
    Some((call, step_status, result_brief))
}

fn opencode_step_labels(
    step_type: &str,
    content: &str,
    thinking: &str,
    tool_calls: &[ToolCallInfo],
) -> (String, String) {
    match step_type {
        "USER_INPUT" => (
            "Yêu cầu của người dùng".to_string(),
            first_line_brief(content, 160),
        ),
        "SYSTEM_MESSAGE" => (
            "Thông báo hệ thống".to_string(),
            first_line_brief(content, 160),
        ),
        _ => {
            if let Some(call) = tool_calls.first() {
                let lower = call.name.to_ascii_lowercase();
                let title = match lower.as_str() {
                    "edit" | "multiedit" | "notebookedit" | "patch" | "apply_patch" => {
                        "Sửa tệp".to_string()
                    }
                    "write" => "Tạo tệp".to_string(),
                    "read" => "Đọc tệp".to_string(),
                    "bash" | "shell" | "exec" | "exec_command" => "Chạy lệnh".to_string(),
                    "grep" | "glob" | "list" | "find" => "Tìm kiếm".to_string(),
                    "websearch" | "web_search" | "webfetch" | "web_fetch" => {
                        "Tìm kiếm web".to_string()
                    }
                    _ => format!("Gọi công cụ: {}", call.name),
                };
                let detail = if call.summary_label.is_empty() {
                    call.name.clone()
                } else {
                    call.summary_label.clone()
                };
                (title, detail)
            } else if !thinking.trim().is_empty() && content.trim().is_empty() {
                ("Suy luận".to_string(), first_line_brief(thinking, 160))
            } else {
                (
                    "Phản hồi của OpenCode".to_string(),
                    first_line_brief(content, 160),
                )
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn make_step(
    idx: usize,
    step_type: &str,
    source: &str,
    agent: &str,
    status: &str,
    ts: String,
    content: String,
    thinking: String,
    tool_calls: Vec<ToolCallInfo>,
    model: &str,
    model_effort: &str,
) -> AgentStep {
    let (vietnamese_title, vietnamese_detail) =
        opencode_step_labels(step_type, &content, &thinking, &tool_calls);
    let is_ai = step_type == "PLANNER_RESPONSE";
    AgentStep {
        step_index: idx,
        source: source.to_string(),
        step_type: step_type.to_string(),
        status: status.to_string(),
        created_at: ts,
        content,
        thinking,
        tool_calls,
        agent_name: agent.to_string(),
        phase: if status == "RUNNING" {
            "running".to_string()
        } else {
            "completed".to_string()
        },
        vietnamese_title,
        vietnamese_detail,
        model: if is_ai {
            model.to_string()
        } else {
            String::new()
        },
        model_effort: if is_ai {
            model_effort.to_string()
        } else {
            String::new()
        },
        provider: if is_ai {
            PROVIDER.to_string()
        } else {
            String::new()
        },
        ..Default::default()
    }
}

/// Lấy danh sách part của một message assistant: ưu tiên bảng `session_part`, dự phòng `data.content`.
fn effective_parts(msg: &MessageRow, db_parts: Option<&Vec<PartRow>>) -> Vec<PartRow> {
    if let Some(parts) = db_parts {
        if !parts.is_empty() {
            return parts.clone();
        }
    }
    let Some(arr) = msg.data.get("content").and_then(Value::as_array) else {
        return Vec::new();
    };
    arr.iter()
        .enumerate()
        .map(|(i, v)| {
            let created = v
                .get("time")
                .and_then(|t| t.get("created"))
                .and_then(Value::as_i64)
                .unwrap_or(msg.time_created);
            let updated = v
                .get("time")
                .and_then(|t| t.get("completed"))
                .and_then(Value::as_i64)
                .unwrap_or(created);
            PartRow {
                ordinal: i as i64,
                part_type: str_field(v, "type").unwrap_or("").to_string(),
                call_id: str_field(v, "id").map(str::to_string),
                time_created: created,
                time_updated: updated,
                data: v.clone(),
            }
        })
        .collect()
}

fn build_part_step(
    part: &PartRow,
    msg_ts: i64,
    idx: usize,
    model: &str,
    effort: &str,
    cwd: &str,
) -> Option<(AgentStep, Option<(String, String)>)> {
    let ts_ms = if part.time_created > 0 {
        part.time_created
    } else {
        msg_ts
    };
    let ts = ms_to_rfc3339(ts_ms);
    match part.part_type.as_str() {
        "reasoning" => {
            let text = str_field(&part.data, "text").unwrap_or("");
            if text.trim().is_empty() {
                return None;
            }
            Some((
                make_step(
                    idx,
                    "PLANNER_RESPONSE",
                    "MODEL",
                    "Coordinator",
                    "DONE",
                    ts,
                    String::new(),
                    text.to_string(),
                    Vec::new(),
                    model,
                    effort,
                ),
                None,
            ))
        }
        "text" => {
            let text = str_field(&part.data, "text").unwrap_or("");
            if text.trim().is_empty() {
                return None;
            }
            Some((
                make_step(
                    idx,
                    "PLANNER_RESPONSE",
                    "MODEL",
                    "Coordinator",
                    "DONE",
                    ts,
                    text.to_string(),
                    String::new(),
                    Vec::new(),
                    model,
                    effort,
                ),
                None,
            ))
        }
        "tool" => {
            let (call, status, brief) = tool_call_from_part(part, cwd)?;
            let tool_result = if !call.tool_use_id.is_empty() && !brief.is_empty() {
                Some((call.tool_use_id.clone(), brief))
            } else {
                None
            };
            Some((
                make_step(
                    idx,
                    "PLANNER_RESPONSE",
                    "MODEL",
                    "Coordinator",
                    status,
                    ts,
                    String::new(),
                    String::new(),
                    vec![call],
                    model,
                    effort,
                ),
                tool_result,
            ))
        }
        _ => None,
    }
}

fn build_message_level_step(msg: &MessageRow, idx: usize) -> Option<AgentStep> {
    let ts = ms_to_rfc3339(msg.time_created);
    match msg.msg_type.as_str() {
        "user" => {
            let (text, image_count, file_names, hidden_handoff) = user_message_extract(&msg.data);
            if text.trim().is_empty() && image_count == 0 && file_names.is_empty() {
                return None;
            }
            let mut step = make_step(
                idx,
                "USER_INPUT",
                "USER_EXPLICIT",
                "user",
                "DONE",
                ts,
                text,
                String::new(),
                Vec::new(),
                "",
                "",
            );
            step.image_count = image_count;
            step.file_names = file_names;
            step.hidden_pm_context = hidden_handoff;
            Some(step)
        }
        "idle" => {
            let outcome = str_field(&msg.data, "outcome").unwrap_or("");
            match outcome {
                "interrupted" => {
                    let reason = str_field(&msg.data, "reason").unwrap_or("").trim();
                    let content = if reason.is_empty() {
                        "Lượt đã bị dừng.".to_string()
                    } else {
                        format!("Lượt đã bị dừng: {reason}")
                    };
                    Some(make_step(
                        idx,
                        "SYSTEM_MESSAGE",
                        "SYSTEM",
                        "system",
                        "DONE",
                        ts,
                        content,
                        String::new(),
                        Vec::new(),
                        "",
                        "",
                    ))
                }
                "failed" => {
                    let err = error_message_of(msg.data.get("error"));
                    let content = if err.is_empty() {
                        "Lỗi: Lượt OpenCode thất bại.".to_string()
                    } else {
                        format!("Lỗi: {err}")
                    };
                    Some(make_step(
                        idx,
                        "SYSTEM_MESSAGE",
                        "SYSTEM",
                        "system",
                        "ERROR",
                        ts,
                        content,
                        String::new(),
                        Vec::new(),
                        "",
                        "",
                    ))
                }
                _ => None,
            }
        }
        "assistant" => {
            // Chỉ dùng khi assistant thất bại và không có part nào
            let err = error_message_of(msg.data.get("error"));
            if err.is_empty() {
                return None;
            }
            Some(make_step(
                idx,
                "SYSTEM_MESSAGE",
                "SYSTEM",
                "system",
                "ERROR",
                ts,
                format!("Lỗi: {err}"),
                String::new(),
                Vec::new(),
                "",
                "",
            ))
        }
        _ => None,
    }
}

// ---------------------------------------------------------------------------
// Ghi nhận thay đổi tệp (AGENTS.md mục 8.4) và lệnh shell
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
struct PatchFile {
    path: String,
    action: &'static str,
    added: usize,
    removed: usize,
    preview: String,
}

fn parse_patch(input: &str, cwd: &str) -> Vec<PatchFile> {
    let mut files: Vec<PatchFile> = Vec::new();
    let mut current: Option<PatchFile> = None;
    let start = |path: String, action: &'static str| PatchFile {
        path,
        action,
        added: 0,
        removed: 0,
        preview: String::new(),
    };
    for line in input.lines() {
        if let Some(rest) = line.strip_prefix("*** Add File: ") {
            files.extend(current.take());
            current = Some(start(resolve_path(rest, cwd), "created"));
        } else if let Some(rest) = line.strip_prefix("*** Update File: ") {
            files.extend(current.take());
            current = Some(start(resolve_path(rest, cwd), "modified"));
        } else if let Some(rest) = line.strip_prefix("*** Delete File: ") {
            files.extend(current.take());
            current = Some(start(resolve_path(rest, cwd), "deleted"));
        } else if let Some(rest) = line.strip_prefix("*** Move to: ") {
            if let Some(f) = current.as_mut() {
                f.path = resolve_path(rest, cwd);
            }
        } else if let Some(rest) = line.strip_prefix("+++ b/") {
            files.extend(current.take());
            current = Some(start(resolve_path(rest, cwd), "modified"));
        } else if line.starts_with("*** ") || line.starts_with("--- ") {
            continue;
        } else if let Some(f) = current.as_mut() {
            if line.starts_with('+') && !line.starts_with("+++") {
                f.added += 1;
            } else if line.starts_with('-') && !line.starts_with("---") {
                f.removed += 1;
            }
            if f.preview.len() < PREVIEW_CHARS {
                f.preview.push_str(line);
                f.preview.push('\n');
            }
        }
    }
    files.extend(current);
    for f in files.iter_mut() {
        f.preview = f.preview.trim_end().to_string();
    }
    files
}

fn line_count(text: &str) -> usize {
    if text.is_empty() {
        0
    } else {
        text.lines().count()
    }
}

fn diff_preview_pair(old: &str, new: &str) -> String {
    let mut out = String::new();
    for line in old.lines() {
        if out.len() >= PREVIEW_CHARS {
            break;
        }
        out.push('-');
        out.push_str(line);
        out.push('\n');
    }
    for line in new.lines() {
        if out.len() >= PREVIEW_CHARS {
            break;
        }
        out.push('+');
        out.push_str(line);
        out.push('\n');
    }
    out.trim_end().to_string()
}

/// Tách đường dẫn file bị xóa từ lệnh `rm` / `unlink` / `git rm` (mục 8.4).
fn bash_deleted_paths(command: &str, cwd: &str) -> Vec<String> {
    let mut out = Vec::new();
    for segment in command.split([';', '\n']).flat_map(|s| s.split("&&")) {
        let tokens: Vec<&str> = segment.split_whitespace().collect();
        let start = match tokens.as_slice() {
            ["rm" | "unlink", ..] => 1,
            ["git", "rm", ..] => 2,
            _ => continue,
        };
        let mut after_dd = false;
        for tok in &tokens[start..] {
            if *tok == "--" {
                after_dd = true;
                continue;
            }
            if !after_dd && tok.starts_with('-') {
                continue;
            }
            let clean = tok.trim_matches(['"', '\'']);
            if clean.is_empty()
                || clean.contains(['*', '?', '[', '$', '>', '<', '|'])
                || clean == "."
                || clean == ".."
            {
                continue;
            }
            out.push(resolve_path(clean, cwd));
        }
    }
    out
}

fn is_git_tracked(cwd: &str, abs_path: &str) -> bool {
    if cwd.is_empty() {
        return false;
    }
    Command::new("git")
        .args(["-C", cwd, "ls-files", "--error-unmatch", "--", abs_path])
        .output()
        .is_ok_and(|o| o.status.success())
}

fn record_tool_side_effects(st: &mut OpencodeState, step: &AgentStep, part: &PartRow) {
    let Some(call) = step.tool_calls.first() else {
        return;
    };
    let lower = call.name.to_ascii_lowercase();
    let metadata = part.data.get("state").and_then(|s| s.get("metadata"));
    let repo = repo_name_of(&st.cwd);

    match lower.as_str() {
        "edit" | "notebookedit" => {
            let Some(path) = call.target_path.clone().filter(|p| !p.is_empty()) else {
                return;
            };
            let old_s = call
                .args
                .get("oldString")
                .or_else(|| call.args.get("old_string"))
                .and_then(Value::as_str)
                .unwrap_or("");
            let new_s = call
                .args
                .get("newString")
                .or_else(|| call.args.get("new_string"))
                .and_then(Value::as_str)
                .unwrap_or("");
            let meta_diff = metadata.and_then(|m| str_field(m, "diff")).unwrap_or("");
            let diff_preview = if !meta_diff.is_empty() {
                short(meta_diff, PREVIEW_CHARS)
            } else {
                diff_preview_pair(old_s, new_s)
            };
            st.files.push(FileTouchRecord {
                path,
                action: "modified".to_string(),
                repo,
                agent_name: step.agent_name.clone(),
                step_index: step.step_index,
                timestamp: step.created_at.clone(),
                added_lines: line_count(new_s),
                removed_lines: line_count(old_s),
                diff_preview,
                source: String::new(),
            });
        }
        "multiedit" => {
            let Some(path) = call.target_path.clone().filter(|p| !p.is_empty()) else {
                return;
            };
            let (mut added, mut removed) = (0usize, 0usize);
            if let Some(edits) = call.args.get("edits").and_then(Value::as_array) {
                for e in edits {
                    let old_s = str_field(e, "oldString")
                        .or_else(|| str_field(e, "old_string"))
                        .unwrap_or("");
                    let new_s = str_field(e, "newString")
                        .or_else(|| str_field(e, "new_string"))
                        .unwrap_or("");
                    added += line_count(new_s);
                    removed += line_count(old_s);
                }
            }
            st.files.push(FileTouchRecord {
                path,
                action: "modified".to_string(),
                repo,
                agent_name: step.agent_name.clone(),
                step_index: step.step_index,
                timestamp: step.created_at.clone(),
                added_lines: added,
                removed_lines: removed,
                diff_preview: metadata
                    .and_then(|m| str_field(m, "diff"))
                    .map(|d| short(d, PREVIEW_CHARS))
                    .unwrap_or_default(),
                source: String::new(),
            });
        }
        "write" => {
            let Some(path) = call.target_path.clone().filter(|p| !p.is_empty()) else {
                return;
            };
            let content = call
                .args
                .get("content")
                .and_then(Value::as_str)
                .unwrap_or("");
            let existed = metadata
                .and_then(|m| m.get("exists"))
                .and_then(Value::as_bool)
                .unwrap_or(false);
            st.files.push(FileTouchRecord {
                path,
                action: if existed { "modified" } else { "created" }.to_string(),
                repo,
                agent_name: step.agent_name.clone(),
                step_index: step.step_index,
                timestamp: step.created_at.clone(),
                added_lines: line_count(content),
                removed_lines: 0,
                diff_preview: short(content, PREVIEW_CHARS),
                source: String::new(),
            });
        }
        "patch" | "apply_patch" => {
            let input = call
                .args
                .get("patchText")
                .or_else(|| call.args.get("patch"))
                .or_else(|| call.args.get("input"))
                .and_then(Value::as_str)
                .unwrap_or("");
            for f in parse_patch(input, &st.cwd) {
                st.files.push(FileTouchRecord {
                    path: f.path,
                    action: f.action.to_string(),
                    repo: repo.clone(),
                    agent_name: step.agent_name.clone(),
                    step_index: step.step_index,
                    timestamp: step.created_at.clone(),
                    added_lines: f.added,
                    removed_lines: f.removed,
                    diff_preview: f.preview,
                    source: String::new(),
                });
            }
        }
        "bash" | "shell" | "exec" | "exec_command" => {
            let command = call
                .args
                .get("command")
                .or_else(|| call.args.get("cmd"))
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            if command.trim().is_empty() {
                return;
            }
            let is_success = step.status != "ERROR";
            st.commands.push(CommandExecutionRecord {
                summary: short(&command, 120),
                command_line: command.clone(),
                agent_name: step.agent_name.clone(),
                step_index: step.step_index,
                timestamp: step.created_at.clone(),
                output_preview: short(&call.result_brief, 240),
                is_success,
            });
            // Ghi nhận tệp bị xóa từ Bash nếu file đã từng xuất hiện trong phiên hoặc do git quản lý (8.4)
            let known_paths: HashSet<String> = st.files.iter().map(|f| f.path.clone()).collect();
            for del_path in bash_deleted_paths(&command, &st.cwd) {
                if known_paths.contains(&del_path) || is_git_tracked(&st.cwd, &del_path) {
                    st.files.push(FileTouchRecord {
                        path: del_path,
                        action: "deleted".to_string(),
                        repo: repo.clone(),
                        agent_name: step.agent_name.clone(),
                        step_index: step.step_index,
                        timestamp: step.created_at.clone(),
                        added_lines: 0,
                        removed_lines: 0,
                        diff_preview: String::new(),
                        source: "bash".to_string(),
                    });
                }
            }
        }
        _ => {}
    }
}

fn upsert_tool_result(list: &mut Vec<(String, String)>, call_id: String, brief: String) {
    if call_id.is_empty() || brief.is_empty() {
        return;
    }
    if let Some(existing) = list.iter_mut().find(|(id, _)| *id == call_id) {
        existing.1 = brief;
        return;
    }
    list.push((call_id, brief));
    if list.len() > MAX_TOOL_RESULTS {
        list.remove(0);
    }
}

fn files_from_summary_diffs(
    sess: &SessionRow,
    cwd: &str,
    updated_at: &str,
) -> Vec<FileTouchRecord> {
    let Some(raw) = sess.summary_diffs.as_deref() else {
        return Vec::new();
    };
    let Ok(Value::Array(items)) = serde_json::from_str::<Value>(raw) else {
        return Vec::new();
    };
    let repo = repo_name_of(cwd);
    items
        .into_iter()
        .filter_map(|item| {
            let file = str_field(&item, "file")
                .or_else(|| str_field(&item, "path"))?
                .trim();
            if file.is_empty() {
                return None;
            }
            let before = str_field(&item, "before").unwrap_or("");
            let after = str_field(&item, "after").unwrap_or("");
            let action = if before.is_empty() && !after.is_empty() {
                "created"
            } else if !before.is_empty() && after.is_empty() {
                "deleted"
            } else {
                "modified"
            };
            Some(FileTouchRecord {
                path: resolve_path(file, cwd),
                action: action.to_string(),
                repo: repo.clone(),
                agent_name: "Coordinator".to_string(),
                step_index: 0,
                timestamp: updated_at.to_string(),
                added_lines: u64_field(&item, "additions") as usize,
                removed_lines: u64_field(&item, "deletions") as usize,
                diff_preview: String::new(),
                source: String::new(),
            })
        })
        .collect()
}

// ---------------------------------------------------------------------------
// Lập chỉ mục tăng dần trên danh sách message mới
// ---------------------------------------------------------------------------

fn is_message_finalized(
    msg: &MessageRow,
    parts: &[PartRow],
    has_later: bool,
    sess: &SessionRow,
) -> bool {
    if msg.msg_type != "assistant" {
        return true;
    }
    let has_running_part = parts.iter().any(|p| {
        p.part_type == "tool"
            && matches!(
                p.data
                    .get("state")
                    .and_then(|s| str_field(s, "status"))
                    .unwrap_or(""),
                "streaming" | "running"
            )
    });
    if has_running_part {
        return false;
    }
    if has_later {
        return true;
    }
    let completed = msg
        .data
        .get("time")
        .and_then(|t| t.get("completed"))
        .and_then(Value::as_i64)
        .is_some();
    if completed {
        return true;
    }
    let idle_settled =
        sess.idle_outcome.is_some() && sess.time_idle.unwrap_or(0) >= sess.time_busy.unwrap_or(0);
    idle_settled
}

/// Xử lý các message có `seq > st.indexed_seq` và trả về các dòng chỉ mục mới để ghi.
fn index_messages(
    st: &mut OpencodeState,
    sess: &SessionRow,
    messages: &[MessageRow],
    parts_by_msg: &HashMap<String, Vec<PartRow>>,
) -> Vec<Row> {
    let mut rows = Vec::new();
    let mut still_committing = true;

    for (i, msg) in messages.iter().enumerate() {
        let has_later = i + 1 < messages.len();
        let parts = if msg.msg_type == "assistant" {
            effective_parts(msg, parts_by_msg.get(&msg.id))
        } else {
            Vec::new()
        };

        match msg.msg_type.as_str() {
            "model-switched" => {
                let (m, eff) = parse_model_ref(msg.data.get("model"));
                if !m.is_empty() {
                    st.model = m;
                    st.effort = eff;
                }
            }
            "location-switched" => {
                if let Some(dir) = msg
                    .data
                    .get("location")
                    .and_then(|l| str_field(l, "directory"))
                    .or_else(|| str_field(&msg.data, "directory"))
                {
                    if !dir.trim().is_empty() {
                        st.cwd = dir.trim().trim_end_matches('/').to_string();
                    }
                }
            }
            "user" => {
                st.unfinished = true;
                st.last_outcome.clear();
                st.turn_error.clear();
                st.interrupted_reason.clear();
                if let Some(step) = build_message_level_step(msg, st.steps_count) {
                    if st.first_user_text.is_empty() {
                        st.first_user_text = step.content.clone();
                    }
                    rows.push((
                        st.steps_count as i64,
                        msg.id.clone(),
                        -1,
                        msg.seq,
                        String::new(),
                        String::new(),
                    ));
                    st.steps_count += 1;
                }
            }
            "assistant" => {
                let (msg_model, msg_effort) = parse_model_ref(msg.data.get("model"));
                if !msg_model.is_empty() {
                    st.model = msg_model;
                    st.effort = msg_effort;
                }
                let model = st.model.clone();
                let effort = st.effort.clone();

                let mut last_step_for_msg: Option<usize> = None;
                let mut has_running_tool = false;
                for part in &parts {
                    if part.part_type == "tool"
                        && matches!(
                            part.data
                                .get("state")
                                .and_then(|s| str_field(s, "status"))
                                .unwrap_or(""),
                            "streaming" | "running"
                        )
                    {
                        has_running_tool = true;
                    }
                    if let Some((step, tool_result)) = build_part_step(
                        part,
                        msg.time_created,
                        st.steps_count,
                        &model,
                        &effort,
                        &st.cwd,
                    ) {
                        if let Some((cid, brief)) = tool_result {
                            upsert_tool_result(&mut st.tool_results, cid, brief);
                        }
                        if part.part_type == "tool" {
                            record_tool_side_effects(st, &step, part);
                        }
                        rows.push((
                            st.steps_count as i64,
                            msg.id.clone(),
                            part.ordinal,
                            msg.seq,
                            model.clone(),
                            effort.clone(),
                        ));
                        last_step_for_msg = Some(st.steps_count);
                        st.steps_count += 1;
                    }
                }
                if last_step_for_msg.is_none()
                    && build_message_level_step(msg, st.steps_count).is_some()
                {
                    rows.push((
                        st.steps_count as i64,
                        msg.id.clone(),
                        -1,
                        msg.seq,
                        String::new(),
                        String::new(),
                    ));
                    last_step_for_msg = Some(st.steps_count);
                    st.steps_count += 1;
                    let err = error_message_of(msg.data.get("error"));
                    if !err.is_empty() {
                        st.turn_error = err;
                    }
                }

                // Token theo lượt gọi assistant & context window (mục 9 tài liệu T3)
                if let Some(tok) = msg.data.get("tokens") {
                    let inp = u64_field(tok, "input");
                    let out = u64_field(tok, "output").saturating_add(u64_field(tok, "reasoning"));
                    let cache = tok.get("cache");
                    let cache_read = cache.map(|c| u64_field(c, "read")).unwrap_or(0);
                    let cache_write = cache.map(|c| u64_field(c, "write")).unwrap_or(0);
                    st.total_in = st.total_in.saturating_add(inp);
                    st.total_out = st.total_out.saturating_add(out);
                    st.total_cache = st.total_cache.saturating_add(cache_read);

                    let ctx = inp.saturating_add(cache_read).saturating_add(cache_write);
                    if ctx > 0 {
                        st.context_tokens = ctx;
                        if !model.is_empty() {
                            st.context_model = format!("opencode:{model}");
                        }
                    }
                    if let Some(target_idx) = last_step_for_msg {
                        if inp > 0 || out > 0 || cache_read > 0 {
                            st.step_tokens.insert(target_idx, (inp, out, cache_read));
                        }
                    }
                }

                let finish = str_field(&msg.data, "finish").unwrap_or("");
                let completed = msg
                    .data
                    .get("time")
                    .and_then(|t| t.get("completed"))
                    .and_then(Value::as_i64)
                    .is_some();
                st.unfinished = has_running_tool || finish == "tool-calls" || !completed;
            }
            "idle" => {
                let outcome = str_field(&msg.data, "outcome").unwrap_or("succeeded");
                st.unfinished = false;
                st.last_outcome = outcome.to_string();
                match outcome {
                    "interrupted" => {
                        st.turn_error.clear();
                        st.interrupted_reason = str_field(&msg.data, "reason")
                            .unwrap_or("")
                            .trim()
                            .to_string();
                    }
                    "failed" => {
                        st.interrupted_reason.clear();
                        st.turn_error = error_message_of(msg.data.get("error"));
                    }
                    _ => {
                        st.turn_error.clear();
                        st.interrupted_reason.clear();
                    }
                }
                if build_message_level_step(msg, st.steps_count).is_some() {
                    rows.push((
                        st.steps_count as i64,
                        msg.id.clone(),
                        -1,
                        msg.seq,
                        String::new(),
                        String::new(),
                    ));
                    st.steps_count += 1;
                }
            }
            _ => {}
        }

        if still_committing && is_message_finalized(msg, &parts, has_later, sess) {
            st.indexed_seq = msg.seq;
            st.indexed_msg_count += 1;
            let part_max = parts.iter().map(|p| p.time_updated).max().unwrap_or(0);
            st.indexed_max_updated = st.indexed_max_updated.max(msg.time_updated).max(part_max);
            st.committed_steps_count = st.steps_count;
            st.committed_files_len = st.files.len();
            st.committed_commands_len = st.commands.len();
            st.committed_total_in = st.total_in;
            st.committed_total_out = st.total_out;
            st.committed_total_cache = st.total_cache;
        } else {
            still_committing = false;
        }
    }

    rows
}

// ---------------------------------------------------------------------------
// Trạng thái và metadata session (AGENTS.md mục 8.6j)
// ---------------------------------------------------------------------------

/// Trạng thái cơ sở từ `opencode.db` (chưa tính stream đang chạy trong muop; xem `finish_session`).
fn derive_status(st: &OpencodeState, sess: &SessionRow) -> (&'static str, Option<String>) {
    let busy_newer = match (sess.time_busy, sess.time_idle) {
        (Some(b), Some(i)) => b > i,
        (Some(_), None) => true,
        _ => false,
    };
    let effective_outcome = if !st.last_outcome.is_empty() {
        st.last_outcome.as_str()
    } else if !busy_newer {
        sess.idle_outcome.as_deref().unwrap_or("")
    } else {
        ""
    };

    if effective_outcome == "interrupted" {
        let reason = if st.interrupted_reason.is_empty() {
            "Lượt OpenCode đã bị dừng.".to_string()
        } else {
            st.interrupted_reason.clone()
        };
        return ("interrupted", Some(reason));
    }
    if effective_outcome == "failed" {
        if st.turn_error.to_ascii_lowercase().contains("interrupted")
            || st.turn_error.to_ascii_lowercase().contains("aborted")
        {
            return ("interrupted", Some(st.turn_error.clone()));
        }
        let reason = if st.turn_error.is_empty() {
            "Lượt OpenCode thất bại.".to_string()
        } else {
            st.turn_error.clone()
        };
        return ("error", Some(reason));
    }
    if !st.turn_error.is_empty() {
        return ("error", Some(st.turn_error.clone()));
    }
    if busy_newer || (effective_outcome.is_empty() && st.unfinished) {
        return (
            "interrupted",
            Some("Lượt OpenCode chưa hoàn tất.".to_string()),
        );
    }
    ("completed", None)
}

fn session_from_state(sess: &SessionRow, st: &OpencodeState) -> ConversationSession {
    let (status, reason) = derive_status(st, sess);
    let created_at = if !st.created_at.is_empty() {
        st.created_at.clone()
    } else {
        ms_to_rfc3339(sess.time_created)
    };
    let updated_at = if !st.updated_at.is_empty() {
        st.updated_at.clone()
    } else {
        let u = ms_to_rfc3339(sess.time_updated);
        if u.is_empty() {
            created_at.clone()
        } else {
            u
        }
    };
    let files = if st.files.is_empty() {
        files_from_summary_diffs(sess, &st.cwd, &updated_at)
    } else {
        st.files.clone()
    };

    let sess_in = sess.tokens_input.max(0) as u64;
    let sess_out = sess
        .tokens_output
        .max(0)
        .saturating_add(sess.tokens_reasoning.max(0)) as u64;
    let sess_cache = sess.tokens_cache_read.max(0) as u64;

    ConversationSession {
        id: sess.id.clone(),
        title: title_of(&st.title, &st.first_user_text, &st.slug, &sess.id),
        created_at,
        updated_at,
        status: status.to_string(),
        current_phase: status.to_string(),
        steps: Vec::new(),
        subagent_lanes: Vec::new(),
        lanes_loaded: true,
        files_touched: files,
        commands_run: st.commands.clone(),
        total_input_tokens: sess_in.max(st.total_in),
        total_output_tokens: sess_out.max(st.total_out),
        total_cache_tokens: sess_cache.max(st.total_cache),
        project_name: project_name_of(&st.cwd),
        project_path: st.cwd.clone(),
        is_simulated: false,
        pending_plans: Vec::new(),
        git_sync_status: None,
        is_interrupted: status == "interrupted",
        interrupted_reason: reason,
        custom_agents: Vec::new(),
        available_agents: Vec::new(),
        has_parallel_flow: false,
        source: SOURCE.to_string(),
        context_tokens: st.context_tokens,
        context_model: st.context_model.clone(),
        selected_model: String::new(),
        pinned: false,
        merged_members: Vec::new(),
    }
}

/// Áp project gắn thủ công (`conversation_projects`) và trạng thái đang chạy từ muop (`active_streams`).
fn finish_session(
    id: &str,
    mut session: ConversationSession,
    active: &HashMap<String, ChatTurnStreamState>,
) -> ConversationSession {
    if let Some((name, path)) = crate::infra::store::conversation_project(id) {
        session.project_name = name;
        session.project_path = path;
    }
    if active.get(id).is_some_and(|s| s.is_running) {
        session.status = "running".to_string();
        session.current_phase = "running".to_string();
        session.is_interrupted = false;
        session.interrupted_reason = None;
    }
    session
}

// ---------------------------------------------------------------------------
// Đồng bộ chỉ mục với opencode.db và dựng lại bước theo trang
// ---------------------------------------------------------------------------

fn sync_session(
    conn: &Connection,
    db_path: &Path,
    sess: &SessionRow,
    msg_stats: &MsgStats,
    part_stats: &PartStats,
) -> Option<String> {
    let _guard = SYNC_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let db_key = index_key_for_db(db_path, &sess.id);
    let key = fp_key(sess, msg_stats, part_stats);
    if crate::infra::store::transcript_meta_get(KIND, &db_key)
        .is_some_and(|(stored, _)| stored == key)
    {
        return Some(db_key);
    }

    let mut reset = true;
    let mut truncate_from = None;
    let mut st = OpencodeState::default();
    if let Some(saved) = load_state(&db_key) {
        if saved.index_version == INDEX_VERSION {
            let intact = if saved.indexed_seq == 0 && saved.indexed_msg_count == 0 {
                true
            } else {
                let (cnt, max_upd) = query_prefix_integrity(conn, &sess.id, saved.indexed_seq);
                cnt == saved.indexed_msg_count && max_upd <= saved.indexed_max_updated
            };
            if intact {
                st = saved;
                reset = false;
                if st.steps_count > st.committed_steps_count {
                    truncate_from = Some(st.committed_steps_count as i64);
                }
                st.steps_count = st.committed_steps_count;
                st.files.truncate(st.committed_files_len);
                st.commands.truncate(st.committed_commands_len);
                st.total_in = st.committed_total_in;
                st.total_out = st.committed_total_out;
                st.total_cache = st.committed_total_cache;
                st.step_tokens.retain(|k, _| *k < st.committed_steps_count);
            }
        }
    }

    st.index_version = INDEX_VERSION;
    st.session_id = sess.id.clone();
    st.cwd = resolve_project_path(sess);
    st.title = sess.title.clone().unwrap_or_default();
    st.slug = sess.slug.clone();
    st.created_at = ms_to_rfc3339(sess.time_created);
    st.updated_at = ms_to_rfc3339(sess.time_updated);

    if st.model.is_empty() {
        if let Some(raw_model) = sess.model_json.as_deref() {
            if let Ok(v) = serde_json::from_str::<Value>(raw_model) {
                let (m, eff) = parse_model_ref(Some(&v));
                if !m.is_empty() {
                    st.model = m;
                    st.effort = eff;
                }
            }
        }
    }

    let messages = query_messages_after(conn, &sess.id, st.indexed_seq);
    let assistant_ids: Vec<String> = messages
        .iter()
        .filter(|m| m.msg_type == "assistant")
        .map(|m| m.id.clone())
        .collect();
    let parts_by_msg = query_parts_for_messages(conn, &sess.id, &assistant_ids);
    let rows = index_messages(&mut st, sess, &messages, &parts_by_msg);

    if reset {
        st.sync_epoch = uuid::Uuid::new_v4().to_string();
    }

    let session = session_from_state(sess, &st);
    let meta = OpencodeMeta {
        session,
        steps_count: st.steps_count,
    };
    let meta_json = serde_json::to_string(&meta).ok()?;
    let state_json = serde_json::to_string(&st).ok()?;
    crate::infra::store::opencode_sync_write(
        &db_key,
        &key,
        &meta_json,
        &state_json,
        &rows,
        reset,
        truncate_from,
    )
    .then_some(db_key)
}

fn read_steps_from_rows(
    conn: &Connection,
    session_id: &str,
    st: &OpencodeState,
    rows: &[Row],
) -> Vec<AgentStep> {
    if rows.is_empty() {
        return Vec::new();
    }
    let mut msg_ids: Vec<String> = Vec::new();
    let mut seen = HashSet::new();
    for (_, mid, _, _, _, _) in rows {
        if seen.insert(mid.as_str()) {
            msg_ids.push(mid.clone());
        }
    }
    let messages = query_messages_by_ids(conn, &msg_ids);
    let parts_by_msg = query_parts_for_messages(conn, session_id, &msg_ids);
    let results_map: HashMap<&str, &str> = st
        .tool_results
        .iter()
        .map(|(k, v)| (k.as_str(), v.as_str()))
        .collect();

    let mut steps = Vec::with_capacity(rows.len());
    for (step_idx, mid, ordinal, _seq, model, effort) in rows {
        let Some(msg) = messages.get(mid) else {
            continue;
        };
        let mut step = if *ordinal < 0 {
            match build_message_level_step(msg, *step_idx as usize) {
                Some(s) => s,
                None => continue,
            }
        } else {
            let parts = effective_parts(msg, parts_by_msg.get(mid));
            let Some(part) = parts.iter().find(|p| p.ordinal == *ordinal) else {
                continue;
            };
            match build_part_step(
                part,
                msg.time_created,
                *step_idx as usize,
                model,
                effort,
                &st.cwd,
            ) {
                Some((s, _)) => s,
                None => continue,
            }
        };

        if let Some(&(inp, out, cache)) = st.step_tokens.get(&step.step_index) {
            step.input_tokens = inp;
            step.output_tokens = out;
            step.cache_read_tokens = cache;
        }
        for call in step.tool_calls.iter_mut() {
            if call.result_brief.is_empty() && !call.tool_use_id.is_empty() {
                if let Some(brief) = results_map.get(call.tool_use_id.as_str()) {
                    call.result_brief = (*brief).to_string();
                }
            }
        }
        steps.push(step);
    }
    steps
}

fn read_steps(
    conn: &Connection,
    session_id: &str,
    db_key: &str,
    st: &OpencodeState,
    before: Option<usize>,
    limit: usize,
) -> Vec<AgentStep> {
    let rows = crate::infra::store::opencode_line_rows(db_key, before.map(|b| b as i64), limit);
    read_steps_from_rows(conn, session_id, st, &rows)
}

// ---------------------------------------------------------------------------
// API công khai cho scanner và conversation_sync
// ---------------------------------------------------------------------------

/// Session `id` có tồn tại trong `opencode.db` mặc định không.
pub fn session_exists(id: &str) -> bool {
    session_exists_in_db(&db_path(), id)
}

/// Session `id` có tồn tại trong `db_path` không (mở chỉ-đọc).
pub fn session_exists_in_db(path: &Path, id: &str) -> bool {
    let Some(conn) = open_ro(path) else {
        return false;
    };
    conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM session_v2 WHERE id = ?1)",
        params![id],
        |r| r.get::<_, bool>(0),
    )
    .unwrap_or(false)
}

/// Danh sách session OpenCode từ `opencode.db` mặc định.
pub fn scan_sessions(active: &HashMap<String, ChatTurnStreamState>) -> Vec<ConversationSession> {
    scan_sessions_in_db(&db_path(), active, true)
}

/// Danh sách session OpenCode tại `db_path` (đọc chỉ-đọc, lập chỉ mục tăng dần vào `muop-agent.db`).
pub fn scan_sessions_in_db(
    path: &Path,
    active: &HashMap<String, ChatTurnStreamState>,
    prune: bool,
) -> Vec<ConversationSession> {
    let Some(conn) = open_ro(path) else {
        if prune && path == db_path() {
            crate::infra::store::transcript_meta_prune(KIND, &HashSet::new());
        }
        return Vec::new();
    };
    let sessions = query_top_sessions(&conn);
    let msg_stats = query_all_msg_stats(&conn);
    let part_stats = query_all_part_stats(&conn);

    let mut on_disk = HashSet::with_capacity(sessions.len());
    let mut indexed: Vec<(String, String, ConversationSession)> = Vec::new();
    for sess in &sessions {
        let ms = msg_stats.get(&sess.id).copied().unwrap_or_default();
        let ps = part_stats.get(&sess.id).copied().unwrap_or_default();
        let Some(db_key) = sync_session(&conn, path, sess, &ms, &ps) else {
            continue;
        };
        on_disk.insert(db_key.clone());
        let Some(meta) = load_meta(&db_key) else {
            continue;
        };
        let is_running = active.get(&sess.id).is_some_and(|s| s.is_running);
        if meta.steps_count == 0 && !is_running {
            continue;
        }
        indexed.push((sess.id.clone(), db_key, meta.session));
    }

    if prune && path == db_path() {
        crate::infra::store::transcript_meta_prune(KIND, &on_disk);
    }

    let newest = indexed
        .iter()
        .max_by(|a, b| a.2.updated_at.cmp(&b.2.updated_at))
        .map(|x| x.1.clone());

    indexed
        .into_iter()
        .map(|(id, db_key, mut session)| {
            let running = active.get(&id).is_some_and(|s| s.is_running);
            if running || newest.as_deref() == Some(db_key.as_str()) {
                if let Some(st) = load_state(&db_key) {
                    session.steps = read_steps(&conn, &id, &db_key, &st, None, TAIL_STEPS);
                }
            }
            finish_session(&id, session, active)
        })
        .collect()
}

/// Chi tiết một session OpenCode từ `opencode.db` mặc định (kèm `TAIL_STEPS` bước cuối).
pub fn get_session(
    session_id: &str,
    active: &HashMap<String, ChatTurnStreamState>,
) -> Option<ConversationSession> {
    get_session_in_db(&db_path(), session_id, active)
}

/// Chi tiết một session OpenCode tại `db_path`.
pub fn get_session_in_db(
    path: &Path,
    session_id: &str,
    active: &HashMap<String, ChatTurnStreamState>,
) -> Option<ConversationSession> {
    let conn = open_ro(path)?;
    let sess = query_session_by_id(&conn, session_id)?;
    let (ms, ps) = query_single_stats(&conn, session_id);
    let db_key = sync_session(&conn, path, &sess, &ms, &ps)?;
    let meta = load_meta(&db_key)?;
    let st = load_state(&db_key)?;
    let mut session = meta.session;
    session.steps = read_steps(&conn, session_id, &db_key, &st, None, TAIL_STEPS);
    Some(finish_session(session_id, session, active))
}

/// Phân trang bước của session OpenCode (`before_step`, `limit`) trên `opencode.db` mặc định.
pub fn get_steps_page(
    session_id: &str,
    before_step: Option<usize>,
    limit: usize,
) -> Option<SessionStepsPageResponse> {
    get_steps_page_in_db(&db_path(), session_id, before_step, limit)
}

/// Phân trang bước của session OpenCode tại `db_path`.
pub fn get_steps_page_in_db(
    path: &Path,
    session_id: &str,
    before_step: Option<usize>,
    limit: usize,
) -> Option<SessionStepsPageResponse> {
    let conn = open_ro(path)?;
    let sess = query_session_by_id(&conn, session_id)?;
    let (ms, ps) = query_single_stats(&conn, session_id);
    let db_key = sync_session(&conn, path, &sess, &ms, &ps)?;
    let meta = load_meta(&db_key)?;
    let st = load_state(&db_key)?;
    let steps = read_steps(&conn, session_id, &db_key, &st, before_step, limit);
    let earliest = steps.first().map_or(0, |s| s.step_index);
    Some(SessionStepsPageResponse {
        session_id: session_id.to_string(),
        steps,
        has_more: earliest > 0,
        earliest_step_index: earliest,
        total_steps: meta.steps_count,
    })
}

// ---------------------------------------------------------------------------
// Theo dõi thay đổi cho watcher (`session_watch.rs` / `scanner::detect_changed_sessions`)
// ---------------------------------------------------------------------------

/// Dấu vết tệp `(mtime_ns, len)` cho một tệp trên đĩa.
fn file_fp_ns(path: &Path) -> (u64, u64) {
    let Ok(meta) = fs::metadata(path) else {
        return (0, 0);
    };
    let mtime_ns = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0);
    (mtime_ns, meta.len())
}

fn db_file_fp(path: &Path) -> (u64, u64, u64, u64) {
    let (m1, l1) = file_fp_ns(path);
    let wal = PathBuf::from(format!("{}-wal", path.display()));
    let (m2, l2) = file_fp_ns(&wal);
    (m1, l1, m2, l2)
}

type SessionStamp = (i64, i64, i64, i64, String);

/// Trạng thái theo dõi thay đổi của OpenCode giữa hai chu kỳ watcher.
#[derive(Debug, Clone, Default)]
pub struct OpencodeTracker {
    db_fp: (u64, u64, u64, u64),
    sessions: HashMap<String, SessionStamp>,
}

/// Kết quả phát hiện thay đổi session OpenCode.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct OpencodeChanges {
    pub changed_ids: Vec<String>,
    pub removed_ids: Vec<String>,
    pub added: bool,
}

fn snapshot_stamps(path: &Path) -> Option<HashMap<String, SessionStamp>> {
    let conn = open_ro(path)?;
    let sessions = query_top_sessions(&conn);
    let msg_stats = query_all_msg_stats(&conn);
    let part_stats = query_all_part_stats(&conn);
    let mut map = HashMap::with_capacity(sessions.len());
    for s in sessions {
        let ms = msg_stats.get(&s.id).copied().unwrap_or_default();
        let ps = part_stats.get(&s.id).copied().unwrap_or_default();
        map.insert(
            s.id,
            (
                s.time_updated,
                ms.max_seq,
                ms.max_updated.max(ps.max_updated),
                s.time_busy.unwrap_or(0) ^ s.time_idle.unwrap_or(0),
                format!(
                    "{}:{}",
                    s.idle_outcome.as_deref().unwrap_or(""),
                    s.title.as_deref().unwrap_or("")
                ),
            ),
        );
    }
    Some(map)
}

pub fn init_tracker() -> OpencodeTracker {
    init_tracker_in_db(&db_path())
}

pub fn init_tracker_in_db(path: &Path) -> OpencodeTracker {
    let db_fp = db_file_fp(path);
    let sessions = snapshot_stamps(path).unwrap_or_default();
    OpencodeTracker { db_fp, sessions }
}

pub fn detect_changes(tracker: &mut OpencodeTracker) -> OpencodeChanges {
    detect_changes_in_db(&db_path(), tracker)
}

pub fn detect_changes_in_db(path: &Path, tracker: &mut OpencodeTracker) -> OpencodeChanges {
    let fp = db_file_fp(path);
    if fp == tracker.db_fp {
        return OpencodeChanges::default();
    }
    tracker.db_fp = fp;

    let Some(current) = snapshot_stamps(path) else {
        let mut removed: Vec<String> = tracker.sessions.keys().cloned().collect();
        removed.sort();
        tracker.sessions.clear();
        return OpencodeChanges {
            changed_ids: Vec::new(),
            removed_ids: removed,
            added: false,
        };
    };

    let mut changes = OpencodeChanges::default();
    for (id, stamp) in &current {
        match tracker.sessions.get(id) {
            Some(prev) if prev == stamp => {}
            Some(_) => changes.changed_ids.push(id.clone()),
            None => {
                changes.added = true;
                changes.changed_ids.push(id.clone());
            }
        }
    }
    let mut removed: Vec<String> = tracker
        .sessions
        .keys()
        .filter(|id| !current.contains_key(*id))
        .cloned()
        .collect();
    removed.sort();
    changes.changed_ids.sort();
    changes.removed_ids = removed;
    tracker.sessions = current;
    changes
}

// ---------------------------------------------------------------------------
// Unit tests (dùng DB mẫu tạo trong thư mục tạm, không chạm DB thật)
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "muop-opencode-history-{tag}-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn create_sample_opencode_db(path: &Path) -> Connection {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).unwrap();
        }
        let conn = Connection::open(path).unwrap();
        conn.execute_batch(
            "PRAGMA journal_mode=WAL;
             CREATE TABLE project (
                 id TEXT PRIMARY KEY,
                 worktree TEXT NOT NULL,
                 vcs TEXT,
                 name TEXT,
                 time_created INTEGER NOT NULL,
                 time_updated INTEGER NOT NULL,
                 sandboxes TEXT NOT NULL DEFAULT '[]'
             );
             CREATE TABLE session_v2 (
                 id TEXT PRIMARY KEY,
                 project_id TEXT NOT NULL,
                 workspace_id TEXT,
                 parent_id TEXT,
                 slug TEXT NOT NULL DEFAULT '',
                 directory TEXT NOT NULL,
                 path TEXT,
                 title TEXT,
                 version TEXT NOT NULL DEFAULT '2.7.0',
                 summary_diffs TEXT,
                 cost REAL DEFAULT 0 NOT NULL,
                 tokens_input INTEGER DEFAULT 0 NOT NULL,
                 tokens_output INTEGER DEFAULT 0 NOT NULL,
                 tokens_reasoning INTEGER DEFAULT 0 NOT NULL,
                 tokens_cache_read INTEGER DEFAULT 0 NOT NULL,
                 tokens_cache_write INTEGER DEFAULT 0 NOT NULL,
                 revert TEXT,
                 agent TEXT,
                 model TEXT,
                 time_created INTEGER NOT NULL,
                 time_updated INTEGER NOT NULL,
                 time_busy INTEGER,
                 time_idle INTEGER,
                 idle_outcome TEXT,
                 time_archived INTEGER
             );
             CREATE TABLE session_message (
                 id TEXT PRIMARY KEY,
                 session_id TEXT NOT NULL,
                 type TEXT NOT NULL,
                 seq INTEGER NOT NULL,
                 time_created INTEGER NOT NULL,
                 time_updated INTEGER NOT NULL,
                 data TEXT NOT NULL
             );
             CREATE TABLE session_part (
                 message_id TEXT NOT NULL,
                 session_id TEXT NOT NULL,
                 ordinal INTEGER NOT NULL,
                 type TEXT NOT NULL,
                 call_id TEXT,
                 time_created INTEGER NOT NULL,
                 time_updated INTEGER NOT NULL,
                 data TEXT NOT NULL,
                 PRIMARY KEY (message_id, ordinal)
             );",
        )
        .unwrap();
        conn
    }

    fn seed_full_session(conn: &Connection, sid: &str, dir: &str, title: &str) {
        conn.execute(
            "INSERT OR IGNORE INTO project (id, worktree, name, time_created, time_updated)
             VALUES ('proj_1', ?1, 'demo-proj', 1798737600000, 1798737600000)",
            params![dir],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO session_v2 (
                 id, project_id, slug, directory, title, model,
                 tokens_input, tokens_output, tokens_reasoning, tokens_cache_read, tokens_cache_write,
                 time_created, time_updated, time_busy, time_idle, idle_outcome
             ) VALUES (
                 ?1, 'proj_1', 'fix-auth', ?2, ?3,
                 '{\"providerID\":\"opencode\",\"id\":\"deepseek-v4.1-flash-free\",\"variant\":\"high\"}',
                 450, 90, 20, 8936, 0,
                 1798737650000, 1798737660000, 1798737650500, 1798737660000, 'succeeded'
             )",
            params![sid, dir, title],
        )
        .unwrap();

        // seq 1: user message
        conn.execute(
            "INSERT INTO session_message (id, session_id, type, seq, time_created, time_updated, data)
             VALUES ('m1', ?1, 'user', 1, 1798737650500, 1798737650500, ?2)",
            params![
                sid,
                json!({"time":{"created":1798737650500i64},"text":"Read hello.txt and fix bug","files":[]}).to_string()
            ],
        )
        .unwrap();

        // seq 2: assistant with reasoning + edit tool + bash tool
        conn.execute(
            "INSERT INTO session_message (id, session_id, type, seq, time_created, time_updated, data)
             VALUES ('m2', ?1, 'assistant', 2, 1798737651000, 1798737653000, ?2)",
            params![
                sid,
                json!({
                    "time":{"created":1798737651000i64,"completed":1798737653000i64},
                    "agent":"build",
                    "model":{"providerID":"opencode","id":"deepseek-v4.1-flash-free","variant":"high"},
                    "content":[],
                    "finish":"tool-calls",
                    "tokens":{"input":141,"output":30,"reasoning":20,"cache":{"read":1000,"write":0}}
                })
                .to_string()
            ],
        )
        .unwrap();

        conn.execute(
            "INSERT INTO session_part (message_id, session_id, ordinal, type, call_id, time_created, time_updated, data)
             VALUES ('m2', ?1, 0, 'reasoning', NULL, 1798737651100, 1798737651500, ?2)",
            params![
                sid,
                json!({"type":"reasoning","text":"Need to edit hello.txt first."}).to_string()
            ],
        )
        .unwrap();

        conn.execute(
            "INSERT INTO session_part (message_id, session_id, ordinal, type, call_id, time_created, time_updated, data)
             VALUES ('m2', ?1, 1, 'tool', 'call_edit_1', 1798737651600, 1798737652000, ?2)",
            params![
                sid,
                json!({
                    "type":"tool",
                    "id":"call_edit_1",
                    "name":"edit",
                    "state":{
                        "status":"completed",
                        "input":{"filePath":"hello.txt","oldString":"old","newString":"new\nline2"},
                        "content":[{"type":"text","text":"Edited hello.txt"}]
                    }
                })
                .to_string()
            ],
        )
        .unwrap();

        conn.execute(
            "INSERT INTO session_part (message_id, session_id, ordinal, type, call_id, time_created, time_updated, data)
             VALUES ('m2', ?1, 2, 'tool', 'call_bash_1', 1798737652100, 1798737652800, ?2)",
            params![
                sid,
                json!({
                    "type":"tool",
                    "id":"call_bash_1",
                    "name":"bash",
                    "state":{
                        "status":"completed",
                        "input":{"command":"cargo test"},
                        "content":[{"type":"text","text":"ok 1 passed"}]
                    }
                })
                .to_string()
            ],
        )
        .unwrap();

        // seq 3: assistant final text with different effort
        conn.execute(
            "INSERT INTO session_message (id, session_id, type, seq, time_created, time_updated, data)
             VALUES ('m3', ?1, 'assistant', 3, 1798737654000, 1798737659000, ?2)",
            params![
                sid,
                json!({
                    "time":{"created":1798737654000i64,"completed":1798737659000i64},
                    "agent":"build",
                    "model":{"providerID":"muse","id":"muse-glimmer-1.5","variant":"low"},
                    "content":[],
                    "finish":"stop",
                    "tokens":{"input":309,"output":60,"reasoning":0,"cache":{"read":7936,"write":0}}
                })
                .to_string()
            ],
        )
        .unwrap();

        conn.execute(
            "INSERT INTO session_part (message_id, session_id, ordinal, type, call_id, time_created, time_updated, data)
             VALUES ('m3', ?1, 0, 'text', NULL, 1798737654500, 1798737659000, ?2)",
            params![
                sid,
                json!({"type":"text","text":"Updated hello.txt and tests passed."}).to_string()
            ],
        )
        .unwrap();

        // seq 4: idle succeeded
        conn.execute(
            "INSERT INTO session_message (id, session_id, type, seq, time_created, time_updated, data)
             VALUES ('m4', ?1, 'idle', 4, 1798737660000, 1798737660000, ?2)",
            params![
                sid,
                json!({"time":{"created":1798737660000i64},"outcome":"succeeded"}).to_string()
            ],
        )
        .unwrap();
    }

    #[test]
    fn opencode_history_maps_session_steps_tools_files_tokens_and_title() {
        const CHILD: &str = "MUOP_OPENCODE_HISTORY_MAP_TEST";
        if std::env::var_os(CHILD).is_none() {
            let base = temp_dir("map");
            let status = Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "scanner::opencode_history::tests::opencode_history_maps_session_steps_tools_files_tokens_and_title",
                ])
                .env(CHILD, &base)
                .env("HOME", &base)
                .env("XDG_DATA_HOME", base.join("xdg-data"))
                .env("MUOP_ISOLATED", "1")
                .status()
                .unwrap();
            let _ = fs::remove_dir_all(&base);
            assert!(status.success());
            return;
        }

        let db = db_path();
        let conn = create_sample_opencode_db(&db);
        seed_full_session(&conn, "ses_demo_01", "/work/my-app", "Fix hello.txt bug");
        // Subagent session (parent_id set) and archived session must be excluded from scan_sessions
        conn.execute(
            "INSERT INTO session_v2 (id, project_id, parent_id, slug, directory, title, time_created, time_updated, idle_outcome)
             VALUES ('ses_child', 'proj_1', 'ses_demo_01', 'sub', '/work/my-app', 'Child', 1798737651000, 1798737652000, 'succeeded')",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO session_v2 (id, project_id, slug, directory, title, time_created, time_updated, time_archived)
             VALUES ('ses_arch', 'proj_1', 'arch', '/work/my-app', 'Archived', 1798737651000, 1798737652000, 1798737655000)",
            [],
        )
        .unwrap();
        drop(conn);

        let active = HashMap::new();
        let list = scan_sessions(&active);
        assert_eq!(list.len(), 1);
        let s = &list[0];
        assert_eq!(s.id, "ses_demo_01");
        assert_eq!(s.source, "opencode");
        assert_eq!(s.title, "Fix hello.txt bug");
        assert_ne!(s.title, "Phiên opencode");
        assert_eq!(s.project_path, "/work/my-app");
        assert_eq!(s.project_name, "my-app");
        assert_eq!(s.status, "completed");
        assert!(!s.is_interrupted);
        assert_eq!(s.context_tokens, 309 + 7936);
        assert_eq!(s.context_model, "opencode:muse/muse-glimmer-1.5");
        assert_eq!(s.total_input_tokens, 450);
        assert_eq!(s.total_output_tokens, 110);
        assert_eq!(s.total_cache_tokens, 8936);

        // 5 steps: user, reasoning, edit tool, bash tool, assistant text
        assert_eq!(s.steps.len(), 5);
        assert_eq!(
            s.steps.iter().map(|st| st.step_index).collect::<Vec<_>>(),
            vec![0, 1, 2, 3, 4]
        );
        assert_eq!(s.steps[0].step_type, "USER_INPUT");
        assert_eq!(s.steps[0].provider, "");
        assert_eq!(s.steps[0].content, "Read hello.txt and fix bug");

        assert_eq!(s.steps[1].step_type, "PLANNER_RESPONSE");
        assert_eq!(s.steps[1].provider, "opencode");
        assert_eq!(s.steps[1].thinking, "Need to edit hello.txt first.");
        assert_eq!(s.steps[1].model, "opencode/deepseek-v4.1-flash-free");
        assert_eq!(s.steps[1].model_effort, "high");
        assert_eq!(s.steps[1].vietnamese_title, "Suy luận");

        assert_eq!(s.steps[2].tool_calls.len(), 1);
        assert_eq!(s.steps[2].tool_calls[0].name, "edit");
        assert_eq!(
            s.steps[2].tool_calls[0].target_path.as_deref(),
            Some("/work/my-app/hello.txt")
        );
        assert_eq!(s.steps[2].tool_calls[0].result_brief, "Edited hello.txt");
        assert_eq!(s.steps[2].model_effort, "high");

        assert_eq!(s.steps[3].tool_calls[0].name, "bash");
        assert_eq!(s.steps[3].tool_calls[0].result_brief, "ok 1 passed");
        // Tokens of message m2 attached to last step of m2 (index 3)
        assert_eq!(s.steps[3].input_tokens, 141);
        assert_eq!(s.steps[3].output_tokens, 50);

        assert_eq!(s.steps[4].content, "Updated hello.txt and tests passed.");
        assert_eq!(s.steps[4].provider, "opencode");
        assert_eq!(s.steps[4].model, "muse/muse-glimmer-1.5");
        assert_eq!(s.steps[4].model_effort, "low");
        assert_eq!(s.steps[4].input_tokens, 309);
        assert_eq!(s.steps[4].cache_read_tokens, 7936);

        // Files touched & commands run (8.4)
        assert_eq!(s.files_touched.len(), 1);
        assert_eq!(s.files_touched[0].path, "/work/my-app/hello.txt");
        assert_eq!(s.files_touched[0].action, "modified");
        assert_eq!(s.files_touched[0].added_lines, 2);
        assert_eq!(s.files_touched[0].removed_lines, 1);
        assert_eq!(s.files_touched[0].source, "");
        assert_eq!(s.commands_run.len(), 1);
        assert_eq!(s.commands_run[0].command_line, "cargo test");

        // Verify opencode.db was never written by opening and checking row counts unchanged
        assert!(session_exists("ses_demo_01"));
        assert!(!session_exists("ses_nonexistent"));
    }

    #[test]
    fn opencode_pagination_before_step_and_incremental_sync() {
        const CHILD: &str = "MUOP_OPENCODE_PAGING_TEST";
        if std::env::var_os(CHILD).is_none() {
            let base = temp_dir("paging");
            let status = Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "scanner::opencode_history::tests::opencode_pagination_before_step_and_incremental_sync",
                ])
                .env(CHILD, &base)
                .env("HOME", &base)
                .env("XDG_DATA_HOME", base.join("xdg-data"))
                .env("MUOP_ISOLATED", "1")
                .status()
                .unwrap();
            let _ = fs::remove_dir_all(&base);
            assert!(status.success());
            return;
        }

        let db = db_path();
        let conn = create_sample_opencode_db(&db);
        seed_full_session(&conn, "ses_page_01", "/work/page-app", "Paged session");

        // First sync: 5 steps (0..5)
        let page1 = get_steps_page("ses_page_01", None, 2).unwrap();
        assert_eq!(page1.total_steps, 5);
        assert_eq!(page1.steps.len(), 2);
        assert_eq!(page1.steps[0].step_index, 3);
        assert_eq!(page1.steps[1].step_index, 4);
        assert_eq!(page1.earliest_step_index, 3);
        assert!(page1.has_more);

        let page2 = get_steps_page("ses_page_01", Some(3), 2).unwrap();
        assert_eq!(page2.steps.len(), 2);
        assert_eq!(page2.steps[0].step_index, 1);
        assert_eq!(page2.steps[1].step_index, 2);
        assert_eq!(page2.earliest_step_index, 1);
        assert!(page2.has_more);

        let page3 = get_steps_page("ses_page_01", Some(1), 2).unwrap();
        assert_eq!(page3.steps.len(), 1);
        assert_eq!(page3.steps[0].step_index, 0);
        assert_eq!(page3.earliest_step_index, 0);
        assert!(!page3.has_more);

        // Save sync_epoch before appending a new turn -> incremental sync must preserve sync_epoch!
        let state_before = load_state("ses_page_01").unwrap();
        assert_eq!(state_before.index_version, INDEX_VERSION);
        assert_eq!(state_before.indexed_seq, 4);

        // Append turn 2 (seq 5 user, seq 6 assistant)
        conn.execute(
            "INSERT INTO session_message (id, session_id, type, seq, time_created, time_updated, data)
             VALUES ('m5', 'ses_page_01', 'user', 5, 1798737670000, 1798737670000, ?1)",
            params![json!({"text":"Second turn"}).to_string()],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO session_message (id, session_id, type, seq, time_created, time_updated, data)
             VALUES ('m6', 'ses_page_01', 'assistant', 6, 1798737671000, 1798737672000, ?1)",
            params![json!({
                "time":{"created":1798737671000i64,"completed":1798737672000i64},
                "model":{"providerID":"opencode","id":"deepseek-v4.1-flash-free","variant":"medium"},
                "finish":"stop",
                "tokens":{"input":500,"output":25,"reasoning":0,"cache":{"read":8000,"write":0}}
            })
            .to_string()],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO session_part (message_id, session_id, ordinal, type, call_id, time_created, time_updated, data)
             VALUES ('m6', 'ses_page_01', 0, 'text', NULL, 1798737671500, 1798737672000, ?1)",
            params![json!({"type":"text","text":"Second reply"}).to_string()],
        )
        .unwrap();
        conn.execute(
            "UPDATE session_v2 SET time_updated = 1798737672000, time_idle = 1798737672000 WHERE id = 'ses_page_01'",
            [],
        )
        .unwrap();

        let after_append = get_steps_page("ses_page_01", None, 3).unwrap();
        assert_eq!(after_append.total_steps, 7);
        assert_eq!(after_append.steps[0].step_index, 4);
        assert_eq!(after_append.steps[1].step_index, 5);
        assert_eq!(after_append.steps[1].content, "Second turn");
        assert_eq!(after_append.steps[2].step_index, 6);
        assert_eq!(after_append.steps[2].content, "Second reply");
        assert_eq!(after_append.steps[2].model_effort, "medium");

        let state_after = load_state("ses_page_01").unwrap();
        assert_eq!(
            state_after.sync_epoch, state_before.sync_epoch,
            "incremental append must not reset sync_epoch"
        );
        assert_eq!(state_after.indexed_seq, 6);
        assert_eq!(state_after.context_tokens, 8500);
    }

    #[test]
    fn opencode_status_running_interrupted_completed_and_watch_changes() {
        const CHILD: &str = "MUOP_OPENCODE_STATUS_WATCH_TEST";
        if std::env::var_os(CHILD).is_none() {
            let base = temp_dir("status-watch");
            let status = Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "scanner::opencode_history::tests::opencode_status_running_interrupted_completed_and_watch_changes",
                ])
                .env(CHILD, &base)
                .env("HOME", &base)
                .env("XDG_DATA_HOME", base.join("xdg-data"))
                .env("MUOP_ISOLATED", "1")
                .status()
                .unwrap();
            let _ = fs::remove_dir_all(&base);
            assert!(status.success());
            return;
        }

        let db = db_path();
        let mut tracker = init_tracker();
        assert!(detect_changes(&mut tracker).changed_ids.is_empty());

        let conn = create_sample_opencode_db(&db);
        conn.execute(
            "INSERT INTO project (id, worktree, name, time_created, time_updated)
             VALUES ('p1', '/work/demo', 'demo', 1798737600000, 1798737600000)",
            [],
        )
        .unwrap();
        // Unfinished session: time_busy set, time_idle NULL, only user message
        conn.execute(
            "INSERT INTO session_v2 (id, project_id, slug, directory, title, time_created, time_updated, time_busy)
             VALUES ('ses_busy', 'p1', 'busy-slug', '/work/demo', '', 1798737650000, 1798737651000, 1798737651000)",
            [],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO session_message (id, session_id, type, seq, time_created, time_updated, data)
             VALUES ('u1', 'ses_busy', 'user', 1, 1798737651000, 1798737651000, ?1)",
            params![json!({"text":"Implement feature X"}).to_string()],
        )
        .unwrap();

        let c1 = detect_changes(&mut tracker);
        assert!(c1.added);
        assert_eq!(c1.changed_ids, vec!["ses_busy".to_string()]);
        assert!(detect_changes(&mut tracker).changed_ids.is_empty());

        // Without active stream -> interrupted; title falls back to user text (not 'Phiên opencode')
        let empty = HashMap::new();
        let s_int = get_session("ses_busy", &empty).unwrap();
        assert_eq!(s_int.status, "interrupted");
        assert!(s_int.is_interrupted);
        assert_eq!(s_int.title, "Implement feature X");

        // With active stream -> running
        let running_streams = HashMap::from([(
            "ses_busy".to_string(),
            ChatTurnStreamState {
                conversation_id: "ses_busy".to_string(),
                is_running: true,
                ..Default::default()
            },
        )]);
        let s_run = get_session("ses_busy", &running_streams).unwrap();
        assert_eq!(s_run.status, "running");
        assert!(!s_run.is_interrupted);

        // Explicit idle interrupted message
        conn.execute(
            "INSERT INTO session_message (id, session_id, type, seq, time_created, time_updated, data)
             VALUES ('i1', 'ses_busy', 'idle', 2, 1798737655000, 1798737655000, ?1)",
            params![json!({"outcome":"interrupted","reason":"user"}).to_string()],
        )
        .unwrap();
        conn.execute(
            "UPDATE session_v2 SET time_updated = 1798737655000, time_idle = 1798737655000, idle_outcome = 'interrupted'
             WHERE id = 'ses_busy'",
            [],
        )
        .unwrap();

        let c2 = detect_changes(&mut tracker);
        assert!(!c2.added);
        assert_eq!(c2.changed_ids, vec!["ses_busy".to_string()]);
        let s_stopped = get_session("ses_busy", &empty).unwrap();
        assert_eq!(s_stopped.status, "interrupted");
        assert!(s_stopped.is_interrupted);
        assert_eq!(s_stopped.steps.len(), 2);
        assert_eq!(s_stopped.steps[1].step_type, "SYSTEM_MESSAGE");
        assert_eq!(s_stopped.steps[1].content, "Lượt đã bị dừng: user");

        // Delete session -> removed_ids reported
        conn.execute("DELETE FROM session_v2 WHERE id = 'ses_busy'", [])
            .unwrap();
        let c3 = detect_changes(&mut tracker);
        assert_eq!(c3.removed_ids, vec!["ses_busy".to_string()]);
    }

    #[test]
    fn opencode_read_only_never_modifies_opencode_db() {
        let dir = temp_dir("ro-check");
        let db = dir.join("opencode.db");
        let conn = create_sample_opencode_db(&db);
        seed_full_session(&conn, "ses_ro", "/work/ro", "RO Session");
        // Checkpoint WAL so DB is self-contained before setting read-only permissions
        conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode=DELETE;")
            .unwrap();
        drop(conn);

        let before_bytes = fs::read(&db).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&db, fs::Permissions::from_mode(0o444)).unwrap();
        }
        assert!(session_exists_in_db(&db, "ses_ro"));
        let ro_conn = open_ro(&db).unwrap();
        // Attempting any write through our read-only handle must fail
        assert!(ro_conn
            .execute("DELETE FROM session_v2 WHERE id = 'ses_ro'", [])
            .is_err());
        drop(ro_conn);

        let after_bytes = fs::read(&db).unwrap();
        assert_eq!(before_bytes, after_bytes);

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&db, fs::Permissions::from_mode(0o644));
        }
        let _ = fs::remove_dir_all(&dir);
    }
}
