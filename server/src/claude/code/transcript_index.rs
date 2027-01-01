//! Chỉ mục và trạng thái tăng dần của transcript Claude Code (JSONL).
//!
//! - `claude_transcript_lines` (SQLite): vị trí byte và token của từng bước (step_index, offset, độ dài).
//!   Chỉ lưu vị trí, không lưu nội dung nên không nhân đôi dữ liệu hội thoại.
//! - `transcript_state` (SQLite): trạng thái parser (token, subagent đã gọi, tệp/lệnh, lượt hiện tại...).
//!   Khi transcript lớn thêm, chỉ đọc đúng phần byte mới và cập nhật trạng thái.
//! - Bước cuối được đọc bằng seek theo chỉ mục khi cần; không giữ trong RAM.
//!
//! Logic từng dòng giữ nguyên như parser cũ (`parse_session_parts`); chỉ khác ở chỗ bước được dựng lại
//! từ dòng JSON khi cần (`build_*_step`) thay vì giữ trong bộ nhớ.

use super::*;
use crate::tool_brief::{brief_tool_result, TOOL_RESULT_BRIEF_CHARS};
use chrono::{DateTime, Utc};
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};

/// Số bước cuối nạp cho session đầy đủ (giống giới hạn snapshot cũ)
pub(super) const TAIL_STEPS: usize = SNAPSHOT_STEP_LIMIT;

/// Trạng thái parser lưu trong SQLite
#[derive(Debug, Clone, Default, serde::Serialize, serde::Deserialize)]
pub(super) struct ClaudeState {
    #[serde(default)]
    sync_epoch: String,
    #[serde(default)]
    indexed_tail: String,
    /// Phiên bản cách dựng chỉ mục ([`INDEX_VERSION`]). Khác hằng số hiện tại thì dựng lại từ đầu
    /// để các dòng trước đây bị bỏ qua (ví dụ đáp án câu hỏi) được đưa vào chỉ mục.
    #[serde(default)]
    pub(super) index_version: u32,
    /// Kết quả tool gần nhất: (tool_use_id, tóm tắt ngắn), giữ tối đa `MAX_TOOL_RESULTS`
    #[serde(default)]
    pub(super) tool_results: Vec<(String, String)>,
    /// Ảnh trong kết quả tool gần nhất: (tool_use_id, uuid dòng chứa kết quả, số ảnh)
    #[serde(default)]
    pub(super) tool_images: Vec<(String, String, usize)>,
    pub(super) indexed_bytes: u64,
    pub(super) steps_count: usize,
    pub(super) is_subagent: bool,
    pub(super) cwd: String,
    pub(super) first_ts: Option<String>,
    pub(super) last_ts: Option<String>,
    pub(super) ai_title: Option<String>,
    pub(super) first_user_text: String,
    pub(super) last_record: Option<LastRecord>,
    /// Boundary và bản tóm tắt có thể được đọc ở hai lần đồng bộ khác nhau.
    #[serde(default)]
    manual_compact_pending: bool,
    pub(super) total_in: u64,
    pub(super) total_out: u64,
    pub(super) total_cache: u64,
    pub(super) context_tokens: u64,
    pub(super) context_model: String,
    pub(super) counted_message_ids: HashSet<String>,
    pub(super) spawns: Vec<SpawnedAgent>,
    pub(super) turn_spawn_start: usize,
    pub(super) files: Vec<FileTouchRecord>,
    pub(super) commands: Vec<CommandExecutionRecord>,
    /// Bước Bash đang chờ bước kế tiếp để đóng khoảng thời gian (step_index, thời điểm)
    pub(super) bash_open: Option<(usize, DateTime<Utc>)>,
    /// Tài khoản sandbox (`""` = Main, bỏ qua khi serialize để tương thích hoàn toàn chỉ mục Main cũ).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub(super) account_id: String,
}

/// Metadata session lưu trong SQLite (không có bước, lanes, lệnh)
#[derive(serde::Serialize, serde::Deserialize)]
pub(super) struct ClaudeMeta {
    pub(super) session: ConversationSession,
    pub(super) steps_count: usize,
}

/// Một dòng chỉ mục: (step_index, offset, độ dài, token input, output, cache)
type IndexRow = crate::infra::store::ClaudeLine;

/// Tuần tự hóa đồng bộ: nhiều lần quét song song không ghi chỉ mục trùng nhau
static SYNC_LOCK: Mutex<()> = Mutex::new(());

pub(super) fn session_id_of(path: &Path) -> Option<String> {
    path.file_stem()?.to_str().map(String::from)
}

/// Phiên bản cách dựng chỉ mục transcript Claude. Tăng khi đổi cách đọc dòng (làm chỉ mục cũ không còn đúng).
/// v9: duyệt kế hoạch (`ExitPlanMode`) dựng thành bước người dùng `approved`.
/// v10: bản tóm tắt nén ngữ cảnh (`isCompactSummary`) thành bước SYSTEM_MESSAGE, không còn là USER_INPUT.
/// v12: /compact thủ công là một cặp lệnh và phản hồi, kể cả trong lịch sử cũ.
/// v13: dòng `[Request interrupted by user…]` thành bước SYSTEM_MESSAGE trong lượt AI, không còn là USER_INPUT.
/// v15: tên dự phòng lấy từ tin đầu sau khi gỡ khối `<muop-pm-context>` (PM Mode không còn hiện "Phiên Claude Code").
pub(super) const INDEX_VERSION: u32 = 15;

/// Khóa fingerprint lưu trong metadata. Có phiên bản nên đổi `INDEX_VERSION` làm mọi chỉ mục cũ bị dựng lại.
pub(super) fn fp_key(fp: (u64, u64)) -> String {
    format!("v{}:{}:{}", INDEX_VERSION, fp.0, fp.1)
}

/// Số kết quả tool giữ trong trạng thái (đủ cho các lượt gần nhất)
const MAX_TOOL_RESULTS: usize = 150;
/// Ghi kết quả các tool_result trong một dòng `user` vào trạng thái (giữ `MAX_TOOL_RESULTS` mục mới nhất)
fn record_tool_results(v: &Value, out: &mut Vec<(String, String)>) {
    let Some(Value::Array(blocks)) = v.get("message").and_then(|m| m.get("content")) else {
        return;
    };
    for b in blocks {
        if b.get("type").and_then(|x| x.as_str()) != Some("tool_result") {
            continue;
        }
        let Some(id) = b.get("tool_use_id").and_then(|x| x.as_str()) else {
            continue;
        };
        let content = match b.get("content") {
            Some(Value::String(s)) => s.clone(),
            Some(Value::Array(parts)) => parts
                .iter()
                .filter_map(|p| p.get("text").and_then(|x| x.as_str()))
                .collect::<Vec<_>>()
                .join("\n"),
            _ => String::new(),
        };
        out.push((id.to_string(), brief_tool_result(&content)));
    }
    if out.len() > MAX_TOOL_RESULTS {
        let drop = out.len() - MAX_TOOL_RESULTS;
        out.drain(..drop);
    }
}

/// Số block `image` trong `content` của một tool_result (Claude `Read` ảnh trả ảnh dạng base64)
fn tool_result_image_count(block: &Value) -> usize {
    match block.get("content") {
        Some(Value::Array(parts)) => parts
            .iter()
            .filter(|p| p.get("type").and_then(|x| x.as_str()) == Some("image"))
            .count(),
        _ => 0,
    }
}

/// Ghi vị trí ảnh trong các tool_result của một dòng `user`. Chỉ lưu id và số ảnh,
/// không chép base64 vào SQLite; ảnh được đọc lại từ transcript khi cần.
fn record_tool_images(v: &Value, out: &mut Vec<(String, String, usize)>) {
    let uuid = v.get("uuid").and_then(|x| x.as_str()).unwrap_or("");
    let Some(Value::Array(blocks)) = v.get("message").and_then(|m| m.get("content")) else {
        return;
    };
    if uuid.is_empty() {
        return;
    }
    for b in blocks {
        if b.get("type").and_then(|x| x.as_str()) != Some("tool_result") {
            continue;
        }
        let (Some(id), count) = (
            b.get("tool_use_id").and_then(|x| x.as_str()),
            tool_result_image_count(b),
        ) else {
            continue;
        };
        if count > 0 {
            out.push((id.to_string(), uuid.to_string(), count));
        }
    }
    if out.len() > MAX_TOOL_RESULTS {
        let drop = out.len() - MAX_TOOL_RESULTS;
        out.drain(..drop);
    }
}

/// Gắn URL ảnh của kết quả tool vào đúng tool call (theo tool_use_id)
fn attach_tool_images(
    steps: &mut [AgentStep],
    images: &[(String, String, usize)],
    session_id: &str,
) {
    if images.is_empty() || session_id.is_empty() {
        return;
    }
    for step in steps.iter_mut() {
        for tc in step.tool_calls.iter_mut() {
            if tc.tool_use_id.is_empty() {
                continue;
            }
            let Some((_, uuid, count)) = images.iter().find(|(id, _, _)| *id == tc.tool_use_id)
            else {
                continue;
            };
            tc.image_urls = (0..*count)
                .map(|i| crate::chat::attachments::transcript_attachment_url(session_id, uuid, i))
                .collect();
        }
    }
}

/// Gắn kết quả đã ghi vào các tool call của bước (theo tool_use_id)
fn attach_tool_results(steps: &mut [AgentStep], results: &[(String, String)]) {
    if results.is_empty() {
        return;
    }
    let map: HashMap<&str, &str> = results
        .iter()
        .map(|(id, brief)| (id.as_str(), brief.as_str()))
        .collect();
    for step in steps.iter_mut() {
        for tc in step.tool_calls.iter_mut() {
            if let Some(brief) = map.get(tc.tool_use_id.as_str()) {
                tc.result_brief = (*brief).to_string();
            }
        }
    }
}

fn load_state(db_key: &str) -> Option<ClaudeState> {
    crate::infra::store::transcript_state_get("claude", db_key)
        .and_then(|json| serde_json::from_str::<ClaudeState>(&json).ok())
}

fn parse_ts(s: &str) -> Option<DateTime<Utc>> {
    DateTime::parse_from_rfc3339(s)
        .ok()
        .map(|d| d.with_timezone(&Utc))
}

/// Thư mục project đã phân giải (tên, đường dẫn): ưu tiên bản ghi lúc bắt đầu lượt, sau đó theo cwd.
fn resolve_project(state: &ClaudeState, path: &Path, session_id: &str) -> (String, String) {
    let project_path = if state.cwd.is_empty() {
        path.parent()
            .map(|p| p.to_string_lossy().to_string())
            .unwrap_or_default()
    } else {
        state.cwd.clone()
    };
    let (project_name, project_path) = match crate::infra::store::conversation_project(session_id) {
        Some((name, path)) => (name, path),
        None => (
            Path::new(&project_path)
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or("")
                .to_string(),
            project_path,
        ),
    };
    (project_name, project_path)
}

/// Repo để suy ra thay đổi từ Bash: None khi chưa biết project
fn detection_repo(state: &ClaudeState, path: &Path, session_id: &str) -> Option<String> {
    let (_, project_path) = resolve_project(state, path, session_id);
    if project_path.is_empty() {
        None
    } else {
        Some(project_path)
    }
}

/// Đáp án của tool hỏi người dùng (`AskUserQuestion`) trong dòng `user` ghi sau khi trả lời.
/// Claude không ghi đáp án thành tin nhắn người dùng, chỉ ghi `toolUseResult.answers` (đáp án theo câu hỏi).
/// Dựng lại đúng định dạng tin app gửi (`Trả lời câu hỏi:` + `- <câu hỏi>: <đáp án>`), để bong bóng trả lời
/// khớp với tin đã gửi và đứng đúng vị trí sau câu hỏi trong lịch sử. Không phải dòng đáp án thì rỗng.
fn ask_answer_text(v: &Value) -> String {
    let Some(result) = v.get("toolUseResult") else {
        return String::new();
    };
    let Some(answers) = result.get("answers").and_then(|a| a.as_object()) else {
        return String::new();
    };
    // Thứ tự theo danh sách câu hỏi; không có thì theo thứ tự của đáp án
    let questions: Vec<String> = result
        .get("questions")
        .and_then(|q| q.as_array())
        .map(|qs| {
            qs.iter()
                .filter_map(|q| q.get("question").and_then(|x| x.as_str()))
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect()
        })
        .unwrap_or_else(|| answers.keys().cloned().collect());
    let lines: Vec<String> = questions
        .iter()
        .filter_map(|q| {
            let a = answers.get(q)?.as_str()?.trim();
            (!a.is_empty()).then(|| format!("- {q}: {a}"))
        })
        .collect();
    if lines.is_empty() {
        return String::new();
    }
    format!("Trả lời câu hỏi:\n{}", lines.join("\n"))
}

/// Duyệt kế hoạch (`ExitPlanMode`): sau khi người dùng duyệt, CLI ghi kết quả tool "User has approved your plan…"
/// trong dòng `user`, không ghi thành tin nhắn. Dựng thành tin `approved` như agy (agy duyệt bằng tin nhắn
/// `approved`), để bong bóng duyệt hiện đúng vị trí sau kế hoạch và còn sau khi tải lại. Không phải dòng duyệt thì rỗng.
fn plan_approval_text(v: &Value) -> String {
    const APPROVED: &str = "User has approved your plan";
    let Some(blocks) = v
        .get("message")
        .and_then(|m| m.get("content"))
        .and_then(|c| c.as_array())
    else {
        return String::new();
    };
    let approved = blocks.iter().any(|b| {
        if b.get("type").and_then(|x| x.as_str()) != Some("tool_result") {
            return false;
        }
        let text = match b.get("content") {
            Some(Value::String(s)) => s.clone(),
            Some(Value::Array(parts)) => parts
                .iter()
                .filter_map(|p| p.get("text").and_then(|x| x.as_str()))
                .collect::<Vec<_>>()
                .join("\n"),
            _ => String::new(),
        };
        text.trim_start().starts_with(APPROVED)
    });
    if approved {
        "approved".to_string()
    } else {
        String::new()
    }
}

/// Nội dung text của tin nhắn người dùng (bỏ block tool_result)
fn user_text(msg: &Value) -> String {
    let texts: Vec<String> = match msg.get("content") {
        Some(Value::String(s)) => vec![s.clone()],
        Some(Value::Array(blocks)) => blocks
            .iter()
            .filter(|b| b.get("type").and_then(|x| x.as_str()) == Some("text"))
            .filter_map(|b| b.get("text").and_then(|x| x.as_str()).map(String::from))
            .collect(),
        _ => Vec::new(),
    };
    texts.join("\n").trim().to_string()
}

/// Dòng `user` do Claude ghi khi nén ngữ cảnh (`/compact` hoặc tự nén): nội dung là bản tóm tắt
/// của các lượt trước, không phải tin của người dùng nên không được hiện như bong bóng người dùng.
fn is_compact_summary(v: &Value) -> bool {
    v.get("isCompactSummary")
        .and_then(|x| x.as_bool())
        .unwrap_or(false)
}

/// Dòng `user` Claude CLI tự ghi khi lượt bị ngắt (`[Request interrupted by user]`, hoặc `... for tool use]` khi từ
/// chối một tool như hủy kế hoạch). Không phải tin của người dùng: trả nhãn tiếng Việt để hiện như một hành động
/// của model. Văn bản khác thì `None`.
fn interrupt_marker_label(text: &str) -> Option<&'static str> {
    let t = text.trim();
    if !t.starts_with("[Request interrupted by user") || !t.ends_with(']') {
        return None;
    }
    Some(if t.contains("for tool use") {
        "Yêu cầu bị ngắt: người dùng đã từ chối hoặc hủy thao tác đang chờ."
    } else {
        "Yêu cầu bị ngắt bởi người dùng."
    })
}

/// Bước SYSTEM_MESSAGE báo lượt bị ngắt. Nằm trong lượt AI đang chạy (danh sách hành động), không mở lượt mới.
fn build_interrupt_step(idx: usize, ts_str: String, label: &str) -> AgentStep {
    make_step(
        idx,
        "SYSTEM_MESSAGE",
        "system",
        "system",
        ts_str,
        label.to_string(),
        String::new(),
        Vec::new(),
        0,
        0,
        0,
    )
}

/// Bước SYSTEM_MESSAGE báo đã nén ngữ cảnh. Nằm trong lượt AI đang chạy (danh sách hành động),
/// không mở lượt mới. Không đưa cả bản tóm tắt vào bước để danh sách hành động khỏi quá dài.
fn build_compact_step(idx: usize, ts_str: String) -> AgentStep {
    make_step(
        idx,
        "SYSTEM_MESSAGE",
        "system",
        "system",
        ts_str,
        "Đã nén ngữ cảnh: phiên tiếp tục từ bản tóm tắt của các lượt trước.".to_string(),
        String::new(),
        Vec::new(),
        0,
        0,
        0,
    )
}

/// Khôi phục prompt để sổ gửi ghép đúng clientMessageId theo nội dung và giờ gửi.
fn compact_prompt(text: &str) -> Option<String> {
    let args = text
        .strip_prefix("<command-name>/compact</command-name>")?
        .trim_start()
        .strip_prefix("<command-message>compact</command-message>")?
        .trim_start()
        .strip_prefix("<command-args>")?
        .strip_suffix("</command-args>")?
        .trim();
    Some(if args.is_empty() {
        "/compact".to_string()
    } else {
        format!("/compact {args}")
    })
}

/// Claude ghi cả lệnh và kết quả lệnh cục bộ dưới role user.
fn build_user_step(v: &Value, idx: usize, ts_str: String, session_id: &str) -> Option<AgentStep> {
    if is_compact_summary(v) {
        return Some(build_compact_step(idx, ts_str));
    }
    let msg = v.get("message")?;
    let (mut text, hidden_handoff) =
        crate::chat::attachments::split_handoff_context(&user_text(msg));
    if let Some(label) = interrupt_marker_label(&text) {
        return Some(build_interrupt_step(idx, ts_str, label));
    }
    if let Some(prompt) = compact_prompt(&text) {
        text = prompt;
    } else if text
        .strip_prefix("<local-command-stdout>")
        .and_then(|s| s.strip_suffix("</local-command-stdout>"))
        .map(str::trim)
        == Some("Compacted")
    {
        let mut step = make_step(
            idx,
            "PLANNER_RESPONSE",
            "MODEL",
            "Coordinator",
            ts_str,
            "Đã nén ngữ cảnh.".to_string(),
            String::new(),
            Vec::new(),
            0,
            0,
            0,
        );
        step.provider = "claude-cli".to_string();
        return Some(step);
    }
    if text.is_empty() {
        text = ask_answer_text(v);
    }
    if text.is_empty() {
        text = plan_approval_text(v);
    }
    if text.is_empty() {
        return None;
    }
    let image_count = match msg.get("content") {
        Some(Value::Array(blocks)) => blocks
            .iter()
            .filter(|b| b.get("type").and_then(|x| x.as_str()) == Some("image"))
            .count(),
        _ => 0,
    };
    let mut step = make_step(
        idx,
        "USER_INPUT",
        "USER_EXPLICIT",
        "user",
        ts_str,
        text,
        String::new(),
        Vec::new(),
        0,
        0,
        0,
    );
    step.image_count = image_count;
    step.hidden_pm_context = hidden_handoff;
    let uuid = v.get("uuid").and_then(|x| x.as_str()).unwrap_or("");
    if !uuid.is_empty() && !session_id.is_empty() {
        step.image_urls = (0..image_count)
            .map(|i| crate::chat::attachments::transcript_attachment_url(session_id, uuid, i))
            .collect();
    }
    Some(step)
}

/// Nội dung tin nhắn gửi khi lượt đang chạy. CLI không ghi dòng `user` cho tin này: nó ghi
/// `queue-operation` với `operation: "remove"` và `reason: "absorbed_mid_turn"` kèm `content` (đã kiểm chứng).
fn queued_user_text(v: &Value) -> Option<String> {
    if v.get("type")?.as_str()? != "queue-operation" {
        return None;
    }
    if v.get("operation")?.as_str()? != "remove"
        || v.get("reason")?.as_str()? != "absorbed_mid_turn"
    {
        return None;
    }
    let text = v.get("content")?.as_str()?.trim();
    // Thông báo tác vụ nền không phải tin của người dùng: vào trạng thái lượt (lane), không vào chat
    if text.is_empty() || text.starts_with("<task-notification>") {
        return None;
    }
    Some(text.to_string())
}

/// Thông báo tác vụ nền (`<task-notification>`) lúc được xếp hàng. Mỗi tác vụ luôn có đúng một dòng
/// `enqueue`; dòng `user` và `remove` là bản sao có thể trùng nên không dùng để hiển thị.
fn queued_notification_text(v: &Value) -> Option<String> {
    if v.get("type")?.as_str()? != "queue-operation" || v.get("operation")?.as_str()? != "enqueue" {
        return None;
    }
    let text = v.get("content")?.as_str()?.trim();
    text.starts_with("<task-notification>")
        .then(|| text.to_string())
}

/// Nội dung hiển thị của thông báo tác vụ nền: nhãn trạng thái và phần `<summary>`.
fn notification_content(text: &str) -> String {
    let label = match xml_tag(text, "status") {
        Some("completed") => "Tác vụ nền hoàn tất",
        Some("failed") => "Tác vụ nền lỗi",
        Some("killed") | Some("stopped") => "Tác vụ nền đã dừng",
        _ => "Tác vụ nền",
    };
    match xml_tag(text, "summary") {
        Some(summary) if !summary.is_empty() => format!("{label}: {summary}"),
        _ => label.to_string(),
    }
}

/// Lấy nội dung của thẻ XML đơn giản `<name>…</name>` trong chuỗi
fn xml_tag<'a>(text: &'a str, name: &str) -> Option<&'a str> {
    let open = format!("<{name}>");
    let close = format!("</{name}>");
    let start = text.find(&open)? + open.len();
    let end = text[start..].find(&close)? + start;
    Some(text[start..end].trim())
}

/// Bước SYSTEM_MESSAGE cho thông báo tác vụ nền. Không phải tin người dùng nên không mở lượt mới;
/// nằm trong danh sách hành động của lượt AI đang chạy.
fn build_notification_step(idx: usize, ts_str: String, text: &str) -> AgentStep {
    make_step(
        idx,
        "SYSTEM_MESSAGE",
        "system",
        "system",
        ts_str,
        notification_content(text),
        String::new(),
        Vec::new(),
        0,
        0,
        0,
    )
}

/// Bước cho dòng `queue-operation`: thông báo tác vụ nền, hoặc tin nhắn gom vào lượt đang chạy
fn build_queue_step(v: &Value, idx: usize, ts_str: String) -> Option<AgentStep> {
    if let Some(text) = queued_notification_text(v) {
        return Some(build_notification_step(idx, ts_str, &text));
    }
    build_queued_user_step(v, idx, ts_str)
}

/// Bước USER_INPUT cho tin nhắn gửi khi lượt đang chạy (xem [`queued_user_text`]). Không mở lượt mới.
fn build_queued_user_step(v: &Value, idx: usize, ts_str: String) -> Option<AgentStep> {
    let (text, hidden_handoff) =
        crate::chat::attachments::split_handoff_context(&queued_user_text(v)?);
    if text.is_empty() {
        return None;
    }
    let mut step = make_step(
        idx,
        "USER_INPUT",
        "USER_EXPLICIT",
        "user",
        ts_str,
        text,
        String::new(),
        Vec::new(),
        0,
        0,
        0,
    );
    step.hidden_pm_context = hidden_handoff;
    Some(step)
}

/// Dựng bước PLANNER_RESPONSE từ dòng assistant. None khi không có text, thinking hay tool call.
fn build_assistant_step(
    v: &Value,
    idx: usize,
    ts_str: String,
    inp: u64,
    out: u64,
    cache: u64,
) -> Option<AgentStep> {
    let msg = v.get("message")?;
    let mut text_parts: Vec<String> = Vec::new();
    let mut thinking_parts: Vec<String> = Vec::new();
    let mut tool_calls: Vec<ToolCallInfo> = Vec::new();
    if let Some(Value::Array(blocks)) = msg.get("content") {
        for b in blocks {
            match b.get("type").and_then(|x| x.as_str()).unwrap_or("") {
                "text" => {
                    if let Some(t) = b.get("text").and_then(|x| x.as_str()) {
                        text_parts.push(t.to_string());
                    }
                }
                "thinking" => {
                    if let Some(t) = b.get("thinking").and_then(|x| x.as_str()) {
                        thinking_parts.push(t.to_string());
                    }
                }
                "tool_use" => {
                    let name = b
                        .get("name")
                        .and_then(|x| x.as_str())
                        .unwrap_or("tool")
                        .to_string();
                    let args: HashMap<String, Value> = b
                        .get("input")
                        .and_then(|x| x.as_object())
                        .map(|o| o.iter().map(|(k, v)| (k.clone(), v.clone())).collect())
                        .unwrap_or_default();
                    let target_path = ["file_path", "notebook_path", "path"]
                        .iter()
                        .find_map(|k| args.get(*k).and_then(|x| x.as_str()))
                        .map(String::from);
                    let tool_use_id = b
                        .get("id")
                        .and_then(|x| x.as_str())
                        .unwrap_or("")
                        .to_string();
                    tool_calls.push(ToolCallInfo {
                        summary_label: tool_summary(&name, &args),
                        name,
                        args,
                        target_path,
                        repo_tag: String::new(),
                        tool_use_id,
                        result_brief: String::new(),
                        image_urls: Vec::new(),
                    });
                }
                _ => {}
            }
        }
    }
    if text_parts.is_empty() && thinking_parts.is_empty() && tool_calls.is_empty() {
        return None;
    }
    let model_name = msg
        .get("model")
        .and_then(|x| x.as_str())
        .filter(|m| !m.is_empty() && !m.starts_with('<'))
        .unwrap_or("")
        .to_string();
    let mut step = make_step(
        idx,
        "PLANNER_RESPONSE",
        "MODEL",
        "Coordinator",
        ts_str,
        text_parts.join("\n\n"),
        thinking_parts.join("\n\n"),
        tool_calls,
        inp,
        out,
        cache,
    );
    step.model = model_name;
    if !step.model.is_empty() {
        step.model_effort = ["effort", "perTurnEffort"]
            .into_iter()
            .filter_map(|key| v.get(key).and_then(Value::as_str))
            .map(str::trim)
            .find(|value| !value.is_empty())
            .unwrap_or("")
            .to_string();
    }
    step.provider = "claude-cli".to_string();
    Some(step)
}

/// Đưa một bước mới vào chỉ mục: đóng cửa sổ Bash đang mở bằng bước này, mở cửa sổ mới nếu bước có lệnh Bash,
/// và quét lệnh rm/git rm của bước.
fn push_step(
    state: &mut ClaudeState,
    rows: &mut Vec<IndexRow>,
    step: &AgentStep,
    offset: u64,
    len: usize,
    tokens: (u64, u64, u64),
    repo: Option<&str>,
) {
    let idx = step.step_index;
    rows.push((
        idx as i64,
        offset as i64,
        len as i64,
        tokens.0 as i64,
        tokens.1 as i64,
        tokens.2 as i64,
        step.model.clone(),
        step.model_effort.clone(),
    ));
    state.steps_count = idx + 1;
    let ts = parse_ts(&step.created_at);
    if let Some((prev_idx, prev_start)) = state.bash_open.take() {
        if let Some(repo) = repo {
            detect_bash_window(
                repo,
                prev_idx,
                prev_start,
                ts.unwrap_or_else(Utc::now),
                &mut state.files,
            );
        }
    }
    if step.tool_calls.iter().any(|t| t.name == "Bash") {
        if let Some(start) = ts {
            state.bash_open = Some((idx, start));
        }
    }
    if let Some(repo) = repo {
        detect_bash_deletions_in_step(repo, step, &mut state.files);
    }
}

/// Xử lý các dòng mới của transcript kể từ `state.indexed_bytes`. Chỉ dòng đã kết thúc bằng xuống dòng
/// được tính; dòng dở dang để lần sau. Trả về số byte đã xử lý.
fn advance(
    state: &mut ClaudeState,
    path: &Path,
    session_id: &str,
    rows: &mut Vec<IndexRow>,
) -> Option<u64> {
    let mut file = fs::File::open(path).ok()?;
    file.seek(SeekFrom::Start(state.indexed_bytes)).ok()?;
    let mut reader = BufReader::new(file);
    let start_bytes = state.indexed_bytes;
    let mut offset = state.indexed_bytes;
    let mut buf: Vec<u8> = Vec::new();
    // Repo để suy ra thay đổi Bash: tra cứu một lần cho mỗi lần đồng bộ (không tra DB từng dòng)
    let mut repo_memo: Option<Option<String>> = None;
    loop {
        buf.clear();
        let n = match reader.read_until(b'\n', &mut buf) {
            Ok(0) | Err(_) => break,
            Ok(n) => n,
        };
        // Dòng cuối chưa có xuống dòng: chỉ xử lý khi đã là JSON hợp lệ (đang ghi thì còn dở dang)
        if buf.last() != Some(&b'\n') && serde_json::from_slice::<Value>(&buf).is_err() {
            break;
        }
        let line_offset = offset;
        offset += n as u64;
        let Ok(text) = std::str::from_utf8(&buf) else {
            continue;
        };
        let line = text.trim_end_matches(['\n', '\r']);
        let Ok(v) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        // Hội thoại của sub-agent (sidechain) không trộn vào luồng chính
        if !state.is_subagent
            && v.get("isSidechain")
                .and_then(|x| x.as_bool())
                .unwrap_or(false)
        {
            continue;
        }
        if state.cwd.is_empty() {
            if let Some(c) = v.get("cwd").and_then(|x| x.as_str()) {
                state.cwd = c.to_string();
            }
        }
        let ts = v
            .get("timestamp")
            .and_then(|x| x.as_str())
            .map(|s| s.to_string());
        if let Some(t) = &ts {
            if state.first_ts.is_none() {
                state.first_ts = Some(t.clone());
            }
            state.last_ts = Some(t.clone());
        }
        let ts_str = ts.clone().unwrap_or_default();
        // Chưa đọc được cwd thì chưa biết repo: không ghi nhớ kết quả tạm thời này
        let repo = if state.cwd.is_empty() {
            None
        } else {
            repo_memo
                .get_or_insert_with(|| detection_repo(state, path, session_id))
                .clone()
        };

        match v.get("type").and_then(|x| x.as_str()).unwrap_or("") {
            "system" if v["subtype"] == "compact_boundary" => {
                state.manual_compact_pending = v["compactMetadata"]["trigger"] == "manual";
            }
            "ai-title" => {
                if let Some(t) = v.get("aiTitle").and_then(|x| x.as_str()) {
                    state.ai_title = Some(t.to_string());
                }
            }
            "user" => {
                if is_compact_summary(&v) {
                    // Nén thủ công đã có kết quả riêng sau lệnh. Bản tóm tắt đứng
                    // trước lệnh trong file nên sẽ tạo thêm một action ở lượt cũ.
                    if std::mem::take(&mut state.manual_compact_pending) {
                        continue;
                    }
                    // Nén ngữ cảnh: không đổi trạng thái lượt (lượt AI vẫn tiếp tục sau bản tóm tắt)
                    let idx = state.steps_count;
                    let step = build_compact_step(idx, ts_str);
                    push_step(
                        state,
                        rows,
                        &step,
                        line_offset,
                        n,
                        (0, 0, 0),
                        repo.as_deref(),
                    );
                    continue;
                }
                record_agent_results(&v, &mut state.spawns);
                record_tool_results(&v, &mut state.tool_results);
                record_tool_images(&v, &mut state.tool_images);
                if v.get("isMeta").and_then(|x| x.as_bool()).unwrap_or(false) {
                    continue;
                }
                let Some(msg) = v.get("message") else {
                    continue;
                };
                let text = user_text(msg);
                // Thông báo hoàn tất của subagent nền, không phải tin nhắn của người dùng
                if text.starts_with("<task-notification>") {
                    continue;
                }
                // CLI tự ghi khi lượt bị ngắt: hành động của model, không mở lượt người dùng. Lượt coi như đã dừng.
                if let Some(label) = interrupt_marker_label(&text) {
                    state.last_record = Some(LastRecord::Assistant {
                        stop_reason: "end_turn".to_string(),
                    });
                    let idx = state.steps_count;
                    let step = build_interrupt_step(idx, ts_str, label);
                    push_step(
                        state,
                        rows,
                        &step,
                        line_offset,
                        n,
                        (0, 0, 0),
                        repo.as_deref(),
                    );
                    continue;
                }
                if !text.starts_with("<local-command") {
                    state.last_record = Some(LastRecord::User);
                }
                // Đáp án câu hỏi (AskUserQuestion) là bước người dùng nhưng không mở lượt mới:
                // subagent đã gọi trước đó vẫn thuộc lượt hiện tại, và không đổi tên lượt đầu tiên
                let is_answer = text.is_empty()
                    && (!ask_answer_text(&v).is_empty() || !plan_approval_text(&v).is_empty());
                if text.is_empty() && !is_answer {
                    continue;
                }
                if !is_answer {
                    if !text.starts_with("<local-command") {
                        state.turn_spawn_start = state.spawns.len();
                    }
                    // Tin ở PM Mode luôn mở đầu bằng khối `<muop-pm-context>` (và phong bì sự kiện),
                    // gỡ trước khi lấy làm tên dự phòng, nếu không mọi tin đều bị bỏ vì bắt đầu bằng `<`.
                    let (no_pm, _) = crate::delegation::extract_pm_context(&text);
                    let (no_pm, _) = crate::delegation::strip_pm_event(&no_pm);
                    let clean_first = crate::chat::attachments::strip_handoff_context(&no_pm)
                        .trim()
                        .to_string();
                    if state.first_user_text.is_empty()
                        && !clean_first.is_empty()
                        && !clean_first.starts_with('<')
                    {
                        state.first_user_text = clean_first;
                    }
                }
                let idx = state.steps_count;
                if let Some(step) = build_user_step(&v, idx, ts_str, session_id) {
                    if step.step_type == "PLANNER_RESPONSE" {
                        state.last_record = Some(LastRecord::Assistant {
                            stop_reason: "end_turn".to_string(),
                        });
                    }
                    push_step(
                        state,
                        rows,
                        &step,
                        line_offset,
                        n,
                        (0, 0, 0),
                        repo.as_deref(),
                    );
                }
            }
            "queue-operation" => {
                // Thông báo tác vụ nền: cập nhật trạng thái lane và thành bước SYSTEM_MESSAGE của lượt
                lanes::record_queued_task_notification(&v, &mut state.spawns);
                let idx = state.steps_count;
                if let Some(step) = build_queue_step(&v, idx, ts_str) {
                    push_step(
                        state,
                        rows,
                        &step,
                        line_offset,
                        n,
                        (0, 0, 0),
                        repo.as_deref(),
                    );
                }
            }
            "assistant" => {
                let Some(msg) = v.get("message") else {
                    continue;
                };
                state.last_record = Some(LastRecord::Assistant {
                    stop_reason: msg
                        .get("stop_reason")
                        .and_then(|x| x.as_str())
                        .unwrap_or("")
                        .to_string(),
                });
                let idx = state.steps_count;
                // Claude ghi mỗi content block thành một dòng riêng cùng message.id,
                // usage chỉ được cộng một lần cho mỗi message.id.
                let msg_id = msg
                    .get("id")
                    .and_then(|x| x.as_str())
                    .unwrap_or("")
                    .to_string();
                let first_time_for_message =
                    msg_id.is_empty() || state.counted_message_ids.insert(msg_id);
                let (mut inp, mut out, mut cache) = (0u64, 0u64, 0u64);
                if first_time_for_message {
                    if let Some(u) = msg.get("usage") {
                        inp = u.get("input_tokens").and_then(|x| x.as_u64()).unwrap_or(0);
                        out = u.get("output_tokens").and_then(|x| x.as_u64()).unwrap_or(0);
                        cache = u
                            .get("cache_read_input_tokens")
                            .and_then(|x| x.as_u64())
                            .unwrap_or(0);
                        state.total_in += inp;
                        state.total_out += out;
                        state.total_cache += cache;
                        let cache_created = u
                            .get("cache_creation_input_tokens")
                            .and_then(|x| x.as_u64())
                            .unwrap_or(0);
                        let ctx = inp + cache_created + cache;
                        if ctx > 0 {
                            state.context_tokens = ctx;
                            state.context_model = msg
                                .get("model")
                                .and_then(|x| x.as_str())
                                .filter(|m| !m.is_empty() && !m.starts_with('<'))
                                .map(|m| format!("claude-cli:{m}"))
                                .unwrap_or_default();
                        }
                    }
                }
                // Subagent gọi (Agent/Task) và thay đổi file/lệnh của các tool_use trong dòng này
                if let Some(Value::Array(blocks)) = msg.get("content") {
                    for b in blocks {
                        if b.get("type").and_then(|x| x.as_str()) != Some("tool_use") {
                            continue;
                        }
                        let name = b
                            .get("name")
                            .and_then(|x| x.as_str())
                            .unwrap_or("tool")
                            .to_string();
                        let args: HashMap<String, Value> = b
                            .get("input")
                            .and_then(|x| x.as_object())
                            .map(|o| o.iter().map(|(k, v)| (k.clone(), v.clone())).collect())
                            .unwrap_or_default();
                        if name == "Agent" || name == "Task" {
                            state.spawns.push(SpawnedAgent {
                                step_index: idx,
                                created_at: v
                                    .get("timestamp")
                                    .and_then(|x| x.as_str())
                                    .unwrap_or("")
                                    .to_string(),
                                tool_use_id: b
                                    .get("id")
                                    .and_then(|x| x.as_str())
                                    .unwrap_or("")
                                    .to_string(),
                                name: args
                                    .get("subagent_type")
                                    .and_then(|x| x.as_str())
                                    .filter(|s| !s.is_empty())
                                    .unwrap_or("general-purpose")
                                    .to_string(),
                                role: args
                                    .get("description")
                                    .and_then(|x| x.as_str())
                                    .unwrap_or("")
                                    .to_string(),
                                prompt: args
                                    .get("prompt")
                                    .and_then(|x| x.as_str())
                                    .unwrap_or("")
                                    .to_string(),
                                model: args
                                    .get("model")
                                    .and_then(|x| x.as_str())
                                    .unwrap_or("")
                                    .to_string(),
                                agent_id: None,
                                completed: false,
                            });
                        }
                        record_side_effects(
                            &name,
                            &args,
                            idx,
                            &ts_str,
                            &mut state.files,
                            &mut state.commands,
                        );
                    }
                }
                if let Some(step) = build_assistant_step(&v, idx, ts_str, inp, out, cache) {
                    push_step(
                        state,
                        rows,
                        &step,
                        line_offset,
                        n,
                        (inp, out, cache),
                        repo.as_deref(),
                    );
                }
            }
            _ => {}
        }
    }
    state.indexed_bytes = offset;
    // Cửa sổ Bash chưa đóng (bước Bash là bước cuối): tính đến hiện tại, như parser cũ
    if let Some((idx, start)) = state.bash_open.clone() {
        if let Some(repo) = detection_repo(state, path, session_id) {
            detect_bash_window(&repo, idx, start, Utc::now(), &mut state.files);
        }
    }
    Some(offset - start_bytes)
}

/// Đọc các bước theo chỉ mục: seek tới từng dòng, dựng lại bước từ dòng JSON
fn read_steps_with_key(
    path: &Path,
    session_id: &str,
    db_key: &str,
    rows: &[IndexRow],
) -> Vec<AgentStep> {
    if rows.is_empty() {
        return Vec::new();
    }
    let Ok(mut file) = fs::File::open(path) else {
        return Vec::new();
    };
    let mut out = Vec::with_capacity(rows.len());
    let mut models_to_backfill = Vec::new();
    for (step_index, offset, len, inp, o, cache, model, effort) in rows {
        if file.seek(SeekFrom::Start(*offset as u64)).is_err() {
            continue;
        }
        let mut buf = vec![0u8; *len as usize];
        if file.read_exact(&mut buf).is_err() {
            continue;
        }
        let Ok(text) = std::str::from_utf8(&buf) else {
            continue;
        };
        let Ok(v) = serde_json::from_str::<Value>(text.trim()) else {
            continue;
        };
        let ts_str = v
            .get("timestamp")
            .and_then(|x| x.as_str())
            .unwrap_or("")
            .to_string();
        let idx = *step_index as usize;
        let step = match v.get("type").and_then(|x| x.as_str()).unwrap_or("") {
            "user" => build_user_step(&v, idx, ts_str, session_id),
            "queue-operation" => build_queue_step(&v, idx, ts_str),
            "assistant" => {
                build_assistant_step(&v, idx, ts_str, *inp as u64, *o as u64, *cache as u64).map(
                    |mut step| {
                        if model.is_empty() && !step.model.is_empty() {
                            models_to_backfill.push((
                                *step_index,
                                *offset,
                                *len,
                                step.model.clone(),
                                step.model_effort.clone(),
                            ));
                        } else if !model.is_empty() {
                            step.model.clone_from(model);
                            step.model_effort.clone_from(effort);
                        }
                        step
                    },
                )
            }
            _ => None,
        };
        out.extend(step);
    }
    if !models_to_backfill.is_empty() {
        crate::infra::store::claude_backfill_line_models(db_key, &models_to_backfill);
    }
    out
}

#[cfg(test)]
fn read_steps(path: &Path, session_id: &str, rows: &[IndexRow]) -> Vec<AgentStep> {
    read_steps_with_key(path, session_id, session_id, rows)
}

/// Metadata (không bước) dựng từ trạng thái, dùng cho danh sách
fn build_session_in_root(
    root: Option<&Path>,
    path: &Path,
    state: &ClaudeState,
    steps: Vec<AgentStep>,
    with_lanes: bool,
    account_id: Option<&str>,
) -> (ConversationSession, Vec<SpawnedAgent>) {
    let session_id = session_id_of(path).unwrap_or_default();
    let fallback_time = fingerprint(path)
        .map(|(ms, _)| DateTime::<Utc>::from(UNIX_EPOCH + Duration::from_millis(ms)).to_rfc3339())
        .unwrap_or_default();
    let created_at = state
        .first_ts
        .clone()
        .unwrap_or_else(|| fallback_time.clone());
    let updated_at = state.last_ts.clone().unwrap_or(fallback_time);
    // Lượt chưa xong: bản ghi cuối là prompt/tool_result, hoặc assistant đang chờ tool_result
    let unfinished = !state.is_subagent
        && match &state.last_record {
            Some(LastRecord::User) => true,
            Some(LastRecord::Assistant { stop_reason }) => stop_reason == "tool_use",
            None => false,
        };
    let base_status = if unfinished {
        UNFINISHED_STATUS
    } else {
        "completed"
    };
    let title = match &state.ai_title {
        Some(t) if !t.trim().is_empty() => t.trim().to_string(),
        _ => {
            let fallback: String = state.first_user_text.chars().take(60).collect();
            if fallback.trim().is_empty() {
                "Phiên Claude Code".to_string()
            } else {
                fallback.replace('\n', " ")
            }
        }
    };
    let (project_name, project_path) = resolve_project(state, path, &session_id);

    let mut files = state.files.clone();
    files.sort_by(|a, b| b.timestamp.cmp(&a.timestamp));
    files.truncate(100);
    let mut commands = state.commands.clone();
    commands.sort_by(|a, b| b.timestamp.cmp(&a.timestamp));
    commands.truncate(50);

    let spawns = state.spawns.clone();
    // Chỉ session chính dựng cây sub-agent; lane chỉ gồm các lần gọi của lượt hiện tại
    let subagent_lanes = if !state.is_subagent && with_lanes {
        let start = state.turn_spawn_start.min(spawns.len());
        build_subagent_lanes_in_root(root, path, &spawns, &project_name, start, account_id)
    } else {
        Vec::new()
    };
    let has_parallel_flow = !subagent_lanes.is_empty();

    let session = ConversationSession {
        id: session_id,
        title,
        created_at,
        updated_at,
        status: base_status.to_string(),
        current_phase: base_status.to_string(),
        steps,
        subagent_lanes,
        lanes_loaded: with_lanes,
        files_touched: files,
        commands_run: commands,
        total_input_tokens: state.total_in,
        total_output_tokens: state.total_out,
        total_cache_tokens: state.total_cache,
        project_name,
        project_path,
        is_simulated: false,
        pending_plans: Vec::new(),
        git_sync_status: None,
        is_interrupted: false,
        interrupted_reason: None,
        custom_agents: Vec::new(),
        available_agents: Vec::new(),
        has_parallel_flow,
        source: "claude-cli".to_string(),
        context_tokens: state.context_tokens,
        context_model: state.context_model.clone(),
        selected_model: String::new(),
        pinned: false,
        merged_members: Vec::new(),
    };
    (session, spawns)
}

#[cfg(test)]
fn build_session(
    path: &Path,
    state: &ClaudeState,
    steps: Vec<AgentStep>,
    with_lanes: bool,
) -> (ConversationSession, Vec<SpawnedAgent>) {
    build_session_in_root(None, path, state, steps, with_lanes, None)
}

/// Đảm bảo chỉ mục và trạng thái khớp với transcript dưới khóa SQLite `db_key`.
/// Chỉ đọc phần byte mới kể từ `indexed_bytes`; file bị viết lại (ngắn hơn chỉ mục hoặc đổi loại
/// subagent) thì dựng lại từ đầu.
fn sync_with_key(
    root: Option<&Path>,
    path: &Path,
    is_subagent: bool,
    db_key: &str,
    account_id: Option<&str>,
) -> Option<()> {
    let _guard = SYNC_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let id = session_id_of(path)?;
    let fp = fingerprint(path)?;
    let len = fp.1;
    let key = fp_key(fp);

    // Đường nhanh: metadata khớp dấu vết file và trạng thái còn tồn tại thì không cần đọc trạng thái
    // (trạng thái JSON có thể lớn; danh sách gọi hàm này cho mọi session)
    if crate::infra::store::transcript_state_exists("claude", db_key)
        && crate::infra::store::transcript_meta_get("claude", db_key)
            .is_some_and(|(stored_fp, _)| stored_fp == key)
    {
        return Some(());
    }

    // Chỉ mục dựng bởi phiên bản khác thì coi như chưa có: dựng lại từ đầu
    let stored = load_state(db_key).filter(|s| s.index_version == INDEX_VERSION);
    // A different fingerprint at the same length can be an in-place edit.
    let (mut state, reset) = match stored {
        Some(s)
            if s.indexed_bytes < len
                && crate::conversation_sync::can_append(path, s.indexed_bytes, &s.indexed_tail)
                && s.is_subagent == is_subagent =>
        {
            (s, false)
        }
        _ => (
            ClaudeState {
                is_subagent,
                index_version: INDEX_VERSION,
                account_id: cli::normalize_account_id(account_id)
                    .unwrap_or("")
                    .to_string(),
                ..ClaudeState::default()
            },
            true,
        ),
    };
    state.account_id = cli::normalize_account_id(account_id)
        .unwrap_or("")
        .to_string();
    let mut rows: Vec<IndexRow> = Vec::new();
    let consumed = advance(&mut state, path, &id, &mut rows)?;
    if consumed == 0 && !reset {
        return Some(());
    }

    if reset {
        state.sync_epoch = uuid::Uuid::new_v4().to_string();
    }
    state.indexed_tail = crate::conversation_sync::index_tail(path, state.indexed_bytes)?;
    let (session, _) = build_session_in_root(root, path, &state, Vec::new(), false, account_id);
    let mut session = session;
    session.commands_run.clear();
    session.lanes_loaded = false;
    let meta_json = serde_json::to_string(&ClaudeMeta {
        session,
        steps_count: state.steps_count,
    })
    .ok()?;
    let state_json = serde_json::to_string(&state).ok()?;
    crate::infra::store::claude_sync_write(db_key, &key, &meta_json, &state_json, &rows, reset);
    Some(())
}

/// Đảm bảo chỉ mục và trạng thái khớp với transcript (suy gốc từ `path`, Main giữ khóa cũ `id`).
#[allow(dead_code)]
pub(super) fn sync(path: &Path, is_subagent: bool) -> Option<()> {
    let (effective, db_key) = resolve_account_and_key(None, path, is_subagent, None)?;
    sync_with_key(None, path, is_subagent, &db_key, effective.as_deref())
}

/// Session dựng từ chỉ mục tại đúng gốc `root` / tài khoản `account_id`: `tail` bước cuối, tùy chọn lanes.
pub(super) fn session_indexed_in_root(
    root: Option<&Path>,
    path: &Path,
    is_subagent: bool,
    with_lanes: bool,
    tail: usize,
    account_id: Option<&str>,
) -> Option<(ConversationSession, Vec<SpawnedAgent>)> {
    let id = session_id_of(path)?;
    let (effective, db_key) = resolve_account_and_key(root, path, is_subagent, account_id)?;
    sync_with_key(root, path, is_subagent, &db_key, effective.as_deref())?;
    let state = load_state(&db_key)?;
    let rows = crate::infra::store::claude_line_rows(&db_key, None, tail);
    let mut steps = read_steps_with_key(path, &id, &db_key, &rows);
    attach_tool_results(&mut steps, &state.tool_results);
    attach_tool_images(&mut steps, &state.tool_images, &id);
    Some(build_session_in_root(
        root,
        path,
        &state,
        steps,
        with_lanes,
        effective.as_deref(),
    ))
}

/// Session dựng từ chỉ mục (Main): `tail` bước cuối, tùy chọn lanes.
pub(super) fn session_indexed(
    path: &Path,
    is_subagent: bool,
    with_lanes: bool,
    tail: usize,
) -> Option<(ConversationSession, Vec<SpawnedAgent>)> {
    session_indexed_in_root(None, path, is_subagent, with_lanes, tail, None)
}

/// Metadata session tại đúng gốc `root` / tài khoản `account_id` (không bước, lanes, lệnh) và số bước.
pub(super) fn meta_indexed_in_root(
    root: &Path,
    path: &Path,
    account_id: Option<&str>,
) -> Option<(ConversationSession, usize)> {
    let (effective, db_key) = resolve_account_and_key(Some(root), path, false, account_id)?;
    sync_with_key(Some(root), path, false, &db_key, effective.as_deref())?;
    let (_, json) = crate::infra::store::transcript_meta_get("claude", &db_key)?;
    let meta: ClaudeMeta = serde_json::from_str(&json).ok()?;
    Some((meta.session, meta.steps_count))
}

/// Metadata session (Main, không bước, lanes, lệnh) và số bước, lấy từ SQLite.
pub(super) fn meta_indexed(path: &Path) -> Option<(ConversationSession, usize)> {
    let (effective, db_key) = resolve_account_and_key(None, path, false, None)?;
    sync_with_key(None, path, false, &db_key, effective.as_deref())?;
    let (_, json) = crate::infra::store::transcript_meta_get("claude", &db_key)?;
    let meta: ClaudeMeta = serde_json::from_str(&json).ok()?;
    Some((meta.session, meta.steps_count))
}

/// Một trang bước tại đúng gốc `root` / tài khoản `account_id`, đọc theo chỉ mục SQLite.
pub(super) fn steps_page_in_root(
    root: &Path,
    path: &Path,
    before: Option<usize>,
    limit: usize,
    account_id: Option<&str>,
) -> Option<crate::models::SessionStepsPageResponse> {
    let id = session_id_of(path)?;
    let (effective, db_key) = resolve_account_and_key(Some(root), path, false, account_id)?;
    sync_with_key(Some(root), path, false, &db_key, effective.as_deref())?;
    let rows = crate::infra::store::claude_line_rows(&db_key, before.map(|b| b as i64), limit);
    let mut page = read_steps_with_key(path, &id, &db_key, &rows);
    if let Some(state) = load_state(&db_key) {
        attach_tool_results(&mut page, &state.tool_results);
        attach_tool_images(&mut page, &state.tool_images, &id);
    }
    let (_, total_steps) = meta_indexed_in_root(root, path, effective.as_deref())?;
    let earliest = page.first().map(|s| s.step_index).unwrap_or(0);
    Some(crate::models::SessionStepsPageResponse {
        session_id: id,
        steps: page,
        has_more: earliest > 0,
        earliest_step_index: earliest,
        total_steps,
    })
}

/// Một trang bước (Main, cùng quy ước với Antigravity: `limit` bước ngay trước `before`), đọc theo chỉ mục.
#[allow(dead_code)]
pub(super) fn steps_page(
    path: &Path,
    before: Option<usize>,
    limit: usize,
) -> Option<crate::models::SessionStepsPageResponse> {
    let root = projects_root_of_session_path(path, false)
        .map(Path::to_path_buf)
        .unwrap_or_else(projects_dir);
    steps_page_in_root(&root, path, before, limit, None)
}

/// Parse trong bộ nhớ (không ghi DB): chỉ dùng cho kiểm thử
#[cfg(test)]
pub(super) fn parse_in_memory(
    path: &Path,
    is_subagent: bool,
) -> Option<(ConversationSession, Vec<SpawnedAgent>)> {
    let id = session_id_of(path)?;
    let mut state = ClaudeState {
        is_subagent,
        ..ClaudeState::default()
    };
    let mut rows: Vec<IndexRow> = Vec::new();
    advance(&mut state, path, &id, &mut rows)?;
    let tail = rows.len().saturating_sub(TAIL_STEPS);
    let steps = read_steps(path, &id, &rows[tail..]);
    Some(build_session(path, &state, steps, true))
}

#[cfg(test)]
mod ask_answer_tests {
    use super::*;
    use serde_json::json;

    /// Dòng `user` Claude ghi sau khi trả lời AskUserQuestion (cấu trúc đã kiểm chứng trên transcript thật)
    fn answer_line() -> Value {
        json!({
            "type": "user",
            "timestamp": "2026-12-04T10:00:00.000Z",
            "message": {"role": "user", "content": [
                {"type": "tool_result", "content": "User has answered...", "tool_use_id": "toolu_1"}
            ]},
            "toolUseResult": {
                "questions": [
                    {"question": "Xoá cứng?", "options": [], "multiSelect": false},
                    {"question": "Bạn thích màu nào?", "options": [], "multiSelect": true}
                ],
                "answers": {
                    "Bạn thích màu nào?": "Đỏ, Xanh",
                    "Xoá cứng?": "Có"
                }
            }
        })
    }

    #[test]
    fn answer_text_matches_app_format_in_question_order() {
        assert_eq!(
            ask_answer_text(&answer_line()),
            "Trả lời câu hỏi:\n- Xoá cứng?: Có\n- Bạn thích màu nào?: Đỏ, Xanh"
        );
    }

    fn plan_approval_line(content: Value) -> Value {
        json!({
            "type": "user",
            "timestamp": "2026-12-22T06:34:00.000Z",
            "message": {"role": "user", "content": [
                {"type": "tool_result", "content": content, "tool_use_id": "toolu_plan"}
            ]},
            "toolUseResult": {"plan": "# Kế hoạch"}
        })
    }

    #[test]
    fn compact_summary_becomes_system_step_not_user_input() {
        let v = json!({
            "type": "user",
            "isCompactSummary": true,
            "timestamp": "2026-12-22T23:07:00.000Z",
            "message": {"role": "user", "content": "This session is being continued... Summary: 1. ..."}
        });
        let step = build_user_step(&v, 4, String::new(), "sid").unwrap();
        assert_eq!(step.step_type, "SYSTEM_MESSAGE");
        assert!(step.content.starts_with("Đã nén ngữ cảnh"));
        assert!(!step.content.contains("Summary"));
    }

    #[test]
    fn interrupt_marker_becomes_system_step_not_user_input() {
        for (text, needle) in [
            (
                "[Request interrupted by user for tool use]",
                "từ chối hoặc hủy",
            ),
            ("[Request interrupted by user]", "bị ngắt bởi người dùng"),
        ] {
            let v = json!({
                "type": "user",
                "timestamp": "2026-12-29T00:55:15Z",
                "message": {"role": "user", "content": [{"type": "text", "text": text}]}
            });
            let step = build_user_step(&v, 7, String::new(), "sid").unwrap();
            assert_eq!(step.step_type, "SYSTEM_MESSAGE");
            assert!(step.content.contains(needle), "{}", step.content);
        }
        // Tin người dùng thật nhắc tới cụm này vẫn là USER_INPUT
        let v = json!({"type": "user", "message": {"role": "user", "content": "Sao lại có [Request interrupted by user] ở đây?"}});
        assert_eq!(
            build_user_step(&v, 1, String::new(), "sid")
                .unwrap()
                .step_type,
            "USER_INPUT"
        );
    }

    #[test]
    fn interrupt_marker_stays_in_ai_turn_when_indexed() {
        use std::io::Write;
        let path = std::env::temp_dir().join(format!("{}.jsonl", uuid::Uuid::new_v4()));
        let mut file = fs::File::create(&path).unwrap();
        let mut state = ClaudeState::default();
        let mut rows = Vec::new();
        for line in [
            json!({"type":"user","timestamp":"2026-12-29T00:54:00Z","message":{"role":"user","content":"Lập kế hoạch"}}),
            json!({"type":"assistant","timestamp":"2026-12-29T00:54:10Z","message":{"id":"m1","role":"assistant","model":"claude-sonnet-5-5","stop_reason":"tool_use","content":[{"type":"text","text":"Đây là kế hoạch"}],"usage":{"input_tokens":1,"output_tokens":1}}}),
            json!({"type":"user","timestamp":"2026-12-29T00:55:15Z","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user for tool use]"}]}}),
        ] {
            writeln!(file, "{line}").unwrap();
            advance(&mut state, &path, "sid", &mut rows).unwrap();
            state = serde_json::from_value(serde_json::to_value(&state).unwrap()).unwrap();
        }
        let steps = read_steps(&path, "sid", &rows);
        let (session, _) = build_session(&path, &state, steps, false);
        fs::remove_file(path).unwrap();
        let users = session
            .steps
            .iter()
            .filter(|s| s.step_type == "USER_INPUT")
            .count();
        assert_eq!(users, 1, "chỉ tin thật của người dùng là USER_INPUT");
        assert_eq!(session.steps.last().unwrap().step_type, "SYSTEM_MESSAGE");
        assert_eq!(session.status, "completed");
    }

    #[test]
    fn manual_compact_keeps_one_prompt_then_one_reply_across_index_updates() {
        use std::io::Write;
        let path = std::env::temp_dir().join(format!("{}.jsonl", uuid::Uuid::new_v4()));
        let mut file = fs::File::create(&path).unwrap();
        let mut state = ClaudeState::default();
        let mut rows = Vec::new();
        // Thứ tự ghi của CLI khác thứ tự thời gian. Mỗi dòng có thể đến ở một lần quét riêng.
        for line in [
            json!({"type":"system","subtype":"compact_boundary","compactMetadata":{"trigger":"manual"}}),
            json!({"type":"user","isCompactSummary":true,"timestamp":"2026-12-28T02:13:32Z","message":{"content":"Summary..."}}),
            json!({"type":"user","isMeta":true,"message":{"content":"<local-command-caveat>...</local-command-caveat>"}}),
            json!({"type":"user","timestamp":"2026-12-28T02:12:40Z","message":{"content":"<command-name>/compact</command-name>\n  <command-message>compact</command-message>\n  <command-args></command-args>"}}),
            json!({"type":"user","timestamp":"2026-12-28T02:13:33Z","message":{"content":"<local-command-stdout>Compacted </local-command-stdout>"}}),
        ] {
            writeln!(file, "{line}").unwrap();
            advance(&mut state, &path, "sid", &mut rows).unwrap();
            state = serde_json::from_value(serde_json::to_value(&state).unwrap()).unwrap();
        }
        let steps = read_steps(&path, "sid", &rows);
        let (session, _) = build_session(&path, &state, steps, false);
        fs::remove_file(path).unwrap();
        assert_eq!(session.status, "completed");
        assert_eq!(session.steps.len(), 2);
        let prompt = &session.steps[0];
        assert_eq!(prompt.step_type, "USER_INPUT");
        assert_eq!(prompt.content, "/compact");
        assert_eq!(prompt.created_at, "2026-12-28T02:12:40Z");
        let reply = &session.steps[1];
        assert_eq!(reply.step_type, "PLANNER_RESPONSE");
        assert_eq!(reply.content, "Đã nén ngữ cảnh.");
        assert!(reply.step_index > prompt.step_index);
    }

    #[test]
    fn title_falls_back_to_user_text_after_pm_context_block() {
        use std::io::Write;
        let path = std::env::temp_dir().join(format!("{}.jsonl", uuid::Uuid::new_v4()));
        let mut file = fs::File::create(&path).unwrap();
        let mut state = ClaudeState::default();
        let mut rows = Vec::new();
        let pm = "<muop-pm-context version=\"11\" mode=\"full\">\nBạn đang ở chế độ PM\n</muop-pm-context>\n\n";
        for line in [
            json!({"type":"user","timestamp":"2026-12-28T02:12:40Z","message":{"content":format!("{pm}Kiểm tra max context của extension")}}),
            json!({"type":"user","timestamp":"2026-12-28T02:13:40Z","message":{"content":format!("{pm}Câu hỏi thứ hai")}}),
        ] {
            writeln!(file, "{line}").unwrap();
            advance(&mut state, &path, "sid", &mut rows).unwrap();
        }
        let steps = read_steps(&path, "sid", &rows);
        let (session, _) = build_session(&path, &state, steps, false);
        fs::remove_file(path).unwrap();
        assert_eq!(session.title, "Kiểm tra max context của extension");
    }

    #[test]
    fn compact_prompt_keeps_arguments_and_ignores_quoted_commands() {
        let text = "<command-name>/compact</command-name>\n<command-message>compact</command-message>\n<command-args>giữ kế hoạch</command-args>";
        assert_eq!(
            compact_prompt(text).as_deref(),
            Some("/compact giữ kế hoạch")
        );
        assert_eq!(compact_prompt(&format!("Ví dụ {text}")), None);
        assert_eq!(compact_prompt(&text.replace("compact", "help")), None);
    }

    #[test]
    fn plan_approval_becomes_approved_user_step() {
        let v = plan_approval_line(json!(
            "User has approved your plan. You can now start coding.\n\nApproved Plan:\n# Kế hoạch"
        ));
        assert_eq!(plan_approval_text(&v), "approved");
        let step = build_user_step(&v, 9, String::new(), "sid").unwrap();
        assert_eq!(step.step_type, "USER_INPUT");
        assert_eq!(step.content, "approved");
    }

    #[test]
    fn plan_approval_accepts_block_array_content() {
        let v = plan_approval_line(json!([
            {"type": "text", "text": "User has approved your plan. Start coding."}
        ]));
        assert_eq!(plan_approval_text(&v), "approved");
    }

    #[test]
    fn plan_feedback_or_other_tool_result_is_not_an_approval() {
        let v = plan_approval_line(json!(
            "The user doesn't want to proceed with this tool use."
        ));
        assert!(plan_approval_text(&v).is_empty());
        assert!(build_user_step(&v, 9, String::new(), "sid").is_none());
    }

    #[test]
    fn ordinary_user_line_has_no_answer_text() {
        let v = json!({
            "type": "user",
            "message": {"role": "user", "content": "Hỏi màu"}
        });
        assert!(ask_answer_text(&v).is_empty());
    }

    #[test]
    fn answer_line_becomes_user_input_step() {
        let step = build_user_step(&answer_line(), 7, String::new(), "sid").unwrap();
        assert_eq!(step.step_type, "USER_INPUT");
        assert_eq!(step.step_index, 7);
        assert!(step
            .content
            .starts_with("Trả lời câu hỏi:\n- Xoá cứng?: Có"));
    }
}

#[cfg(test)]
mod tool_result_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn model_effort_comes_from_each_assistant_record() {
        let mut state = ClaudeState::default();
        let mut rows = Vec::new();
        for (i, record) in [
            json!({"message": {"model": "claude-haiku-5-5", "content": [{"type": "text", "text": "first"}]}, "effort": "high", "perTurnEffort": "low"}),
            json!({"message": {"model": "claude-haiku-5-5", "content": [{"type": "text", "text": "second"}]}, "perTurnEffort": "medium"}),
            json!({"message": {"model": "claude-haiku-5-5", "content": [{"type": "text", "text": "third"}]}}),
        ].into_iter().enumerate() {
            let step = build_assistant_step(&record, i, String::new(), 0, 0, 0).unwrap();
            push_step(&mut state, &mut rows, &step, 0, 1, (0, 0, 0), None);
        }
        assert_eq!(rows[0].6, "claude-haiku-5-5");
        assert_eq!(
            rows.iter().map(|r| r.7.as_str()).collect::<Vec<_>>(),
            ["high", "medium", ""]
        );
    }

    #[test]
    fn brief_keeps_short_scalar_fields_of_json_results() {
        let text = r#"{"finishedAt":null,"jobId":"1796-0","logTail":"line\nline\nline","ok":true,"state":"passed","steps":[{"a":1}]}"#;
        let brief = brief_tool_result(text);
        assert!(brief.contains("jobId=1796-0"), "{brief}");
        assert!(brief.contains("state=passed"), "{brief}");
        assert!(brief.contains("ok=true"), "{brief}");
        assert!(!brief.contains("logTail"), "{brief}");
        assert!(!brief.contains("steps"), "{brief}");
    }

    #[test]
    fn brief_of_plain_text_is_whitespace_collapsed_and_bounded() {
        let long = format!("dòng một\n\n{}", "x".repeat(500));
        let brief = brief_tool_result(&long);
        assert!(brief.starts_with("dòng một x"), "{brief}");
        assert!(brief.chars().count() <= TOOL_RESULT_BRIEF_CHARS + 1);
    }

    #[test]
    fn image_in_tool_result_is_attached_to_its_tool_call_and_readable() {
        use base64::{engine::general_purpose::STANDARD, Engine as _};
        let data = STANDARD.encode(b"PNGDATA");
        let line = format!(
            r#"{{"type":"user","uuid":"res-1","message":{{"role":"user","content":[{{"type":"tool_result","tool_use_id":"toolu_img","content":[{{"type":"image","source":{{"type":"base64","media_type":"image/png","data":"{data}"}}}}]}},{{"type":"tool_result","tool_use_id":"toolu_txt","content":"ok"}}]}}}}"#
        );
        let v: Value = serde_json::from_str(&line).unwrap();
        let mut images = Vec::new();
        record_tool_images(&v, &mut images);
        assert_eq!(
            images,
            vec![("toolu_img".to_string(), "res-1".to_string(), 1)]
        );

        let call = |id: &str| ToolCallInfo {
            name: "Read".into(),
            args: HashMap::new(),
            summary_label: String::new(),
            target_path: Some("/tmp/x.png".into()),
            repo_tag: String::new(),
            tool_use_id: id.into(),
            result_brief: String::new(),
            image_urls: Vec::new(),
        };
        let mut steps = vec![AgentStep {
            tool_calls: vec![call("toolu_img"), call("toolu_txt")],
            hidden_pm_context: String::new(),
            ..Default::default()
        }];
        attach_tool_images(&mut steps, &images, "sess-1");
        assert_eq!(
            steps[0].tool_calls[0].image_urls,
            vec!["/api/chat/attachment?cid=sess-1&uuid=res-1&i=0".to_string()]
        );
        assert!(steps[0].tool_calls[1].image_urls.is_empty());

        let dir = std::env::temp_dir().join(format!("muop-toolimg-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("t.jsonl");
        std::fs::write(&file, format!("{line}\n")).unwrap();
        let (bytes, mime) =
            crate::chat::attachments::read_transcript_image(&file, "res-1", 0).unwrap();
        assert_eq!(bytes, b"PNGDATA");
        assert_eq!(mime, "image/png");
        assert!(crate::chat::attachments::read_transcript_image(&file, "res-1", 1).is_err());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn tool_result_line_is_recorded_and_attached_to_its_tool_call() {
        let line: Value = serde_json::from_str(
            r#"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_9","content":[{"type":"text","text":"{\"jobId\":\"job-7\",\"ok\":true}"}]}]}}"#,
        )
        .unwrap();
        let mut results = Vec::new();
        record_tool_results(&line, &mut results);
        assert_eq!(results.len(), 1);
        assert_eq!(results[0].0, "toolu_9");
        assert!(results[0].1.contains("jobId=job-7"));

        let mut steps = vec![AgentStep {
            step_index: 1,
            source: "MODEL".into(),
            step_type: "PLANNER_RESPONSE".into(),
            status: "DONE".into(),
            created_at: String::new(),
            content: String::new(),
            thinking: String::new(),
            tool_calls: vec![ToolCallInfo {
                name: "mcp__muop-agent__verify_start".into(),
                args: HashMap::new(),
                summary_label: "verify_start".into(),
                target_path: None,
                repo_tag: String::new(),
                tool_use_id: "toolu_9".into(),
                result_brief: String::new(),
                image_urls: Vec::new(),
            }],
            input_tokens: 0,
            output_tokens: 0,
            cache_read_tokens: 0,
            agent_name: String::new(),
            phase: String::new(),
            vietnamese_title: String::new(),
            vietnamese_detail: String::new(),
            provider: String::new(),
            model: String::new(),
            model_effort: String::new(),
            image_count: 0,
            image_urls: Vec::new(),
            file_names: Vec::new(),
            agy_result: None,
            pm_mode: false,
            hidden_pm_context: String::new(),
        }];
        attach_tool_results(&mut steps, &results);
        assert!(steps[0].tool_calls[0].result_brief.contains("jobId=job-7"));
    }

    #[test]
    fn queued_task_notification_becomes_system_step_once_and_completes_lane() {
        let note = "<task-notification>\n<tool-use-id>toolA</tool-use-id>\n<status>completed</status>\n<summary>Build A xong</summary>\n</task-notification>";
        let enqueue = json!({
            "type": "queue-operation",
            "operation": "enqueue",
            "timestamp": "2026-12-20T05:16:15.326Z",
            "content": note,
        });
        // Dòng remove (đã gom vào lượt) là bản sao: không tạo bước thứ hai
        let absorbed = json!({
            "type": "queue-operation",
            "operation": "remove",
            "timestamp": "2026-12-20T05:16:17.289Z",
            "content": note,
            "reason": "absorbed_mid_turn",
        });
        assert!(queued_user_text(&absorbed).is_none());
        assert!(build_queued_user_step(&absorbed, 5, String::new()).is_none());

        let step = build_queue_step(&enqueue, 7, "2026-12-20T05:16:15.326Z".to_string())
            .expect("bước thông báo");
        assert_eq!(step.step_type, "SYSTEM_MESSAGE");
        assert_eq!(step.content, "Tác vụ nền hoàn tất: Build A xong");
        assert!(build_queue_step(&absorbed, 8, String::new()).is_none());

        let mut spawns = vec![super::SpawnedAgent {
            step_index: 0,
            created_at: String::new(),
            tool_use_id: "toolA".into(),
            name: "general-purpose".into(),
            role: "A".into(),
            prompt: "Build A".into(),
            model: String::new(),
            agent_id: None,
            completed: false,
        }];
        lanes::record_queued_task_notification(&enqueue, &mut spawns);
        assert!(spawns[0].completed);
    }

    #[test]
    fn queued_message_absorbed_mid_turn_becomes_user_step() {
        let line = json!({
            "type": "queue-operation",
            "operation": "remove",
            "timestamp": "2026-12-11T04:22:41.710Z",
            "content": "Tin thứ hai: trả lời đúng một từ: BETA",
            "reason": "absorbed_mid_turn",
        });
        assert_eq!(
            queued_user_text(&line).as_deref(),
            Some("Tin thứ hai: trả lời đúng một từ: BETA")
        );
        let step = build_queued_user_step(&line, 5, "2026-12-11T04:22:41.710Z".to_string())
            .expect("bước người dùng");
        assert_eq!(step.step_type, "USER_INPUT");
        assert_eq!(step.content, "Tin thứ hai: trả lời đúng một từ: BETA");
    }

    #[test]
    fn other_queue_operations_are_not_user_steps() {
        let enqueue = json!({"type": "queue-operation", "operation": "enqueue"});
        let dequeue = json!({"type": "queue-operation", "operation": "dequeue"});
        let cancelled = json!({"type": "queue-operation", "operation": "remove", "reason": "cancelled", "content": "x"});
        assert!(queued_user_text(&enqueue).is_none());
        assert!(queued_user_text(&dequeue).is_none());
        assert!(queued_user_text(&cancelled).is_none());
    }
}

#[cfg(test)]
mod multi_root_index_tests {
    use super::*;
    use serde_json::json;

    fn temp_home(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "muop-claude-multiroot-{tag}-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write_jsonl(path: &Path, lines: &[Value]) {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).unwrap();
        }
        let body = lines
            .iter()
            .map(Value::to_string)
            .collect::<Vec<_>>()
            .join("\n");
        fs::write(path, format!("{body}\n")).unwrap();
    }

    #[test]
    fn two_roots_same_conversation_id_do_not_overwrite_index() {
        if std::env::var_os("MUOP_CLAUDE_MULTIROOT_TEST").is_none() {
            let home = temp_home("same-id");
            let status = std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "claude::code::transcript_index::multi_root_index_tests::two_roots_same_conversation_id_do_not_overwrite_index",
                ])
                .env("HOME", &home)
                .env("MUOP_CLAUDE_MULTIROOT_TEST", &home)
                .status()
                .unwrap();
            let _ = fs::remove_dir_all(&home);
            assert!(status.success());
            return;
        }

        const SID: &str = "dup-claude-42";
        const SB_ID: &str = "sb-111122223333";
        const MISSING_ID: &str = "sb-999988887777";

        let main_projects = projects_dir();
        let sb_projects = projects_dir_for(Some(SB_ID)).expect("sandbox projects_dir");
        let missing_projects = projects_dir_for(Some(MISSING_ID)).expect("missing projects_dir");

        // Kiểm tra paths.rs: Main giữ nguyên, sandbox trỏ đúng HOME riêng, id xấu trả None
        assert_eq!(
            projects_dir_for(None).as_deref(),
            Some(main_projects.as_path())
        );
        assert_eq!(
            projects_dir_for(Some("")).as_deref(),
            Some(main_projects.as_path())
        );
        assert_eq!(
            projects_dir_for(Some("main")).as_deref(),
            Some(main_projects.as_path())
        );
        assert!(projects_dir_for(Some("../escape")).is_none());
        assert!(claude_home_for(Some("../escape")).is_none());
        assert_ne!(sb_projects, main_projects);

        for acc in [SB_ID, MISSING_ID] {
            crate::infra::store::save_cli_sandbox_account(
                &crate::infra::store::CliSandboxAccountRow {
                    provider: "claude-cli".into(),
                    id: acc.into(),
                    label: acc.into(),
                    created_at: "2026-12-28T00:00:00Z".into(),
                    share_git: false,
                    share_ssh: false,
                },
            )
            .unwrap();
        }

        let main_file = main_projects.join("proj-a").join(format!("{SID}.jsonl"));
        let sb_file = sb_projects.join("proj-a").join(format!("{SID}.jsonl"));

        let main_lines = vec![
            json!({"type":"user","cwd":"/work/shared","timestamp":"2026-12-28T10:00:00Z","message":{"role":"user","content":"Main prompt"}}),
            json!({
                "type":"assistant","cwd":"/work/shared","timestamp":"2026-12-28T10:00:02Z",
                "message":{"id":"m-main-1","role":"assistant","model":"claude-sonnet-5-5","stop_reason":"tool_use",
                    "content":[
                        {"type":"text","text":"Main reply"},
                        {"type":"tool_use","id":"tool-main-w","name":"Write","input":{"file_path":"/work/shared/main.rs","content":"fn main() {}\n"}},
                        {"type":"tool_use","id":"tool-sub","name":"Agent","input":{"prompt":"Main sub prompt","description":"Main sub","subagent_type":"Explore"}}
                    ],
                    "usage":{"input_tokens":10,"output_tokens":5}}
            }),
            json!({
                "type":"user","cwd":"/work/shared","timestamp":"2026-12-28T10:00:03Z",
                "toolUseResult":{"agentId":"S1"},
                "message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tool-sub","content":"done"}]}
            }),
            json!({
                "type":"assistant","cwd":"/work/shared","timestamp":"2026-12-28T10:00:04Z",
                "message":{"id":"m-main-2","role":"assistant","model":"claude-sonnet-5-5","stop_reason":"end_turn",
                    "content":[{"type":"text","text":"Main done"}],
                    "usage":{"input_tokens":4,"output_tokens":2}}
            }),
        ];
        let mut sb_lines = vec![
            json!({"type":"user","cwd":"/work/shared","timestamp":"2026-12-28T11:00:00Z","message":{"role":"user","content":"Sandbox prompt"}}),
            json!({
                "type":"assistant","cwd":"/work/shared","timestamp":"2026-12-28T11:00:01Z",
                "message":{"id":"m-sb-1","role":"assistant","model":"claude-opus-5-5","stop_reason":"tool_use",
                    "content":[
                        {"type":"text","text":"Sandbox editing"},
                        {"type":"tool_use","id":"tool-sb-w","name":"Write","input":{"file_path":"/work/shared/sandbox.rs","content":"fn sb() {}\n"}},
                        {"type":"tool_use","id":"tool-sub","name":"Agent","input":{"prompt":"Sandbox sub prompt","description":"Sandbox sub","subagent_type":"Explore"}}
                    ],
                    "usage":{"input_tokens":20,"output_tokens":8}}
            }),
            json!({
                "type":"user","cwd":"/work/shared","timestamp":"2026-12-28T11:00:02Z",
                "toolUseResult":{"agentId":"S1"},
                "message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tool-sub","content":"done"}]}
            }),
            json!({
                "type":"assistant","cwd":"/work/shared","timestamp":"2026-12-28T11:00:03Z",
                "message":{"id":"m-sb-2","role":"assistant","model":"claude-opus-5-5","stop_reason":"end_turn",
                    "content":[{"type":"text","text":"Sandbox done"}],
                    "usage":{"input_tokens":6,"output_tokens":3}}
            }),
        ];
        write_jsonl(&main_file, &main_lines);
        write_jsonl(&sb_file, &sb_lines);

        // Subagent cùng agentId `S1` ở cả hai gốc: không được ghi đè chỉ mục nhau
        let main_sub = subagent_dir(&main_file).join("agent-S1.jsonl");
        let sb_sub = subagent_dir(&sb_file).join("agent-S1.jsonl");
        write_jsonl(
            &main_sub,
            &[
                json!({"type":"user","timestamp":"2026-12-28T10:00:02Z","message":{"role":"user","content":"Main sub prompt"}}),
                json!({"type":"assistant","timestamp":"2026-12-28T10:00:03Z","message":{"id":"ms1","role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"Main sub result"}]}}),
            ],
        );
        write_jsonl(
            &sb_sub,
            &[
                json!({"type":"user","timestamp":"2026-12-28T11:00:01Z","message":{"role":"user","content":"Sandbox sub prompt"}}),
                json!({"type":"assistant","timestamp":"2026-12-28T11:00:02Z","message":{"id":"ss1","role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"Sandbox sub result"}]}}),
            ],
        );

        let active = HashMap::new();
        let main_list = scan_sessions(&active);
        assert_eq!(main_list.len(), 1);
        assert_eq!(main_list[0].title, "Main prompt");

        // Chỉ mục Main giữ nguyên khóa cũ `SID` và không chứa `account_id`
        let main_state_raw =
            crate::infra::store::transcript_state_get("claude", SID).expect("main state key");
        assert!(!main_state_raw.contains("account_id"));

        // Quét sandbox gắn cliAccountId và khóa riêng `<account>::<id>`
        let sb_list = scan_sessions_in_root_with_account(&sb_projects, &active, Some(SB_ID));
        assert_eq!(sb_list.len(), 1);
        assert_eq!(sb_list[0].cli_account_id, SB_ID);
        assert_eq!(sb_list[0].session.title, "Sandbox prompt");
        assert_eq!(
            sb_list[0].session.files_touched[0].path,
            "/work/shared/sandbox.rs"
        );
        assert_eq!(sb_list[0].session.subagent_lanes.len(), 1);
        assert_eq!(
            sb_list[0].session.subagent_lanes[0].steps[1].content,
            "Sandbox sub result"
        );

        let sb_key = format!("{SB_ID}::{SID}");
        let sb_sub_key = format!("{SB_ID}::agent-S1");
        assert!(crate::infra::store::transcript_state_get("claude", &sb_key).is_some());
        assert!(crate::infra::store::transcript_state_get("claude", &sb_sub_key).is_some());
        assert!(!crate::infra::store::claude_line_rows(&sb_key, None, 20).is_empty());

        // Ghi nối thêm 1 bước vào sandbox: chỉ cập nhật sandbox, Main giữ nguyên
        sb_lines.push(json!({
            "type":"assistant","cwd":"/work/shared","timestamp":"2026-12-28T11:00:05Z",
            "message":{"id":"m-sb-3","role":"assistant","model":"claude-opus-5-5","stop_reason":"end_turn",
                "content":[{"type":"text","text":"Sandbox extra"}],
                "usage":{"input_tokens":2,"output_tokens":1}}
        }));
        write_jsonl(&sb_file, &sb_lines);

        let sb_detail = get_session_in_root_with_account(&sb_projects, Some(SB_ID), SID, &active)
            .expect("sandbox detail");
        assert_eq!(sb_detail.cli_account_id, SB_ID);
        assert_eq!(
            sb_detail.session.steps.last().unwrap().content,
            "Sandbox extra"
        );
        assert_eq!(sb_detail.session.steps.len(), 4);

        // Quét lại Main không ghi đè hoặc prune chỉ mục sandbox
        let main_again = scan_sessions(&active);
        assert_eq!(main_again[0].title, "Main prompt");
        assert_eq!(main_again[0].steps.len(), 3);
        assert_eq!(main_again[0].files_touched[0].path, "/work/shared/main.rs");
        assert_eq!(
            main_again[0].subagent_lanes[0].steps[1].content,
            "Main sub result"
        );
        assert!(crate::infra::store::transcript_state_get("claude", &sb_key).is_some());

        // Phân trang và gắn `cliAccountId` trên JSON trả ra
        let main_page =
            get_steps_page_in_root_with_account(&main_projects, None, SID, None, 10).unwrap();
        let sb_page =
            get_steps_page_in_root_with_account(&sb_projects, Some(SB_ID), SID, None, 10).unwrap();
        assert_eq!(main_page.cli_account_id, "");
        assert_eq!(sb_page.cli_account_id, SB_ID);
        assert_eq!(main_page.page.steps[0].content, "Main prompt");
        assert_eq!(sb_page.page.steps[0].content, "Sandbox prompt");
        assert_eq!(sb_page.page.steps.last().unwrap().content, "Sandbox extra");
        let main_json = serde_json::to_value(&main_page).unwrap();
        let sb_json = serde_json::to_value(&sb_page).unwrap();
        assert!(main_json.get("cliAccountId").is_none());
        assert_eq!(sb_json["cliAccountId"], SB_ID);

        // Chi tiết subagent theo từng gốc không lẫn nhau
        let main_sub_detail =
            claude_subagent_detail_in_root(&main_projects, None, SID, "tool-sub").unwrap();
        let sb_sub_detail =
            claude_subagent_detail_in_root(&sb_projects, Some(SB_ID), SID, "tool-sub").unwrap();
        assert_eq!(main_sub_detail.prompt, "Main sub prompt");
        assert_eq!(sb_sub_detail.prompt, "Sandbox sub prompt");
        assert_eq!(main_sub_detail.steps[1].content, "Main sub result");
        assert_eq!(sb_sub_detail.steps[1].content, "Sandbox sub result");

        // Watcher dùng danh sách gốc từ `scanner::watch`
        crate::scanner::watch::refresh_roots();
        let mut all_fps = HashMap::new();
        let watched = detect_changes_all_roots(&mut all_fps);
        assert!(watched.added);
        assert!(all_fps.contains_key(SID));
        assert!(all_fps.contains_key(&sb_key));

        // Gốc thiếu: trả rỗng/None, không lỗi
        assert!(list_session_fingerprints_in_root(&missing_projects).is_empty());
        assert!(scan_sessions_in_root(&missing_projects, &active, Some(MISSING_ID)).is_empty());
        assert!(get_session_in_root(&missing_projects, SID, &active).is_none());
        assert!(get_steps_page_in_root(&missing_projects, SID, None, 10).is_none());

        // Liên kết sang gốc sandbox thiếu: KHÔNG rơi về Main
        crate::infra::store::set_conversation_cli_account(SID, "claude-cli", MISSING_ID).unwrap();
        assert!(resolve_root_of(SID).is_none());
        assert!(get_steps_page_any_root(SID, None, 10).is_none());
        assert!(claude_subagent_detail(SID, "tool-sub").is_none());

        // Liên kết sang gốc sandbox có dữ liệu: resolve đúng gốc sandbox
        crate::infra::store::set_conversation_cli_account(SID, "claude-cli", SB_ID).unwrap();
        let (resolved, _) = resolve_root_of(SID).expect("resolved sandbox");
        assert_eq!(resolved.account_id.as_deref(), Some(SB_ID));
        assert_eq!(
            get_steps_page_any_root(SID, None, 10).unwrap().steps[0].content,
            "Sandbox prompt"
        );
        assert_eq!(
            claude_subagent_detail(SID, "tool-sub").unwrap().prompt,
            "Sandbox sub prompt"
        );
    }
}
