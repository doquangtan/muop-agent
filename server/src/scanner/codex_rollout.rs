//! Lịch sử Codex: `$CODEX_HOME/sessions/YYYY/MM/DD/rollout-*.jsonl` (mặc định `~/.codex`), đổi thành
//! `ConversationSession` cùng định dạng với Antigravity và Claude Code (`source: "codex"`).
//!
//! Cùng mô hình với `claude/code/transcript_index.rs`:
//! - `codex_transcript_lines` (SQLite): vị trí byte và model của từng bước, không lưu nội dung.
//! - `transcript_meta` / `transcript_state` (kind `codex`): metadata session (JSON, không có bước) và trạng thái
//!   parser (cwd, tổng token, lượt đang mở, kết quả tool, tệp đã sửa...). Khi file lớn thêm, chỉ đọc phần byte mới.
//! - Bước được dựng lại từ dòng JSON khi cần (`steps_for_rows`), không giữ trong RAM.
//!
//! Chọn nguồn bước (kiểm chứng trên rollout thật):
//! - Tin người dùng: `event_msg.user_message`. `response_item` role=user trùng nội dung đó và còn chứa ngữ cảnh
//!   AGENTS.md; role=developer là system prompt. Cả hai bị bỏ.
//! - Trả lời: `response_item` role=assistant. `event_msg.agent_message` trùng với nó nên bị bỏ.
//! - Kết quả tool: `*_output` được gắn vào bước gọi tool theo `call_id` (giữ tối đa `MAX_TOOL_RESULTS`).

mod images;
pub use images::read_image;

use crate::models::{
    AgentStep, ChatTurnStreamState, CommandExecutionRecord, ConversationSession, FileTouchRecord,
    SessionStepsPageResponse, ToolCallInfo,
};
use crate::tool_brief::brief_tool_result;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{BufRead, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant, UNIX_EPOCH};

/// Giá trị `source` của session Codex
pub const SOURCE: &str = "codex";
/// Provider của bước trả lời (`steps[].provider`)
pub const PROVIDER: &str = "codex-cli";
/// Số bước cuối nạp cho session đầy đủ (giống Claude)
pub const TAIL_STEPS: usize = 150;

const KIND: &str = "codex";
/// Phiên bản cách dựng chỉ mục. Khác hằng số này thì chỉ mục cũ được dựng lại từ đầu.
const INDEX_VERSION: u32 = 5;
/// Số kết quả tool giữ trong trạng thái (đủ cho các lượt gần nhất)
const MAX_TOOL_RESULTS: usize = 150;
const TITLE_CHARS: usize = 80;
const PREVIEW_CHARS: usize = 4000;
/// Khoảng tối thiểu giữa hai lần quét thư mục rollout khi tra id không có trong danh mục
const WALK_MIN_INTERVAL: Duration = Duration::from_secs(2);
/// Độ sâu tối đa của `sessions/YYYY/MM/DD`
pub(crate) const MAX_WALK_DEPTH: usize = 4;

/// Thư mục gốc của Codex: `CODEX_HOME` nếu có, không thì `~/.codex`
pub fn codex_home() -> PathBuf {
    match std::env::var("CODEX_HOME") {
        Ok(v) if !v.trim().is_empty() => PathBuf::from(v.trim()),
        _ => crate::infra::paths::home_dir().join(".codex"),
    }
}

pub fn sessions_dir() -> PathBuf {
    codex_home().join("sessions")
}

// ---------------------------------------------------------------------------
// Danh mục rollout trên đĩa
// ---------------------------------------------------------------------------

struct RolloutFile {
    id: String,
    path: PathBuf,
    fp: (u64, u64),
}

#[derive(Default)]
struct Catalog {
    paths: HashMap<String, PathBuf>,
    walked_at: Option<Instant>,
}

static CATALOG: OnceLock<Mutex<Catalog>> = OnceLock::new();

fn catalog() -> &'static Mutex<Catalog> {
    CATALOG.get_or_init(|| Mutex::new(Catalog::default()))
}

pub(crate) fn is_uuid(s: &str) -> bool {
    let b = s.as_bytes();
    b.len() == 36
        && b.iter().enumerate().all(|(i, c)| {
            if [8, 13, 18, 23].contains(&i) {
                *c == b'-'
            } else {
                c.is_ascii_hexdigit()
            }
        })
}

/// Id session = 36 ký tự cuối của tên `rollout-<thời điểm>-<uuid>.jsonl`
pub fn session_id_from_file_name(path: &Path) -> Option<String> {
    let stem = path.file_stem()?.to_str()?;
    if !stem.starts_with("rollout-") {
        return None;
    }
    let id = stem.get(stem.len().checked_sub(36)?..)?;
    is_uuid(id).then(|| id.to_string())
}

fn fingerprint(path: &Path) -> Option<(u64, u64)> {
    let meta = fs::metadata(path).ok()?;
    let mtime = meta
        .modified()
        .ok()?
        .duration_since(UNIX_EPOCH)
        .ok()?
        .as_millis() as u64;
    Some((mtime, meta.len()))
}

fn fp_key(fp: (u64, u64)) -> String {
    format!("v{}:{}:{}", INDEX_VERSION, fp.0, fp.1)
}

fn collect_rollouts(dir: &Path, depth: usize, out: &mut Vec<PathBuf>) {
    if depth > MAX_WALK_DEPTH {
        return;
    }
    let Ok(rd) = fs::read_dir(dir) else {
        return;
    };
    for entry in rd.flatten() {
        let path = entry.path();
        if path.is_dir() {
            collect_rollouts(&path, depth + 1, out);
            continue;
        }
        let is_rollout = path
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|n| n.starts_with("rollout-") && n.ends_with(".jsonl"));
        if is_rollout {
            out.push(path);
        }
    }
}

/// Rollout dưới thư mục `dir`, mỗi session một file (file mới nhất nếu trùng id), sắp theo id.
fn scan_rollouts(dir: &Path) -> Vec<RolloutFile> {
    let mut paths = Vec::new();
    collect_rollouts(dir, 0, &mut paths);
    let mut by_id: HashMap<String, RolloutFile> = HashMap::new();
    for path in paths {
        let Some(id) = session_id_from_file_name(&path) else {
            continue;
        };
        let Some(fp) = fingerprint(&path) else {
            continue;
        };
        let keep = by_id.get(&id).map_or(true, |prev| fp > prev.fp);
        if keep {
            by_id.insert(id.clone(), RolloutFile { id, path, fp });
        }
    }
    let mut files: Vec<RolloutFile> = by_id.into_values().collect();
    files.sort_by(|a, b| a.id.cmp(&b.id));
    files
}

/// Mọi rollout trong `CODEX_HOME`. Làm mới danh mục đường dẫn.
fn rollout_files() -> Vec<RolloutFile> {
    let files = scan_rollouts(&sessions_dir());
    if let Ok(mut c) = catalog().lock() {
        c.paths = files
            .iter()
            .map(|f| (f.id.clone(), f.path.clone()))
            .collect();
        c.walked_at = Some(Instant::now());
    }
    files
}

/// Đường dẫn rollout của một session. Id lạ (không phải Codex) chỉ được tra lại tối đa mỗi
/// `WALK_MIN_INTERVAL` để các lần tra conversation Antigravity/Claude không quét thư mục liên tục.
pub(crate) fn path_of(id: &str) -> Option<PathBuf> {
    let (cached, walk_due) = {
        let c = catalog().lock().ok()?;
        let due = c
            .walked_at
            .map_or(true, |t| t.elapsed() >= WALK_MIN_INTERVAL);
        (c.paths.get(id).cloned(), due)
    };
    if let Some(p) = cached.filter(|p| p.is_file()) {
        return Some(p);
    }
    if !walk_due {
        return None;
    }
    rollout_files();
    catalog()
        .lock()
        .ok()?
        .paths
        .get(id)
        .cloned()
        .filter(|p| p.is_file())
}

// ---------------------------------------------------------------------------
// Trạng thái parser (lưu trong transcript_state, kind `codex`)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct CodexState {
    #[serde(default)]
    sync_epoch: String,
    #[serde(default)]
    indexed_tail: String,
    index_version: u32,
    /// Số byte đã xử lý (tính tới hết dòng có xuống dòng cuối cùng)
    indexed_bytes: u64,
    steps_count: usize,
    session_id: String,
    cwd: String,
    cli_version: String,
    created_at: String,
    last_ts: String,
    /// Tin người dùng đầu tiên (nguồn tiêu đề)
    first_user_text: String,
    /// Model của lượt hiện tại (từ `turn_context`)
    model: String,
    /// Mức độ suy nghĩ của lượt hiện tại (từ `turn_context.payload.effort`)
    #[serde(default)]
    effort: String,
    context_tokens: u64,
    context_model: String,
    total_in: u64,
    total_out: u64,
    total_cache: u64,
    /// Lượt đã có `task_started` nhưng chưa có `task_complete` / `turn_aborted`
    open_turn: Option<String>,
    /// Kết thúc của lượt gần nhất đã kết thúc: `completed` | `interrupted` | rỗng (chưa có)
    last_turn_status: String,
    /// Lỗi báo trong lượt chưa hoàn tất (xóa khi lượt kết thúc)
    turn_error: String,
    interrupted_reason: String,
    /// Kết quả tool gần nhất: (call_id, tóm tắt)
    tool_results: Vec<(String, String)>,
    images: images::Index,
    files: Vec<FileTouchRecord>,
    commands: Vec<CommandExecutionRecord>,
    /// Chỉ số bước AI gần nhất để gắn delta token từ `event_msg.token_count`
    #[serde(default)]
    last_ai_step_index: Option<usize>,
    /// Token theo từng bước: step_index -> (input_tokens, output_tokens, cache_read_tokens)
    #[serde(default)]
    step_tokens: HashMap<usize, (u64, u64, u64)>,
}

/// Metadata session lưu trong `transcript_meta` (không có bước)
#[derive(Serialize, Deserialize)]
struct CodexMeta {
    session: ConversationSession,
    steps_count: usize,
}

type Row = crate::infra::store::ResponseLine;

/// Tuần tự hóa đồng bộ: nhiều lần quét song song không ghi chỉ mục trùng nhau
static SYNC_LOCK: Mutex<()> = Mutex::new(());

fn load_state(id: &str) -> Option<CodexState> {
    let json = crate::infra::store::transcript_state_get(KIND, id)?;
    serde_json::from_str(&json).ok()
}

fn load_meta(id: &str) -> Option<CodexMeta> {
    let (_, json) = crate::infra::store::transcript_meta_get(KIND, id)?;
    serde_json::from_str(&json).ok()
}

// ---------------------------------------------------------------------------
// Lập chỉ mục (hàm thuần theo dòng, không đụng DB)
// ---------------------------------------------------------------------------

/// Xử lý các dòng đầy đủ đọc từ `reader` (dòng đầu nằm tại byte `base` của file).
/// Dòng chưa có xuống dòng (đang được ghi) không được xử lý và không tính vào `indexed_bytes`.
fn index_reader<R: BufRead>(st: &mut CodexState, mut reader: R, base: u64) -> Vec<Row> {
    let mut rows = Vec::new();
    let mut buf: Vec<u8> = Vec::new();
    let mut pos = base;
    loop {
        buf.clear();
        let n = match reader.read_until(b'\n', &mut buf) {
            Ok(0) | Err(_) => break,
            Ok(n) => n,
        };
        if buf.last() != Some(&b'\n') {
            break;
        }
        let line_start = pos;
        pos += n as u64;
        st.indexed_bytes = pos;
        let text = buf.trim_ascii();
        if text.is_empty() {
            continue;
        }
        let lead = buf.len() - buf.trim_ascii_start().len();
        let offset = line_start + lead as u64;
        let Ok(v) = serde_json::from_slice::<Value>(text) else {
            continue;
        };
        st.images
            .record(&v, offset, text.len(), st.steps_count, &st.cwd);
        // ImageView con đã được gắn vào action exec, không tạo thêm action trùng.
        if st.images.nested_view(&v) {
            continue;
        }
        if let Some(step) = build_step(&v, st.steps_count, &st.model, &st.cwd) {
            rows.push((
                st.steps_count as i64,
                offset as i64,
                text.len() as i64,
                step.model.clone(),
                if step.model.is_empty() {
                    String::new()
                } else {
                    st.effort.clone()
                },
            ));
            if step.step_type != "USER_INPUT" {
                st.last_ai_step_index = Some(step.step_index);
            }
            record_side_effects(st, &step);
            st.steps_count += 1;
        }
        apply_record(st, &v);
    }
    rows
}

fn apply_record(st: &mut CodexState, v: &Value) {
    let ts = v.get("timestamp").and_then(Value::as_str).unwrap_or("");
    if !ts.is_empty() {
        st.last_ts = ts.to_string();
        if st.created_at.is_empty() {
            st.created_at = ts.to_string();
        }
    }
    let kind = v.get("type").and_then(Value::as_str).unwrap_or("");
    let Some(p) = v.get("payload") else {
        return;
    };
    let ptype = p.get("type").and_then(Value::as_str).unwrap_or("");
    match kind {
        "session_meta" => {
            if let Some(id) = str_field(p, "id") {
                st.session_id = id.to_string();
            }
            if let Some(cwd) = str_field(p, "cwd") {
                st.cwd = cwd.to_string();
            }
            if let Some(ver) = str_field(p, "cli_version") {
                st.cli_version = ver.to_string();
            }
            if let Some(created) = str_field(p, "timestamp") {
                st.created_at = created.to_string();
            }
        }
        "turn_context" => {
            if let Some(model) = str_field(p, "model") {
                st.model = model.to_string();
            }
            st.effort = str_field(p, "effort").unwrap_or("").trim().to_string();
        }
        "event_msg" => apply_event(st, p, ptype),
        "response_item" => {
            if ptype.ends_with("_output") {
                let call_id = str_field(p, "call_id").unwrap_or("");
                let text = output_text(p);
                let brief = brief_tool_result(&text);
                if !call_id.is_empty() && !brief.is_empty() {
                    st.tool_results.push((call_id.to_string(), brief));
                    if st.tool_results.len() > MAX_TOOL_RESULTS {
                        st.tool_results.remove(0);
                    }
                }
            }
        }
        _ => {}
    }
}

fn apply_event(st: &mut CodexState, p: &Value, ptype: &str) {
    match ptype {
        "user_message" | "item_completed" => {
            if st.first_user_text.is_empty() {
                if let Some((msg, _)) = user_message_of(p, ptype) {
                    st.first_user_text = crate::chat::attachments::strip_handoff_context(&msg);
                }
            }
        }
        "task_started" => {
            st.open_turn = Some(str_field(p, "turn_id").unwrap_or("").to_string());
            st.turn_error.clear();
            st.interrupted_reason.clear();
        }
        "task_complete" => {
            st.open_turn = None;
            st.turn_error.clear();
            st.interrupted_reason.clear();
            st.last_turn_status = "completed".to_string();
        }
        "turn_aborted" => {
            st.open_turn = None;
            st.turn_error.clear();
            st.last_turn_status = "interrupted".to_string();
            st.interrupted_reason = str_field(p, "reason").unwrap_or("").to_string();
        }
        "error" => {
            let msg = str_field(p, "message").unwrap_or("").trim();
            st.turn_error = if msg.is_empty() {
                "Lỗi không rõ từ Codex".to_string()
            } else {
                msg.to_string()
            };
        }
        "token_count" => {
            let Some(info) = p.get("info") else {
                return;
            };
            let prev_in = st.total_in;
            let prev_out = st.total_out;
            let prev_cache = st.total_cache;
            if let Some(total) = info.get("total_token_usage") {
                st.total_in = u64_field(total, "input_tokens");
                st.total_out = u64_field(total, "output_tokens");
                st.total_cache = u64_field(total, "cached_input_tokens");
            }
            if let Some(last) = info.get("last_token_usage") {
                st.context_tokens = u64_field(last, "input_tokens");
                if !st.model.is_empty() {
                    st.context_model = format!("codex:{}", st.model);
                }
            }
            let delta_in = st.total_in.saturating_sub(prev_in);
            let delta_out = st.total_out.saturating_sub(prev_out);
            let delta_cache = st.total_cache.saturating_sub(prev_cache);
            if (delta_in > 0 || delta_out > 0 || delta_cache > 0) && st.steps_count > 0 {
                let target_idx = st
                    .last_ai_step_index
                    .unwrap_or(st.steps_count.saturating_sub(1));
                let entry = st.step_tokens.entry(target_idx).or_insert((0, 0, 0));
                entry.0 = entry.0.saturating_add(delta_in);
                entry.1 = entry.1.saturating_add(delta_out);
                entry.2 = entry.2.saturating_add(delta_cache);
            }
        }
        _ => {}
    }
}

/// Tin người dùng của một dòng `event_msg`: (văn bản, số ảnh). Codex cũ ghi `user_message`
/// (`message`, `images`, `local_images`); Codex 0.179 ghi `item_completed` với
/// `item.type = "UserMessage"` và `item.content` là mảng khối `text`/ảnh. Dòng khác trả `None`.
fn user_message_of(p: &Value, ptype: &str) -> Option<(String, usize)> {
    match ptype {
        "user_message" => Some((
            str_field(p, "message").unwrap_or_default().to_string(),
            images::user_blocks(p).count(),
        )),
        "item_completed" => {
            let item = p.get("item")?;
            if str_field(item, "type") != Some("UserMessage") {
                return None;
            }
            let blocks = item.get("content")?.as_array()?;
            let text = blocks
                .iter()
                .filter(|b| b["type"] == "text")
                .filter_map(|b| str_field(b, "text"))
                .collect::<Vec<_>>();
            Some((text.join("\n"), images::user_blocks(p).count()))
        }
        _ => None,
    }
}

fn str_field<'a>(v: &'a Value, key: &str) -> Option<&'a str> {
    v.get(key).and_then(Value::as_str)
}

fn u64_field(v: &Value, key: &str) -> u64 {
    v.get(key).and_then(Value::as_u64).unwrap_or(0)
}

fn output_text(p: &Value) -> String {
    match p.get("output") {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Array(items)) => items
            .iter()
            .filter_map(|i| i.get("text").and_then(Value::as_str))
            .collect::<Vec<_>>()
            .join("\n"),
        Some(Value::Object(o)) => o
            .get("content")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string(),
        _ => String::new(),
    }
}

// ---------------------------------------------------------------------------
// Dựng bước từ một dòng
// ---------------------------------------------------------------------------

/// Bước được tạo từ dòng này (None nếu dòng không phải bước). Chỉ phụ thuộc vào dòng, `model` và `cwd`.
fn build_step(v: &Value, idx: usize, model: &str, cwd: &str) -> Option<AgentStep> {
    let ts = str_field(v, "timestamp").unwrap_or("").to_string();
    let kind = str_field(v, "type")?;
    let p = v.get("payload")?;
    let ptype = str_field(p, "type").unwrap_or("");
    match (kind, ptype) {
        ("event_msg", "item_completed") if p["item"]["type"] == "ImageView" => {
            let path = images::local_path(str_field(&p["item"], "path")?, cwd)?;
            let call = ToolCallInfo {
                name: "view_image".to_string(),
                summary_label: format!("Xem ảnh {}", file_name_of(&path)),
                target_path: Some(path),
                args: HashMap::new(),
                repo_tag: String::new(),
                tool_use_id: str_field(&p["item"], "id").unwrap_or_default().to_owned(),
                result_brief: String::new(),
                image_urls: Vec::new(),
            };
            Some(make_step(
                idx,
                "PLANNER_RESPONSE",
                "MODEL",
                "Coordinator",
                ts,
                String::new(),
                String::new(),
                vec![call],
                model,
            ))
        }
        ("event_msg", "user_message" | "item_completed") => {
            let (message, images) = user_message_of(p, ptype)?;
            let text = crate::chat::attachments::strip_handoff_context(&message);
            if text.trim().is_empty() && images == 0 {
                return None;
            }
            let mut step = make_step(
                idx,
                "USER_INPUT",
                "USER_EXPLICIT",
                "user",
                ts,
                text,
                String::new(),
                Vec::new(),
                "",
            );
            step.image_count = images;
            step.image_urls = images::user_blocks(p)
                .filter_map(images::source)
                .filter_map(|raw| images::local_path(raw, cwd))
                .map(|path| crate::chat::attachments::agy_attachment_url(&path))
                .collect();
            Some(step)
        }
        ("event_msg", "turn_aborted") => {
            let reason = str_field(p, "reason").unwrap_or("").trim();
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
                ts,
                content,
                String::new(),
                Vec::new(),
                "",
            ))
        }
        ("event_msg", "error") => {
            let msg = str_field(p, "message")?.trim();
            if msg.is_empty() {
                return None;
            }
            Some(make_step(
                idx,
                "SYSTEM_MESSAGE",
                "SYSTEM",
                "system",
                ts,
                format!("Lỗi: {msg}"),
                String::new(),
                Vec::new(),
                "",
            ))
        }
        ("event_msg", "web_search_end") => {
            let query = str_field(p, "query").unwrap_or("").to_string();
            let mut args = HashMap::new();
            args.insert("query".to_string(), Value::String(query.clone()));
            let call = ToolCallInfo {
                summary_label: format!("web_search: {}", short(&query, 120)),
                name: "web_search".to_string(),
                args,
                target_path: None,
                repo_tag: String::new(),
                tool_use_id: String::new(),
                result_brief: String::new(),
                image_urls: Vec::new(),
            };
            Some(make_step(
                idx,
                "PLANNER_RESPONSE",
                "MODEL",
                "Coordinator",
                ts,
                String::new(),
                String::new(),
                vec![call],
                model,
            ))
        }
        ("response_item", "message") => {
            if str_field(p, "role") != Some("assistant") {
                return None;
            }
            let text = text_items(p.get("content"));
            if text.trim().is_empty() {
                return None;
            }
            Some(make_step(
                idx,
                "PLANNER_RESPONSE",
                "MODEL",
                "Coordinator",
                ts,
                text,
                String::new(),
                Vec::new(),
                model,
            ))
        }
        ("response_item", "reasoning") => {
            let mut thinking = text_items(p.get("summary"));
            if thinking.trim().is_empty() {
                thinking = text_items(p.get("content"));
            }
            if thinking.trim().is_empty() {
                return None;
            }
            Some(make_step(
                idx,
                "PLANNER_RESPONSE",
                "MODEL",
                "Coordinator",
                ts,
                String::new(),
                thinking,
                Vec::new(),
                model,
            ))
        }
        ("response_item", "function_call" | "custom_tool_call" | "local_shell_call") => {
            let call = tool_call_of(ptype, p, cwd)?;
            Some(make_step(
                idx,
                "PLANNER_RESPONSE",
                "MODEL",
                "Coordinator",
                ts,
                String::new(),
                String::new(),
                vec![call],
                model,
            ))
        }
        _ => None,
    }
}

/// Nối các `text` trong mảng (`content`, `summary`), mỗi đoạn cách nhau một dòng trống
fn text_items(v: Option<&Value>) -> String {
    match v {
        Some(Value::Array(items)) => items
            .iter()
            .filter_map(|i| i.get("text").and_then(Value::as_str))
            .filter(|t| !t.trim().is_empty())
            .collect::<Vec<_>>()
            .join("\n\n"),
        Some(Value::String(s)) => s.clone(),
        _ => String::new(),
    }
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

fn codex_step_labels(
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
                let title = match call.name.as_str() {
                    "apply_patch" => "Sửa tệp".to_string(),
                    "shell" | "exec_command" | "shell_command" | "exec" => "Chạy lệnh".to_string(),
                    "web_search" => "Tìm kiếm web".to_string(),
                    other => format!("Gọi công cụ: {other}"),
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
                    "Phản hồi của Codex".to_string(),
                    first_line_brief(content, 160),
                )
            }
        }
    }
}

fn make_step(
    idx: usize,
    step_type: &str,
    source: &str,
    agent: &str,
    ts: String,
    content: String,
    thinking: String,
    tool_calls: Vec<ToolCallInfo>,
    model: &str,
) -> AgentStep {
    let (vietnamese_title, vietnamese_detail) =
        codex_step_labels(step_type, &content, &thinking, &tool_calls);
    let is_user = step_type == "USER_INPUT";
    AgentStep {
        step_index: idx,
        source: source.to_string(),
        step_type: step_type.to_string(),
        status: "DONE".to_string(),
        created_at: ts,
        content,
        thinking,
        tool_calls,
        agent_name: agent.to_string(),
        phase: "completed".to_string(),
        vietnamese_title,
        vietnamese_detail,
        model: if is_user {
            String::new()
        } else {
            model.to_string()
        },
        provider: if is_user {
            String::new()
        } else {
            PROVIDER.to_string()
        },
        ..Default::default()
    }
}

fn tool_call_of(ptype: &str, p: &Value, cwd: &str) -> Option<ToolCallInfo> {
    let call_id = str_field(p, "call_id").unwrap_or("").to_string();
    let name_raw = str_field(p, "name").unwrap_or("");
    let (name, args): (String, HashMap<String, Value>) = match ptype {
        "function_call" => {
            let args = match p.get("arguments") {
                Some(Value::String(s)) => serde_json::from_str::<Value>(s)
                    .ok()
                    .and_then(|v| object_map(&v))
                    .unwrap_or_else(|| single_arg("input", Value::String(s.clone()))),
                Some(obj @ Value::Object(_)) => object_map(obj).unwrap_or_default(),
                _ => HashMap::new(),
            };
            (non_empty(name_raw, "tool"), args)
        }
        "custom_tool_call" => {
            let input = str_field(p, "input").unwrap_or("").to_string();
            (
                non_empty(name_raw, "tool"),
                single_arg("input", Value::String(input)),
            )
        }
        "local_shell_call" => {
            let command = p
                .get("action")
                .and_then(|a| a.get("command"))
                .map(|c| match c {
                    Value::Array(parts) => parts
                        .iter()
                        .filter_map(Value::as_str)
                        .collect::<Vec<_>>()
                        .join(" "),
                    Value::String(s) => s.clone(),
                    _ => String::new(),
                })
                .unwrap_or_default();
            (
                "shell".to_string(),
                single_arg("command", Value::String(command)),
            )
        }
        _ => return None,
    };
    let target_path = if name == "apply_patch" {
        let input = args.get("input").and_then(Value::as_str).unwrap_or("");
        parse_patch(input, cwd).first().map(|f| f.path.clone())
    } else {
        [
            "file_path",
            "notebook_path",
            "path",
            "image_path",
            "image_url",
        ]
        .iter()
        .find_map(|k| args.get(*k).and_then(Value::as_str))
        .filter(|raw| !raw.starts_with("data:"))
        .map(|raw| images::local_path(raw, cwd).unwrap_or_else(|| raw.to_owned()))
    };
    let summary_label = if name == "apply_patch" {
        let files = parse_patch(args.get("input").and_then(Value::as_str).unwrap_or(""), cwd);
        match files.first() {
            Some(first) => format!("Sửa {} file: {}", files.len(), file_name_of(&first.path)),
            None => "apply_patch".to_string(),
        }
    } else {
        summary_of(&name, &args)
    };
    Some(ToolCallInfo {
        name,
        args,
        summary_label,
        target_path,
        repo_tag: String::new(),
        tool_use_id: call_id,
        result_brief: String::new(),
        image_urls: Vec::new(),
    })
}

fn non_empty(s: &str, fallback: &str) -> String {
    if s.trim().is_empty() {
        fallback.to_string()
    } else {
        s.to_string()
    }
}

fn single_arg(key: &str, value: Value) -> HashMap<String, Value> {
    let mut m = HashMap::new();
    m.insert(key.to_string(), value);
    m
}

fn object_map(v: &Value) -> Option<HashMap<String, Value>> {
    v.as_object()
        .map(|o| o.iter().map(|(k, v)| (k.clone(), v.clone())).collect())
}

fn summary_of(name: &str, args: &HashMap<String, Value>) -> String {
    for key in ["command", "cmd", "query", "file_path", "path", "input"] {
        let text = match args.get(key) {
            Some(Value::String(s)) => s.as_str(),
            Some(Value::Array(parts)) => {
                let joined: Vec<&str> = parts.iter().filter_map(Value::as_str).collect();
                if joined.is_empty() {
                    continue;
                }
                return format!("{name}: {}", short(&joined.join(" "), 120));
            }
            _ => continue,
        };
        let first = text.trim().lines().next().unwrap_or("").trim();
        if !first.is_empty() {
            return format!("{name}: {}", short(first, 120));
        }
    }
    name.to_string()
}

fn file_name_of(path: &str) -> &str {
    Path::new(path)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(path)
}

fn repo_name_of(cwd: &str) -> String {
    Path::new(cwd)
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("")
        .to_string()
}

// ---------------------------------------------------------------------------
// apply_patch: file đã sửa và số dòng +/-
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
struct PatchFile {
    path: String,
    action: &'static str,
    added: usize,
    removed: usize,
    preview: String,
}

fn resolve_path(rest: &str, cwd: &str) -> String {
    let rest = rest.trim();
    if rest.starts_with('/') || cwd.is_empty() {
        return rest.to_string();
    }
    Path::new(cwd).join(rest).display().to_string()
}

/// Phân tích nội dung `apply_patch` (`*** Add File:` / `*** Update File:` / `*** Delete File:` / `*** Move to:`)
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
        } else if line.starts_with("*** ") {
            continue;
        } else if let Some(f) = current.as_mut() {
            if line.starts_with('+') {
                f.added += 1;
            } else if line.starts_with('-') {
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

/// Ghi nhận tệp đã sửa và lệnh shell của một bước (chỉ dựa trên bước vừa dựng)
fn record_side_effects(st: &mut CodexState, step: &AgentStep) {
    for call in &step.tool_calls {
        if call.name == "apply_patch" {
            let input = call.args.get("input").and_then(Value::as_str).unwrap_or("");
            for f in parse_patch(input, &st.cwd) {
                st.files.push(FileTouchRecord {
                    path: f.path,
                    action: f.action.to_string(),
                    repo: repo_name_of(&st.cwd),
                    agent_name: step.agent_name.clone(),
                    step_index: step.step_index,
                    timestamp: step.created_at.clone(),
                    added_lines: f.added,
                    removed_lines: f.removed,
                    diff_preview: f.preview,
                    source: String::new(),
                });
            }
        } else if matches!(
            call.name.as_str(),
            "shell" | "exec_command" | "shell_command"
        ) {
            let command = call
                .args
                .get("command")
                .or_else(|| call.args.get("cmd"))
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            if command.trim().is_empty() {
                continue;
            }
            st.commands.push(CommandExecutionRecord {
                summary: short(&command, 120),
                command_line: command,
                agent_name: step.agent_name.clone(),
                step_index: step.step_index,
                timestamp: step.created_at.clone(),
                output_preview: String::new(),
                // Rollout không ghi mã thoát vào bước gọi: không suy ra được, mặc định thành công
                is_success: true,
            });
        }
    }
}

// ---------------------------------------------------------------------------
// Trạng thái và metadata session
// ---------------------------------------------------------------------------

/// Trạng thái suy ra từ cấu trúc rollout (không tính lượt đang chạy trong muop; xem `apply_live`)
fn derive_status(st: &CodexState) -> (&'static str, Option<String>) {
    if st.open_turn.is_some() {
        if !st.turn_error.is_empty() {
            return ("error", Some(st.turn_error.clone()));
        }
        return (
            "interrupted",
            Some("Lượt Codex chưa hoàn tất: rollout dừng trước sự kiện kết thúc lượt.".to_string()),
        );
    }
    if !st.turn_error.is_empty() {
        return ("error", Some(st.turn_error.clone()));
    }
    match st.last_turn_status.as_str() {
        "interrupted" => (
            "interrupted",
            Some(if st.interrupted_reason.is_empty() {
                "Lượt Codex đã bị dừng.".to_string()
            } else {
                st.interrupted_reason.clone()
            }),
        ),
        _ => ("completed", None),
    }
}

fn title_of(first: &str) -> String {
    let line = first
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .unwrap_or("");
    if line.is_empty() {
        return "Phiên Codex".to_string();
    }
    let mut title = short(line, TITLE_CHARS);
    if line.chars().count() > TITLE_CHARS {
        title.push('…');
    }
    title
}

fn project_name_of(cwd: &str) -> String {
    Path::new(cwd)
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("(không rõ project)")
        .to_string()
}

/// Session không có bước (chỉ metadata) không đưa vào danh sách; hàm này dựng metadata từ trạng thái.
fn session_from_state(id: &str, st: &CodexState) -> ConversationSession {
    let (status, reason) = derive_status(st);
    let created_at = if st.created_at.is_empty() {
        st.last_ts.clone()
    } else {
        st.created_at.clone()
    };
    let updated_at = if st.last_ts.is_empty() {
        created_at.clone()
    } else {
        st.last_ts.clone()
    };
    ConversationSession {
        id: id.to_string(),
        title: title_of(&st.first_user_text),
        created_at,
        updated_at,
        status: status.to_string(),
        current_phase: status.to_string(),
        steps: Vec::new(),
        subagent_lanes: Vec::new(),
        lanes_loaded: true,
        files_touched: st.files.clone(),
        commands_run: st.commands.clone(),
        total_input_tokens: st.total_in,
        total_output_tokens: st.total_out,
        total_cache_tokens: st.total_cache,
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

/// Áp project được gán thủ công (`conversation_projects`) và trạng thái đang chạy từ muop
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
// Đồng bộ chỉ mục với file và đọc bước
// ---------------------------------------------------------------------------

/// Đồng bộ chỉ mục của một rollout. Không đổi gì nếu dấu vết file còn khớp.
fn sync(id: &str, path: &Path, fp: (u64, u64)) -> Option<()> {
    let _guard = SYNC_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let key = fp_key(fp);
    if crate::infra::store::transcript_meta_get(KIND, id).is_some_and(|(stored, _)| stored == key) {
        return Some(());
    }
    let mut reset = true;
    let mut st = CodexState::default();
    if let Some(saved) = load_state(id) {
        // Chỉ tiếp tục khi file chỉ được nối thêm (không ngắn hơn phần đã xử lý)
        if saved.index_version == INDEX_VERSION
            && saved.indexed_bytes < fp.1
            && crate::conversation_sync::can_append(path, saved.indexed_bytes, &saved.indexed_tail)
        {
            st = saved;
            reset = false;
        }
    }
    st.index_version = INDEX_VERSION;
    let mut file = File::open(path).ok()?;
    file.seek(SeekFrom::Start(st.indexed_bytes)).ok()?;
    let base = st.indexed_bytes;
    let rows = index_reader(&mut st, std::io::BufReader::new(file), base);
    if reset {
        st.sync_epoch = uuid::Uuid::new_v4().to_string();
    }
    st.indexed_tail = crate::conversation_sync::index_tail(path, st.indexed_bytes)?;
    let session = session_from_state(id, &st);
    let meta = CodexMeta {
        session,
        steps_count: st.steps_count,
    };
    let meta_json = serde_json::to_string(&meta).ok()?;
    let state_json = serde_json::to_string(&st).ok()?;
    crate::infra::store::codex_sync_write(id, &key, &meta_json, &state_json, &rows, reset)
        .then_some(())
}

fn read_line_at(file: &mut File, offset: u64, len: usize) -> Option<Vec<u8>> {
    file.seek(SeekFrom::Start(offset)).ok()?;
    let mut buf = vec![0u8; len];
    file.read_exact(&mut buf).ok()?;
    Some(buf)
}

/// Dựng bước từ các dòng chỉ mục, gắn kết quả tool theo `call_id`.
/// `read_at(offset, len)` đọc đúng một dòng JSON trong file.
fn steps_for_rows(
    st: &CodexState,
    rows: &[Row],
    mut read_at: impl FnMut(u64, usize) -> Option<Vec<u8>>,
) -> Vec<AgentStep> {
    let results: HashMap<&str, &str> = st
        .tool_results
        .iter()
        .map(|(k, v)| (k.as_str(), v.as_str()))
        .collect();
    let mut steps = Vec::with_capacity(rows.len());
    for (idx, offset, len, model, effort) in rows {
        let Some(bytes) = read_at(*offset as u64, *len as usize) else {
            continue;
        };
        let Ok(v) = serde_json::from_slice::<Value>(&bytes) else {
            continue;
        };
        let Some(mut step) = build_step(&v, *idx as usize, model, &st.cwd) else {
            continue;
        };
        st.images.attach(&mut step, &st.session_id);
        step.model_effort.clone_from(effort);
        if let Some(&(inp, out, cache)) = st.step_tokens.get(&step.step_index) {
            step.input_tokens = inp;
            step.output_tokens = out;
            step.cache_read_tokens = cache;
        }
        for call in step.tool_calls.iter_mut() {
            if call.tool_use_id.is_empty() {
                continue;
            }
            if let Some(brief) = results.get(call.tool_use_id.as_str()) {
                call.result_brief = (*brief).to_string();
            }
        }
        steps.push(step);
    }
    steps
}

/// Các bước của một rollout đã đồng bộ, lấy `limit` bước ngay trước `before` (hoặc `limit` bước cuối)
fn read_steps(
    id: &str,
    path: &Path,
    st: &CodexState,
    before: Option<usize>,
    limit: usize,
) -> Vec<AgentStep> {
    let rows = crate::infra::store::codex_line_rows(id, before.map(|b| b as i64), limit);
    let Ok(mut file) = File::open(path) else {
        return Vec::new();
    };
    steps_for_rows(st, &rows, |offset, len| {
        read_line_at(&mut file, offset, len)
    })
}

// ---------------------------------------------------------------------------
// API cho scanner
// ---------------------------------------------------------------------------

/// Danh sách session Codex (có bước cho phiên đang chạy và phiên mới nhất, như Claude)
pub fn scan_sessions(active: &HashMap<String, ChatTurnStreamState>) -> Vec<ConversationSession> {
    let files = rollout_files();
    let on_disk: HashSet<String> = files.iter().map(|f| f.id.clone()).collect();
    crate::infra::store::transcript_meta_prune(KIND, &on_disk);

    let mut indexed: Vec<(String, PathBuf, ConversationSession)> = Vec::new();
    for f in files {
        if sync(&f.id, &f.path, f.fp).is_none() {
            continue;
        }
        let Some(meta) = load_meta(&f.id) else {
            continue;
        };
        if meta.steps_count == 0 {
            continue;
        }
        indexed.push((f.id, f.path, meta.session));
    }
    let newest = indexed
        .iter()
        .max_by(|a, b| a.2.updated_at.cmp(&b.2.updated_at))
        .map(|x| x.0.clone());

    indexed
        .into_iter()
        .map(|(id, path, mut session)| {
            let running = active.get(&id).is_some_and(|s| s.is_running);
            if running || newest.as_deref() == Some(id.as_str()) {
                session.steps = tail_steps(&id, &path, TAIL_STEPS);
            }
            finish_session(&id, session, active)
        })
        .collect()
}

fn tail_steps(id: &str, path: &Path, limit: usize) -> Vec<AgentStep> {
    match load_state(id) {
        Some(st) => read_steps(id, path, &st, None, limit),
        None => Vec::new(),
    }
}

/// Mức suy luận gần nhất đọc được từ `turn_context.payload.effort` của rollout Codex.
pub fn session_effort(session_id: &str) -> String {
    load_state(session_id).map(|s| s.effort).unwrap_or_default()
}

/// Chi tiết một session (kèm `TAIL_STEPS` bước cuối). None nếu không phải rollout Codex.
pub fn get_session(
    session_id: &str,
    active: &HashMap<String, ChatTurnStreamState>,
) -> Option<ConversationSession> {
    let path = path_of(session_id)?;
    let fp = fingerprint(&path)?;
    sync(session_id, &path, fp)?;
    let meta = load_meta(session_id)?;
    let mut session = meta.session;
    session.steps = tail_steps(session_id, &path, TAIL_STEPS);
    Some(finish_session(session_id, session, active))
}

/// Phân trang bước: `limit` bước ngay trước `before_step` (hoặc `limit` bước cuối). None nếu không phải Codex.
pub fn get_steps_page(
    session_id: &str,
    before_step: Option<usize>,
    limit: usize,
) -> Option<SessionStepsPageResponse> {
    let path = path_of(session_id)?;
    let fp = fingerprint(&path)?;
    sync(session_id, &path, fp)?;
    let meta = load_meta(session_id)?;
    let st = load_state(session_id)?;
    let steps = read_steps(session_id, &path, &st, before_step, limit);
    let earliest = steps.first().map_or(0, |s| s.step_index);
    Some(SessionStepsPageResponse {
        session_id: session_id.to_string(),
        steps,
        has_more: earliest > 0,
        earliest_step_index: earliest,
        total_steps: meta.steps_count,
    })
}

/// Kết quả so sánh rollout giữa hai lần quét (dùng cho watcher)
#[derive(Debug, Default)]
pub struct CodexChanges {
    /// Session mới hoặc đã đổi
    pub changed_ids: Vec<String>,
    /// Session đã bị xóa khỏi đĩa
    pub removed_ids: Vec<String>,
    /// Có session mới xuất hiện
    pub added: bool,
}

/// So sánh fingerprint các rollout với lần trước (lưu trong `fingerprints`)
pub fn detect_changes(fingerprints: &mut HashMap<String, (u64, u64)>) -> CodexChanges {
    detect_changes_in(rollout_files(), fingerprints)
}

fn detect_changes_in(
    files: Vec<RolloutFile>,
    fingerprints: &mut HashMap<String, (u64, u64)>,
) -> CodexChanges {
    let mut changes = CodexChanges::default();
    let mut seen: HashSet<String> = HashSet::new();
    for f in files {
        match fingerprints.get(&f.id) {
            Some(prev) if *prev == f.fp => {}
            Some(_) => changes.changed_ids.push(f.id.clone()),
            None => {
                changes.added = true;
                changes.changed_ids.push(f.id.clone());
            }
        }
        seen.insert(f.id.clone());
        fingerprints.insert(f.id, f.fp);
    }
    let removed: Vec<String> = fingerprints
        .keys()
        .filter(|id| !seen.contains(*id))
        .cloned()
        .collect();
    if !removed.is_empty() {
        fingerprints.retain(|id, _| seen.contains(id));
        changes.removed_ids = removed;
    }
    changes
}

#[cfg(test)]
mod tests {
    use super::*;

    const ID: &str = "01a29d4c-34dd-7771-be86-4163df6ed0e6";

    /// Rollout tổng hợp (không có nội dung thật): hai lượt, lượt đầu có tool, lượt hai bị dừng.
    fn fixture() -> String {
        let lines = [
            r#"{"timestamp":"2026-12-22T10:00:00.000Z","type":"session_meta","payload":{"id":"01a29d4c-34dd-7771-be86-4163df6ed0e6","timestamp":"2026-12-22T10:00:00.000Z","cwd":"/work/demo","cli_version":"0.1.0","originator":"codex_test"}}"#,
            r#"{"timestamp":"2026-12-22T10:00:01.000Z","type":"turn_context","payload":{"turn_id":"t1","cwd":"/work/demo","model":"model-a","effort":"high"}}"#,
            r#"{"timestamp":"2026-12-22T10:00:01.100Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t1","model_context_window":1000}}"#,
            r#"{"timestamp":"2026-12-22T10:00:01.200Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"AGENTS.md context"}]}}"#,
            r#"{"timestamp":"2026-12-22T10:00:01.300Z","type":"event_msg","payload":{"type":"user_message","message":"Sửa lỗi build đi\nchi tiết","images":[],"local_images":[]}}"#,
            r#"{"timestamp":"2026-12-22T10:00:02.000Z","type":"response_item","payload":{"type":"reasoning","summary":[{"type":"summary_text","text":"Cần đọc file trước"}],"content":null}}"#,
            r#"{"timestamp":"2026-12-22T10:00:02.500Z","type":"response_item","payload":{"type":"message","role":"assistant","phase":"commentary","content":[{"type":"output_text","text":"Tôi sẽ kiểm tra."}]}}"#,
            r#"{"timestamp":"2026-12-22T10:00:03.000Z","type":"response_item","payload":{"type":"local_shell_call","call_id":"c1","status":"completed","action":{"type":"exec","command":["ls","-la"]}}}"#,
            r#"{"timestamp":"2026-12-22T10:00:03.500Z","type":"response_item","payload":{"type":"local_shell_call_output","call_id":"c1","output":"{\"output\":\"total 0\\n\",\"metadata\":{\"exit_code\":0}}"}}"#,
            r#"{"timestamp":"2026-12-22T10:00:04.000Z","type":"response_item","payload":{"type":"custom_tool_call","call_id":"c2","name":"apply_patch","status":"completed","input":"*** Begin Patch\n*** Update File: src/main.rs\n@@\n-old line\n+new line\n+another\n*** Add File: notes/new.txt\n+hello\n*** Delete File: old.txt\n*** End Patch"}}"#,
            r#"{"timestamp":"2026-12-22T10:00:04.500Z","type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"c2","output":[{"type":"input_text","text":"Patch applied"}]}}"#,
            r#"{"timestamp":"2026-12-22T10:00:04.600Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":500,"cached_input_tokens":100,"output_tokens":40,"reasoning_output_tokens":0,"total_tokens":540},"last_token_usage":{"input_tokens":300,"cached_input_tokens":100,"output_tokens":20,"reasoning_output_tokens":0,"total_tokens":320},"model_context_window":1000}}}"#,
            r#"{"timestamp":"2026-12-22T10:00:05.000Z","type":"response_item","payload":{"type":"message","role":"assistant","phase":"final_answer","content":[{"type":"output_text","text":"Đã sửa xong."}]}}"#,
            r#"{"timestamp":"2026-12-22T10:00:05.100Z","type":"event_msg","payload":{"type":"agent_message","message":"Đã sửa xong.","phase":"final_answer"}}"#,
            r#"{"timestamp":"2026-12-22T10:00:05.200Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","last_agent_message":"Đã sửa xong.","duration_ms":5000}}"#,
            r#"{"timestamp":"2026-12-22T10:01:00.000Z","type":"turn_context","payload":{"turn_id":"t2","cwd":"/work/demo","model":"model-b"}}"#,
            r#"{"timestamp":"2026-12-22T10:01:00.100Z","type":"event_msg","payload":{"type":"task_started","turn_id":"t2"}}"#,
            r#"{"timestamp":"2026-12-22T10:01:00.200Z","type":"event_msg","payload":{"type":"user_message","message":"Chạy tiếp","images":[],"local_images":[]}}"#,
            r#"{"timestamp":"2026-12-22T10:01:02.000Z","type":"event_msg","payload":{"type":"turn_aborted","turn_id":"t2","reason":"interrupted"}}"#,
        ];
        let mut out = String::new();
        for l in lines {
            out.push_str(l);
            out.push('\n');
        }
        out
    }

    fn full_state(data: &[u8]) -> (CodexState, Vec<Row>) {
        let mut st = CodexState::default();
        st.index_version = INDEX_VERSION;
        let rows = index_reader(&mut st, data, 0);
        (st, rows)
    }

    /// Codex 0.179 ghi tin người dùng thành `item_completed` + `UserMessage` (không còn `user_message`).
    #[test]
    fn user_message_item_completed_becomes_user_step() {
        let line: Value = serde_json::from_str(
            r#"{"timestamp":"2026-12-22T11:42:33.854Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","id":"u1","content":[{"type":"text","text":"Dòng một","text_elements":[]},{"type":"text","text":"Dòng hai"},{"type":"image","image_url":"x"}]}}}"#,
        )
        .unwrap();
        let step = build_step(&line, 3, "model-a", "/work/demo").expect("phải dựng được bước");
        assert_eq!(step.step_type, "USER_INPUT");
        assert_eq!(step.content, "Dòng một\nDòng hai");
        assert_eq!(step.image_count, 1);

        // Mục hoàn tất không phải UserMessage không tạo bước người dùng
        let agent: Value = serde_json::from_str(
            r#"{"timestamp":"2026-12-22T11:42:34.000Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","id":"a1","content":[{"type":"text","text":"ok"}]}}}"#,
        )
        .unwrap();
        assert!(user_message_of(&agent["payload"], "item_completed").is_none());
    }

    #[test]
    fn session_id_comes_from_file_name() {
        let p =
            Path::new("/x/rollout-2026-12-22T17-29-06-01a29d4c-34dd-7771-be86-4163df6ed0e6.jsonl");
        assert_eq!(session_id_from_file_name(p).as_deref(), Some(ID));
        let bad = Path::new("/x/rollout-2026-12-22T17-29-06-not-a-uuid-here-at-all-xxxxxxx.jsonl");
        assert_eq!(session_id_from_file_name(bad), None);
        assert_eq!(session_id_from_file_name(Path::new("/x/other.jsonl")), None);
    }

    #[test]
    fn full_index_builds_steps_in_order() {
        let data = fixture();
        let (st, rows) = full_state(data.as_bytes());
        let steps = steps_for_rows(&st, &rows, |off, len| {
            Some(data.as_bytes()[off as usize..off as usize + len].to_vec())
        });
        let kinds: Vec<(&str, &str)> = steps
            .iter()
            .map(|s| (s.step_type.as_str(), s.agent_name.as_str()))
            .collect();
        assert_eq!(
            kinds,
            vec![
                ("USER_INPUT", "user"),
                ("PLANNER_RESPONSE", "Coordinator"), // reasoning
                ("PLANNER_RESPONSE", "Coordinator"), // assistant commentary
                ("PLANNER_RESPONSE", "Coordinator"), // local shell
                ("PLANNER_RESPONSE", "Coordinator"), // apply_patch
                ("PLANNER_RESPONSE", "Coordinator"), // final answer
                ("USER_INPUT", "user"),
                ("SYSTEM_MESSAGE", "system"),
            ]
        );
        assert_eq!(
            steps.iter().map(|s| s.step_index).collect::<Vec<_>>(),
            (0..8).collect::<Vec<_>>()
        );
        assert_eq!(steps[0].content, "Sửa lỗi build đi\nchi tiết");
        assert_eq!(steps[1].thinking, "Cần đọc file trước");
        assert_eq!(steps[1].model, "model-a");
        assert_eq!(steps[6].model, "");
        assert_eq!(steps[7].content, "Lượt đã bị dừng: interrupted");
        assert_eq!(steps[3].tool_calls[0].name, "shell");
        assert_eq!(steps[3].tool_calls[0].args["command"], "ls -la");
        assert_eq!(steps[3].tool_calls[0].tool_use_id, "c1");
        assert_eq!(steps[4].tool_calls[0].name, "apply_patch");
        assert_eq!(
            steps[4].tool_calls[0].target_path.as_deref(),
            Some("/work/demo/src/main.rs")
        );
        assert_eq!(steps[5].model, "model-a");
        assert_eq!(steps[5].model_effort, "high");
        assert_eq!(rows[5].4, "high");
        assert!(steps[6].model_effort.is_empty());
        assert_eq!(steps[5].content, "Đã sửa xong.");
        // Model của lượt hai không lẫn vào lượt một
        assert_eq!(steps[6].step_type, "USER_INPUT");
    }

    #[test]
    fn model_effort_is_snapshotted_for_each_response() {
        let data = [
            r#"{"type":"turn_context","payload":{"model":"gpt-6.2-sol","effort":"high"}}"#,
            r#"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"first"}]}}"#,
            r#"{"type":"turn_context","payload":{"model":"gpt-6.2-sol","effort":"medium"}}"#,
            r#"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"second"}]}}"#,
            r#"{"type":"turn_context","payload":{"model":"gpt-6.2-sol"}}"#,
            r#"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"third"}]}}"#,
        ].join("\n") + "\n";
        let (st, rows) = full_state(data.as_bytes());
        let steps = steps_for_rows(&st, &rows[1..], |off, len| {
            Some(data.as_bytes()[off as usize..off as usize + len].to_vec())
        });
        assert_eq!(
            rows.iter().map(|r| r.4.as_str()).collect::<Vec<_>>(),
            ["high", "medium", ""]
        );
        assert_eq!(steps[0].model, "gpt-6.2-sol");
        assert_eq!(steps[0].model_effort, "medium");
        assert!(steps[1].model_effort.is_empty());
    }

    #[test]
    fn tool_results_attach_to_calls_and_side_effects_recorded() {
        let data = fixture();
        let (st, rows) = full_state(data.as_bytes());
        let steps = steps_for_rows(&st, &rows, |off, len| {
            Some(data.as_bytes()[off as usize..off as usize + len].to_vec())
        });
        assert_eq!(
            steps[3].tool_calls[0].result_brief,
            brief_tool_result("{\"output\":\"total 0\\n\",\"metadata\":{\"exit_code\":0}}")
        );
        assert_eq!(steps[4].tool_calls[0].result_brief, "Patch applied");
        assert_eq!(st.files.len(), 3);
        assert_eq!(st.files[0].action, "modified");
        assert_eq!(st.files[0].added_lines, 2);
        assert_eq!(st.files[0].removed_lines, 1);
        assert_eq!(st.files[1].action, "created");
        assert_eq!(st.files[2].action, "deleted");
        assert_eq!(st.commands.len(), 1);
        assert_eq!(st.commands[0].command_line, "ls -la");
    }

    #[test]
    fn session_metadata_and_status() {
        let data = fixture();
        let (st, _) = full_state(data.as_bytes());
        let s = session_from_state(ID, &st);
        assert_eq!(s.title, "Sửa lỗi build đi");
        assert_eq!(s.source, SOURCE);
        assert_eq!(s.project_name, "demo");
        assert_eq!(s.project_path, "/work/demo");
        assert_eq!(s.status, "interrupted");
        assert!(s.is_interrupted);
        assert_eq!(s.total_input_tokens, 500);
        assert_eq!(s.total_cache_tokens, 100);
        assert_eq!(s.context_tokens, 300);
        // token_count nằm trong lượt một (model-a); lượt hai không có token_count
        assert_eq!(s.context_model, "codex:model-a");
        assert_eq!(s.created_at, "2026-12-22T10:00:00.000Z");
        assert_eq!(s.updated_at, "2026-12-22T10:01:02.000Z");
    }

    #[test]
    fn completed_session_without_trailing_turn_is_completed() {
        let data = fixture();
        let cut = data.find("\"model-b\"").unwrap();
        let line_start = data[..cut].rfind('\n').unwrap();
        let (st, _) = full_state(&data.as_bytes()[..line_start + 1]);
        let s = session_from_state(ID, &st);
        assert_eq!(s.status, "completed");
        assert!(!s.is_interrupted);
    }

    #[test]
    fn incremental_index_matches_full_index_at_every_cut() {
        let data = fixture();
        let bytes = data.as_bytes();
        let (full, full_rows) = full_state(bytes);
        let full_json = serde_json::to_string(&full).unwrap();
        let full_steps = steps_for_rows(&full, &full_rows, |off, len| {
            Some(bytes[off as usize..off as usize + len].to_vec())
        });
        for cut in 0..=bytes.len() {
            // Lần một: file bị cắt tại `cut` (có thể giữa một dòng)
            let mut st = CodexState::default();
            st.index_version = INDEX_VERSION;
            let mut rows = index_reader(&mut st, &bytes[..cut], 0);
            // Lần hai: file đầy đủ, chỉ đọc phần byte mới như `sync`
            let base = st.indexed_bytes;
            rows.extend(index_reader(&mut st, &bytes[base as usize..], base));
            assert_eq!(serde_json::to_string(&st).unwrap(), full_json, "cut {cut}");
            assert_eq!(rows, full_rows, "cut {cut}");
            let steps = steps_for_rows(&st, &rows, |off, len| {
                Some(bytes[off as usize..off as usize + len].to_vec())
            });
            assert_eq!(
                serde_json::to_string(&steps).unwrap(),
                serde_json::to_string(&full_steps).unwrap(),
                "cut {cut}"
            );
        }
    }

    #[test]
    fn partial_last_line_is_not_consumed() {
        let data = fixture();
        let bytes = data.as_bytes();
        let cut = bytes.len() - 10;
        let mut st = CodexState::default();
        st.index_version = INDEX_VERSION;
        index_reader(&mut st, &bytes[..cut], 0);
        assert!(st.indexed_bytes < cut as u64);
        assert_eq!(bytes[st.indexed_bytes as usize - 1], b'\n');
    }

    fn temp_root(tag: &str) -> PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!(
            "codex-rollout-{tag}-{}-{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn scan_keeps_newest_file_per_id_and_skips_other_names() {
        let root = temp_root("scan");
        let old_day = root.join("2026/12/22");
        let new_day = root.join("2026/12/23");
        fs::create_dir_all(&old_day).unwrap();
        fs::create_dir_all(&new_day).unwrap();
        fs::write(
            old_day.join(format!("rollout-2026-12-22T10-00-00-{ID}.jsonl")),
            "a",
        )
        .unwrap();
        fs::write(
            new_day.join(format!("rollout-2026-12-23T10-00-00-{ID}.jsonl")),
            "bigger",
        )
        .unwrap();
        fs::write(old_day.join("notes.txt"), "x").unwrap();
        fs::write(
            old_day.join("rollout-2026-12-22T10-00-00-not-a-session-id.jsonl"),
            "x",
        )
        .unwrap();
        let files = scan_rollouts(&root);
        assert_eq!(files.len(), 1);
        assert_eq!(files[0].id, ID);
        assert!(files[0].path.starts_with(&new_day));
        assert_eq!(files[0].fp.1, "bigger".len() as u64);
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn detect_changes_reports_added_changed_and_removed() {
        let file = |fp: (u64, u64)| RolloutFile {
            id: ID.to_string(),
            path: PathBuf::new(),
            fp,
        };
        let mut fps: HashMap<String, (u64, u64)> = HashMap::new();
        let first = detect_changes_in(vec![file((1, 10))], &mut fps);
        assert!(first.added);
        assert_eq!(first.changed_ids, vec![ID.to_string()]);
        let same = detect_changes_in(vec![file((1, 10))], &mut fps);
        assert!(!same.added && same.changed_ids.is_empty() && same.removed_ids.is_empty());
        let grown = detect_changes_in(vec![file((2, 12))], &mut fps);
        assert!(!grown.added);
        assert_eq!(grown.changed_ids, vec![ID.to_string()]);
        let gone = detect_changes_in(Vec::new(), &mut fps);
        assert_eq!(gone.removed_ids, vec![ID.to_string()]);
        assert!(fps.is_empty());
    }

    #[test]
    fn parse_patch_counts_lines_per_file() {
        let files = parse_patch(
            "*** Begin Patch\n*** Add File: a.txt\n+x\n+y\n*** Move to: b.txt\n*** End Patch",
            "/w",
        );
        assert_eq!(files.len(), 1);
        assert_eq!(files[0].path, "/w/b.txt");
        assert_eq!(files[0].action, "created");
        assert_eq!(files[0].added, 2);
    }

    #[test]
    fn extracts_effort_and_meaningful_vietnamese_titles_for_codex_steps() {
        let data = fixture();
        let (st, rows) = full_state(data.as_bytes());
        // Lượt cuối (model-b) không khai báo effort nên trạng thái hiện tại rỗng,
        // còn bước của lượt đầu giữ đúng effort của chính nó.
        assert_eq!(st.effort, "");
        let bytes = data.as_bytes();
        let steps = steps_for_rows(&st, &rows, |off, len| {
            Some(bytes[off as usize..off as usize + len].to_vec())
        });
        assert_eq!(steps[5].model_effort, "high");
        assert!(
            steps.iter().any(|s| s.vietnamese_title == "Suy luận"),
            "reasoning step should have Vietnamese title 'Suy luận'"
        );
        assert!(
            steps
                .iter()
                .any(|s| s.vietnamese_title == "Chạy lệnh" && !s.vietnamese_detail.is_empty()),
            "shell/exec step should have Vietnamese title 'Chạy lệnh' and detail"
        );
        assert!(
            steps
                .iter()
                .any(|s| s.vietnamese_title == "Sửa tệp" && !s.vietnamese_detail.is_empty()),
            "apply_patch step should have Vietnamese title 'Sửa tệp' and detail"
        );
    }
}
