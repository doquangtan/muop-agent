//! Phân rã cửa sổ ngữ cảnh theo file cho Codex (`provider: "codex"`).
//!
//! Codex không có API trả phân rã token theo thành phần, nhưng ghi toàn bộ ngữ cảnh đã gửi vào file
//! rollout JSONL (`$CODEX_HOME/sessions/YYYY/MM/DD/rollout-*.jsonl`):
//! - `session_meta.payload.base_instructions` & `response_item` (`role=developer`/`system`)
//! - `response_item` (`role=user`): khối `# AGENTS.md instructions for <dir>` + `<INSTRUCTIONS>`,
//!   danh sách `## Skills` (`(file: .../SKILL.md)`), `<skill>` nạp trực tiếp, `<environment_context>`...
//! - `response_item`: tin người dùng, trả lời, suy luận (`reasoning`), lệnh gọi tool và **toàn văn**
//!   kết quả tool (`*_output`, không bị cắt như `result_brief`).
//! - `compacted`: đặt lại cửa sổ ngữ cảnh hoạt động khi Codex đã nén lịch sử.
//!
//! Tổng token là số đo thật (`session.context_tokens` từ `token_count.last_token_usage.input_tokens`);
//! từng thành phần được ước tính (≈ 4 byte UTF-8/token) và khớp về đúng tổng thật.

use super::estimate::{self, approx_tokens, limit_of_ids};
use super::sources::{
    self, SourceBuilder, GROUP_ATTACHMENT, GROUP_FILE, GROUP_INSTRUCTIONS, GROUP_MESSAGE,
    GROUP_SKILL, GROUP_SYSTEM,
};
use super::{
    file_name, ContextBreakdown, ContextCategory, ContextItem, ContextMessages, ContextSection,
    ContextToolUsage,
};
use crate::models::ConversationSession;
use serde_json::Value;
use std::collections::HashMap;
use std::fs::File;
use std::io::{BufRead, BufReader, Read};
use std::path::{Path, PathBuf};

/// Giới hạn đọc rollout để không tốn quá nhiều RAM/CPU với phiên rất dài.
const MAX_ROLLOUT_LINES: usize = 12_000;
const MAX_ROLLOUT_BYTES: u64 = 64 * 1024 * 1024;

pub(super) fn breakdown(
    session: &ConversationSession,
    limits: &HashMap<String, u64>,
) -> ContextBreakdown {
    if session.context_tokens == 0 {
        return ContextBreakdown::failure(
            &session.id,
            "Chưa có số liệu context cho conversation này (provider chưa báo số token)",
        );
    }
    if let Some((root, rollout)) = crate::scanner::codex_rollout::resolve_root_of(&session.id) {
        if let Some(parsed) = parse_codex_rollout(session, &rollout, &root.root, limits) {
            return parsed;
        }
    }
    // Nếu conversation đã liên kết với tài khoản sandbox Codex nhưng gốc thiếu/chưa có rollout,
    // không rơi về `estimate::from_session_with_files` (vì hàm đó đọc `AGENTS*.md` của Main).
    if crate::infra::store::get_conversation_cli_account(&session.id)
        .is_some_and(|r| r.provider == crate::cli_sandbox::CliKind::Codex.provider_key())
    {
        return ContextBreakdown::failure(
            &session.id,
            "Không tìm thấy dữ liệu rollout Codex cho tài khoản sandbox của hội thoại này",
        );
    }
    estimate::from_session_with_files(session, limits, "codex")
}

/// Phân rã cửa sổ ngữ cảnh Codex theo đúng gốc tài khoản (`None` / `""` = Main; `"sb-..."` = sandbox).
#[allow(dead_code)]
pub(super) fn breakdown_for_account(
    session: &ConversationSession,
    account_id: Option<&str>,
    limits: &HashMap<String, u64>,
) -> ContextBreakdown {
    if session.context_tokens == 0 {
        return ContextBreakdown::failure(
            &session.id,
            "Chưa có số liệu context cho conversation này (provider chưa báo số token)",
        );
    }
    let is_sandbox = account_id.is_some_and(|a| !a.trim().is_empty());
    if let Some(codex_home) = crate::scanner::codex_rollout::codex_home_for(account_id) {
        if let Some(rollout) =
            crate::scanner::codex_rollout::path_of_in_root(&codex_home, &session.id)
        {
            if let Some(parsed) = parse_codex_rollout(session, &rollout, &codex_home, limits) {
                return parsed;
            }
        }
    }
    if is_sandbox {
        return ContextBreakdown::failure(
            &session.id,
            "Không tìm thấy dữ liệu rollout Codex cho tài khoản sandbox đã chọn",
        );
    }
    estimate::from_session_with_files(session, limits, "codex")
}

#[derive(Default)]
struct SkillAccum {
    name: String,
    path: String,
    bytes: u64,
    inline: bool,
}

#[derive(Default)]
struct ReadFileAccum {
    bytes: u64,
    reads: usize,
    tool: String,
}

#[derive(Default)]
struct RolloutAccum {
    cwd: String,
    model: String,
    context_window: u64,
    base_instructions_bytes: u64,
    developer_bytes: u64,
    instruction_blocks: Vec<(Option<String>, String)>,
    skills: HashMap<String, SkillAccum>,
    attachments: HashMap<String, u64>,
    user_bytes: u64,
    assistant_bytes: u64,
    thinking_bytes: u64,
    call_map: HashMap<String, (String, Option<String>)>,
    per_tool: HashMap<String, (u64, u64)>,
    files_read: HashMap<String, ReadFileAccum>,
    compacted_count: usize,
}

impl RolloutAccum {
    fn reset_active_history(&mut self) {
        self.developer_bytes = 0;
        self.instruction_blocks.clear();
        self.skills.clear();
        self.attachments.clear();
        self.user_bytes = 0;
        self.assistant_bytes = 0;
        self.thinking_bytes = 0;
        self.call_map.clear();
        self.per_tool.clear();
        self.files_read.clear();
        self.compacted_count += 1;
    }

    fn record_skill(&mut self, name: String, path: String, bytes: u64, inline: bool) {
        if bytes == 0 {
            return;
        }
        let key = if !path.is_empty() {
            path.clone()
        } else {
            name.clone()
        };
        let entry = self.skills.entry(key).or_insert_with(|| SkillAccum {
            name: name.clone(),
            path: path.clone(),
            bytes: 0,
            inline,
        });
        entry.bytes += bytes;
        if inline {
            entry.inline = true;
        }
        if entry.name.is_empty() && !name.is_empty() {
            entry.name = name;
        }
        if entry.path.is_empty() && !path.is_empty() {
            entry.path = path;
        }
    }
}

fn s_field<'a>(v: &'a Value, key: &str) -> &'a str {
    v.get(key).and_then(Value::as_str).unwrap_or("")
}

fn base_instructions_len(v: Option<&Value>) -> u64 {
    match v {
        Some(Value::String(s)) => s.len() as u64,
        Some(Value::Object(o)) => o
            .get("text")
            .and_then(Value::as_str)
            .map(|s| s.len() as u64)
            .unwrap_or(0),
        _ => 0,
    }
}

fn extract_texts(v: Option<&Value>) -> Vec<String> {
    match v {
        Some(Value::String(s)) if !s.is_empty() => vec![s.clone()],
        Some(Value::Array(items)) => items
            .iter()
            .filter_map(|item| item.get("text").and_then(Value::as_str))
            .filter(|t| !t.is_empty())
            .map(ToString::to_string)
            .collect(),
        _ => Vec::new(),
    }
}

fn output_text_bytes(p: &Value) -> u64 {
    match p.get("output") {
        Some(Value::String(s)) => s.len() as u64,
        Some(Value::Array(items)) => items
            .iter()
            .filter_map(|i| i.get("text").and_then(Value::as_str))
            .map(|t| t.len() as u64)
            .sum(),
        Some(Value::Object(o)) => o
            .get("content")
            .and_then(Value::as_str)
            .map(|s| s.len() as u64)
            .unwrap_or_else(|| {
                serde_json::to_string(o)
                    .map(|s| s.len() as u64)
                    .unwrap_or(0)
            }),
        _ => 0,
    }
}

fn is_file_read_tool(name: &str) -> bool {
    matches!(
        name,
        "read_file" | "view_file" | "open_file" | "Read" | "read"
    )
}

fn resolve_tool_path(raw: &str, cwd: &str) -> String {
    let raw = raw.trim();
    if raw.starts_with('/') || cwd.is_empty() {
        raw.to_string()
    } else {
        Path::new(cwd).join(raw).display().to_string()
    }
}

fn tool_call_bytes_and_path(ptype: &str, p: &Value, cwd: &str) -> (String, u64, Option<String>) {
    let name_raw = s_field(p, "name");
    match ptype {
        "function_call" => {
            let name = if name_raw.is_empty() {
                "tool"
            } else {
                name_raw
            };
            let args_str = match p.get("arguments") {
                Some(Value::String(s)) => s.clone(),
                Some(other) => serde_json::to_string(other).unwrap_or_default(),
                None => String::new(),
            };
            let read_path = if is_file_read_tool(name) {
                serde_json::from_str::<Value>(&args_str).ok().and_then(|v| {
                    ["file_path", "path", "Path", "AbsolutePath"]
                        .iter()
                        .find_map(|k| v.get(*k).and_then(Value::as_str))
                        .filter(|s| !s.trim().is_empty())
                        .map(|s| resolve_tool_path(s, cwd))
                })
            } else {
                None
            };
            (
                name.to_string(),
                (name.len() + args_str.len()) as u64,
                read_path,
            )
        }
        "custom_tool_call" => {
            let name = if name_raw.is_empty() {
                "tool"
            } else {
                name_raw
            };
            let input = s_field(p, "input");
            (name.to_string(), (name.len() + input.len()) as u64, None)
        }
        "local_shell_call" => {
            let cmd = p
                .get("action")
                .map(|a| serde_json::to_string(a).unwrap_or_default())
                .unwrap_or_default();
            (
                "shell".to_string(),
                ("shell".len() + cmd.len()) as u64,
                None,
            )
        }
        _ => (String::new(), 0, None),
    }
}

/// Tách phần `## Skills` (danh sách `- <name>: <desc> (file: <path>)`) khỏi đoạn văn bản.
/// Trả về `(phần văn bản còn lại, danh sách skill (name, path, bytes))`.
pub(crate) fn extract_skills_section(text: &str) -> (String, Vec<(String, String, u64)>) {
    let marker_pos = text
        .find("\n## Skills\n")
        .map(|i| i + 1)
        .or_else(|| text.starts_with("## Skills\n").then_some(0))
        .or_else(|| text.find("\n### Available skills\n").map(|i| i + 1));
    let Some(pos) = marker_pos else {
        return (text.to_string(), Vec::new());
    };
    let before = text[..pos].trim_end().to_string();
    let skills_part = &text[pos..];
    let mut skills = Vec::new();
    for raw_line in skills_part.lines() {
        let line = raw_line.trim();
        let Some(rest) = line.strip_prefix("- ") else {
            continue;
        };
        if let Some((name, path)) = parse_codex_skill_line(rest) {
            skills.push((name, path, line.len() as u64));
        }
    }
    if skills.is_empty() {
        return (text.to_string(), Vec::new());
    }
    (before, skills)
}

/// Hỗ trợ cả hai dạng Codex dùng:
/// - `<name>: <desc> (file: /path/to/SKILL.md)`
/// - `<name> (/path/to/SKILL.md): <desc>`
fn parse_codex_skill_line(rest: &str) -> Option<(String, String)> {
    if let Some(idx) = rest.rfind("(file:") {
        let after = &rest[idx + "(file:".len()..];
        let close = after.find(')')?;
        let path = after[..close].trim();
        let name = rest
            .split_once(':')
            .map(|(n, _)| n.trim())
            .unwrap_or_default();
        if !name.is_empty() && !path.is_empty() {
            return Some((name.to_string(), path.to_string()));
        }
    }
    if let Some(open) = rest.find(" (") {
        let name = rest[..open].trim();
        let after = &rest[open + 2..];
        if let Some(close) = after.find("):") {
            let path = after[..close].trim();
            if !name.is_empty() && (path.contains('/') || path.contains('\\')) {
                return Some((name.to_string(), path.to_string()));
            }
        }
    }
    None
}

/// Parse `<skill>\n<name>...</name>\n<path>...</path>\n...\n</skill>`.
fn parse_inline_skill(text: &str) -> Option<(String, String)> {
    let trimmed = text.trim();
    if !trimmed.starts_with("<skill>") {
        return None;
    }
    let tag = |name: &str| -> String {
        let open = format!("<{name}>");
        let close = format!("</{name}>");
        trimmed
            .find(&open)
            .and_then(|s| {
                let rest = &trimmed[s + open.len()..];
                rest.find(&close).map(|e| rest[..e].trim().to_string())
            })
            .unwrap_or_default()
    };
    let name = tag("name");
    let path = tag("path");
    if name.is_empty() && path.is_empty() {
        return None;
    }
    let label = if name.is_empty() {
        file_name(&path)
    } else {
        name
    };
    Some((label, path))
}

/// Phân tích khối `# AGENTS.md instructions for <dir>` + `<INSTRUCTIONS>...</INSTRUCTIONS>`.
pub(crate) fn parse_agents_instructions_block(text: &str) -> Option<(Option<String>, String)> {
    let trimmed = text.trim();
    let dir_hint = trimmed
        .lines()
        .next()
        .and_then(|l| l.trim().strip_prefix("# AGENTS.md instructions for "))
        .map(|d| d.trim().to_string())
        .filter(|d| !d.is_empty());

    if let Some(open) = trimmed.find("<INSTRUCTIONS>") {
        let after = &trimmed[open + "<INSTRUCTIONS>".len()..];
        let body = match after.find("</INSTRUCTIONS>") {
            Some(close) => &after[..close],
            None => after,
        };
        return Some((dir_hint, body.trim().to_string()));
    }
    if dir_hint.is_some() {
        let body = trimmed
            .split_once('\n')
            .map(|(_, rest)| rest.trim().to_string())
            .unwrap_or_default();
        return Some((dir_hint, body));
    }
    None
}

fn classify_codex_tag(text: &str) -> Option<&'static str> {
    let t = text.trim_start();
    if t.starts_with("<environment_context>") {
        Some("environment_context")
    } else if t.starts_with("<permissions instructions>") || t.starts_with("<permissions>") {
        Some("permissions")
    } else if t.starts_with("<collaboration_mode>") {
        Some("collaboration_mode")
    } else if t.starts_with("<personality_spec>") {
        Some("personality_spec")
    } else if t.starts_with("<turn_aborted>") {
        Some("turn_aborted")
    } else if t.starts_with("<subagent_notification>") {
        Some("subagent_notification")
    } else if t.starts_with("<user_instructions>") {
        Some("user_instructions")
    } else {
        None
    }
}

fn codex_attachment_label(kind: &str) -> &'static str {
    match kind {
        "environment_context" => "Ngữ cảnh môi trường",
        "permissions" => "Quy tắc quyền hạn",
        "collaboration_mode" => "Chế độ cộng tác",
        "personality_spec" => "Phong cách phản hồi",
        "turn_aborted" => "Thông báo dừng lượt",
        "subagent_notification" => "Thông báo sub-agent",
        "user_instructions" => "Hướng dẫn người dùng",
        "compacted_summary" => "Tóm tắt lịch sử đã nén",
        _ => "Đính kèm hệ thống",
    }
}

fn apply_response_item(acc: &mut RolloutAccum, p: &Value) {
    let ptype = s_field(p, "type");
    match ptype {
        "message" => {
            let role = s_field(p, "role");
            let texts = extract_texts(p.get("content"));
            match role {
                "developer" | "system" => {
                    for text in texts {
                        let (rest, skills) = extract_skills_section(&text);
                        for (name, path, bytes) in skills {
                            acc.record_skill(name, path, bytes, false);
                        }
                        acc.developer_bytes += rest.len() as u64;
                    }
                }
                "user" => {
                    for text in texts {
                        if let Some((dir_hint, body)) = parse_agents_instructions_block(&text) {
                            let (instr_body, skills) = extract_skills_section(&body);
                            for (name, path, bytes) in skills {
                                acc.record_skill(name, path, bytes, false);
                            }
                            if !instr_body.trim().is_empty() {
                                acc.instruction_blocks.push((dir_hint, instr_body));
                            }
                        } else if let Some((name, path)) = parse_inline_skill(&text) {
                            acc.record_skill(name, path, text.len() as u64, true);
                        } else if let Some(tag) = classify_codex_tag(&text) {
                            match tag {
                                "permissions" | "collaboration_mode" | "personality_spec" => {
                                    acc.developer_bytes += text.len() as u64;
                                }
                                _ => {
                                    *acc.attachments.entry(tag.to_string()).or_default() +=
                                        text.len() as u64;
                                }
                            }
                        } else {
                            acc.user_bytes += text.len() as u64;
                        }
                    }
                }
                "assistant" => {
                    for text in texts {
                        acc.assistant_bytes += text.len() as u64;
                    }
                }
                _ => {}
            }
        }
        "reasoning" => {
            let summary_len: u64 = extract_texts(p.get("summary"))
                .iter()
                .map(|s| s.len() as u64)
                .sum();
            let content_len: u64 = extract_texts(p.get("content"))
                .iter()
                .map(|s| s.len() as u64)
                .sum();
            acc.thinking_bytes += summary_len + content_len;
        }
        "function_call" | "custom_tool_call" | "local_shell_call" => {
            let call_id = s_field(p, "call_id");
            let (name, bytes, read_path) = tool_call_bytes_and_path(ptype, p, &acc.cwd);
            if !name.is_empty() {
                acc.per_tool.entry(name.clone()).or_default().0 += bytes;
                if !call_id.is_empty() {
                    acc.call_map.insert(call_id.to_string(), (name, read_path));
                }
            }
        }
        _ if ptype.ends_with("_output") => {
            let call_id = s_field(p, "call_id");
            let bytes = output_text_bytes(p);
            if bytes == 0 {
                return;
            }
            if let Some((tool_name, read_path)) = acc.call_map.get(call_id).cloned() {
                acc.per_tool.entry(tool_name.clone()).or_default().1 += bytes;
                if let Some(path) = read_path {
                    let f = acc.files_read.entry(path).or_default();
                    f.bytes += bytes;
                    f.reads += 1;
                    if f.tool.is_empty() {
                        f.tool = tool_name;
                    }
                }
            } else {
                acc.per_tool.entry("tool".to_string()).or_default().1 += bytes;
            }
        }
        _ => {}
    }
}

/// Tìm danh sách file `AGENTS.override.md` / `AGENTS.md` trên đĩa theo thứ tự ưu tiên của Codex:
/// `$CODEX_HOME/AGENTS*.md`, sau đó từ gốc git đi xuống `dir`.
fn discover_codex_agent_files(dir: &Path, codex_home: &Path) -> Vec<(PathBuf, u64, String)> {
    let mut candidates: Vec<PathBuf> = Vec::new();
    let pick_in = |d: &Path| -> Option<PathBuf> {
        for name in ["AGENTS.override.md", "AGENTS.md"] {
            let p = d.join(name);
            if p.is_file() {
                return Some(p);
            }
        }
        None
    };

    if let Some(global) = pick_in(codex_home) {
        candidates.push(global);
    }

    // Tìm gốc git từ `dir` đi lên
    let mut chain: Vec<&Path> = Vec::new();
    let mut cur = Some(dir);
    let mut found_git = false;
    while let Some(d) = cur {
        chain.push(d);
        if d.join(".git").exists() {
            found_git = true;
            break;
        }
        cur = d.parent();
    }
    if !found_git {
        chain.truncate(1);
    }
    chain.reverse();
    for d in chain {
        if let Some(f) = pick_in(d) {
            if !candidates.contains(&f) {
                candidates.push(f);
            }
        }
    }

    let mut out = Vec::new();
    for path in candidates {
        let Ok(meta) = std::fs::metadata(&path) else {
            continue;
        };
        if meta.len() == 0 {
            continue;
        }
        // Chỉ đọc một mẫu đầu ngắn (256 byte) để đối chiếu xem file có nằm trong `<INSTRUCTIONS>` không
        let sample = File::open(&path)
            .ok()
            .and_then(|mut f| {
                let mut buf = vec![0u8; 256];
                let n = f.read(&mut buf).ok()?;
                buf.truncate(n);
                Some(String::from_utf8_lossy(&buf).trim().to_string())
            })
            .unwrap_or_default();
        out.push((path, meta.len(), sample));
    }
    out
}

/// Phân bổ các khối `<INSTRUCTIONS>` đã ghi trong rollout về từng file `AGENTS*.md`.
fn resolve_instruction_files(
    blocks: &[(Option<String>, String)],
    fallback_cwd: &str,
    codex_home: &Path,
) -> Vec<(String, u64, bool)> {
    // path -> (bytes, split_multi)
    let mut per_file: HashMap<String, (u64, bool)> = HashMap::new();
    for (dir_hint, body) in blocks {
        let body_bytes = body.len() as u64;
        if body_bytes == 0 {
            continue;
        }
        let dir_str = dir_hint
            .as_deref()
            .filter(|s| !s.is_empty())
            .unwrap_or(fallback_cwd);
        let candidates = if !dir_str.is_empty() && Path::new(dir_str).is_dir() {
            discover_codex_agent_files(Path::new(dir_str), codex_home)
        } else {
            Vec::new()
        };

        let matched: Vec<&(PathBuf, u64, String)> = candidates
            .iter()
            .filter(|(_, _, sample)| {
                let probe: String = sample.chars().take(60).collect();
                !probe.is_empty() && body.contains(&probe)
            })
            .collect();

        let chosen: Vec<(&PathBuf, u64)> = if !matched.is_empty() {
            matched.iter().map(|(p, len, _)| (p, *len)).collect()
        } else if candidates.len() == 1 {
            vec![(&candidates[0].0, candidates[0].1)]
        } else {
            Vec::new()
        };

        if chosen.is_empty() {
            let synthetic = if !dir_str.is_empty() {
                Path::new(dir_str).join("AGENTS.md").display().to_string()
            } else {
                "AGENTS.md".to_string()
            };
            let e = per_file.entry(synthetic).or_default();
            e.0 += body_bytes;
        } else if chosen.len() == 1 {
            let p = chosen[0].0.display().to_string();
            let e = per_file.entry(p).or_default();
            e.0 += body_bytes;
        } else {
            let weights: Vec<u64> = chosen.iter().map(|(_, len)| *len).collect();
            let shares = sources::allocate(body_bytes, &weights);
            for ((path, _), share) in chosen.into_iter().zip(shares) {
                if share == 0 {
                    continue;
                }
                let e = per_file.entry(path.display().to_string()).or_default();
                e.0 += share;
                e.1 = true;
            }
        }
    }
    let mut out: Vec<(String, u64, bool)> = per_file
        .into_iter()
        .map(|(p, (b, multi))| (p, b, multi))
        .collect();
    out.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    out
}

/// Phân tích file rollout Codex thành `ContextBreakdown` có phân rã theo file.
pub(crate) fn parse_codex_rollout(
    session: &ConversationSession,
    rollout_path: &Path,
    codex_home: &Path,
    limits: &HashMap<String, u64>,
) -> Option<ContextBreakdown> {
    let file = File::open(rollout_path).ok()?;
    let mut reader = BufReader::new(file);
    let mut buf: Vec<u8> = Vec::new();
    let mut read_bytes: u64 = 0;

    let mut acc = RolloutAccum {
        cwd: session.project_path.clone(),
        ..RolloutAccum::default()
    };

    for _ in 0..MAX_ROLLOUT_LINES {
        let remaining = MAX_ROLLOUT_BYTES.saturating_sub(read_bytes);
        if remaining == 0 {
            break;
        }
        buf.clear();
        let n = Read::take(&mut reader, remaining)
            .read_until(b'\n', &mut buf)
            .ok()?;
        if n == 0 {
            break;
        }
        read_bytes += n as u64;
        let Ok(v) = serde_json::from_slice::<Value>(&buf) else {
            continue;
        };
        let kind = s_field(&v, "type");
        let Some(p) = v.get("payload") else {
            continue;
        };
        match kind {
            "session_meta" => {
                let cwd = s_field(p, "cwd");
                if !cwd.is_empty() {
                    acc.cwd = cwd.to_string();
                }
                let bi = base_instructions_len(p.get("base_instructions"));
                if bi > 0 {
                    acc.base_instructions_bytes = bi;
                }
            }
            "turn_context" => {
                let cwd = s_field(p, "cwd");
                if !cwd.is_empty() {
                    acc.cwd = cwd.to_string();
                }
                let model = s_field(p, "model");
                if !model.is_empty() {
                    acc.model = format!("codex:{model}");
                }
                let bi = base_instructions_len(p.get("base_instructions"));
                if bi > 0 {
                    acc.base_instructions_bytes = bi;
                }
            }
            "compacted" => {
                acc.reset_active_history();
                if let Some(items) = p.get("replacement_history").and_then(Value::as_array) {
                    for item in items {
                        apply_response_item(&mut acc, item);
                    }
                } else {
                    let msg = s_field(p, "message");
                    if !msg.is_empty() {
                        *acc.attachments
                            .entry("compacted_summary".to_string())
                            .or_default() += msg.len() as u64;
                    }
                }
            }
            "event_msg" => match s_field(p, "type") {
                "task_started" => {
                    if let Some(win) = p.get("model_context_window").and_then(Value::as_u64) {
                        if win > 0 {
                            acc.context_window = win;
                        }
                    }
                }
                "token_count" => {
                    if let Some(win) = p
                        .get("info")
                        .and_then(|info| info.get("model_context_window"))
                        .and_then(Value::as_u64)
                    {
                        if win > 0 {
                            acc.context_window = win;
                        }
                    }
                }
                _ => {}
            },
            "response_item" => apply_response_item(&mut acc, p),
            _ => {}
        }
    }

    Some(build_codex_breakdown(session, &acc, codex_home, limits))
}

fn build_codex_breakdown(
    session: &ConversationSession,
    acc: &RolloutAccum,
    codex_home: &Path,
    limits: &HashMap<String, u64>,
) -> ContextBreakdown {
    let total = session.context_tokens;
    let max = {
        let from_limits = limit_of_ids(&session.context_model, &session.selected_model, limits);
        if from_limits > 0 {
            from_limits
        } else {
            acc.context_window
        }
    };
    let model = if !session.context_model.is_empty() {
        session.context_model.clone()
    } else if !acc.model.is_empty() {
        acc.model.clone()
    } else {
        session.selected_model.clone()
    };

    let instr_files = resolve_instruction_files(&acc.instruction_blocks, &acc.cwd, codex_home);
    let mut skills: Vec<&SkillAccum> = acc.skills.values().collect();
    skills.sort_by(|a, b| b.bytes.cmp(&a.bytes).then_with(|| a.name.cmp(&b.name)));
    let mut attachments: Vec<(&String, &u64)> = acc.attachments.iter().collect();
    attachments.sort_by(|a, b| b.1.cmp(a.1).then_with(|| a.0.cmp(b.0)));
    let mut files_read: Vec<(&String, &ReadFileAccum)> = acc.files_read.iter().collect();
    files_read.sort_by(|a, b| b.1.bytes.cmp(&a.1.bytes).then_with(|| a.0.cmp(b.0)));

    let system_raw = approx_tokens_len(acc.base_instructions_bytes + acc.developer_bytes);
    let instr_raw: Vec<u64> = instr_files
        .iter()
        .map(|(_, b, _)| approx_tokens_len(*b))
        .collect();
    let skill_raw: Vec<u64> = skills.iter().map(|s| approx_tokens_len(s.bytes)).collect();
    let att_raw: Vec<u64> = attachments
        .iter()
        .map(|(_, b)| approx_tokens_len(**b))
        .collect();
    let file_read_raw: Vec<u64> = files_read
        .iter()
        .map(|(_, f)| approx_tokens_len(f.bytes))
        .collect();
    let user_raw = approx_tokens_len(acc.user_bytes);
    let assistant_raw = approx_tokens_len(acc.assistant_bytes);
    let thinking_raw = approx_tokens_len(acc.thinking_bytes);
    let tool_call_raw: u64 = acc
        .per_tool
        .values()
        .map(|(c, _)| approx_tokens_len(*c))
        .sum();
    let total_tool_result_bytes: u64 = acc.per_tool.values().map(|(_, r)| *r).sum();
    let files_read_bytes_sum: u64 = files_read.iter().map(|(_, f)| f.bytes).sum();
    let non_file_tool_result_raw =
        approx_tokens_len(total_tool_result_bytes.saturating_sub(files_read_bytes_sum));

    // Gom toàn bộ trọng số để co tỉ lệ chính xác nếu tổng ước tính vượt `total` thật
    let mut all_weights: Vec<u64> = Vec::new();
    all_weights.push(system_raw);
    all_weights.extend_from_slice(&instr_raw);
    all_weights.extend_from_slice(&skill_raw);
    all_weights.extend_from_slice(&att_raw);
    all_weights.extend_from_slice(&file_read_raw);
    all_weights.push(user_raw);
    all_weights.push(assistant_raw);
    all_weights.push(thinking_raw);
    all_weights.push(tool_call_raw);
    all_weights.push(non_file_tool_result_raw);

    let measured_sum: u64 = all_weights.iter().sum();
    let scale = if measured_sum > total && measured_sum > 0 {
        total as f64 / measured_sum as f64
    } else {
        1.0
    };
    let allocated = if measured_sum > total {
        sources::allocate(total, &all_weights)
    } else {
        all_weights
    };

    let mut cursor = 0usize;
    let take_one = |c: &mut usize| -> u64 {
        let v = allocated[*c];
        *c += 1;
        v
    };
    let take_slice = |c: &mut usize, n: usize| -> Vec<u64> {
        let v = allocated[*c..*c + n].to_vec();
        *c += n;
        v
    };

    let system_tokens = take_one(&mut cursor);
    let instr_tokens = take_slice(&mut cursor, instr_raw.len());
    let skill_tokens = take_slice(&mut cursor, skill_raw.len());
    let att_tokens = take_slice(&mut cursor, att_raw.len());
    let file_read_tokens = take_slice(&mut cursor, file_read_raw.len());
    let user_tokens = take_one(&mut cursor);
    let assistant_tokens = take_one(&mut cursor);
    let thinking_tokens = take_one(&mut cursor);
    let tool_call_tokens = take_one(&mut cursor);
    let non_file_tool_result_tokens = take_one(&mut cursor);

    let accounted: u64 = allocated.iter().sum();
    let rest = total.saturating_sub(accounted);

    let instr_sum: u64 = instr_tokens.iter().sum();
    let skills_sum: u64 = skill_tokens.iter().sum();
    let att_sum: u64 = att_tokens.iter().sum();
    let file_read_sum: u64 = file_read_tokens.iter().sum();
    let tool_result_tokens = file_read_sum + non_file_tool_result_tokens;
    let msg_sum = user_tokens
        + assistant_tokens
        + thinking_tokens
        + tool_call_tokens
        + tool_result_tokens
        + att_sum;

    let mut categories = Vec::new();
    let mut add_cat = |id: &str, name: &str, tokens: u64, kind: &str| {
        if tokens > 0 {
            categories.push(ContextCategory {
                id: id.to_string(),
                name: name.to_string(),
                tokens,
                kind: kind.to_string(),
            });
        }
    };
    add_cat(
        "system_prompt",
        "System prompt (ước tính)",
        system_tokens,
        "used",
    );
    add_cat(
        "instructions",
        "Hướng dẫn project (ước tính)",
        instr_sum,
        "used",
    );
    add_cat("skills", "Skills (ước tính)", skills_sum, "used");
    add_cat("messages", "Tin nhắn & tool (ước tính)", msg_sum, "used");
    add_cat(
        "rest",
        "Định nghĩa tool & phần hệ thống chưa ghi trong rollout",
        rest,
        "used",
    );
    if max > total {
        add_cat("free_space", "Còn trống", max - total, "free");
    }

    let mut bld = SourceBuilder::new(total);
    let mut sections: Vec<ContextSection> = Vec::new();

    // 1. Instruction files (AGENTS.md / AGENTS.override.md)
    let mut instr_items: Vec<ContextItem> = Vec::new();
    for ((path, bytes, multi), tokens) in instr_files.iter().zip(instr_tokens.iter().copied()) {
        if tokens == 0 {
            continue;
        }
        let label = file_name(path);
        let note = if *multi {
            "Ước tính từ khối AGENTS.md trong rollout Codex theo tỉ lệ kích thước file."
        } else {
            "Ước tính (≈ 4 byte/token) từ khối AGENTS.md trong rollout Codex."
        };
        bld.add(
            format!("instruction:{path}"),
            GROUP_INSTRUCTIONS,
            label.clone(),
            path.clone(),
            *bytes,
            tokens,
            true,
            false,
            note,
        );
        instr_items.push(ContextItem {
            name: label,
            detail: path.clone(),
            tokens,
            deferred: false,
        });
    }
    if !instr_items.is_empty() {
        sections.push(ContextSection {
            id: "instructions".to_string(),
            title: "Hướng dẫn project".to_string(),
            total_tokens: instr_sum,
            items: instr_items,
        });
    }

    // 2. Skills
    let mut skill_items: Vec<ContextItem> = Vec::new();
    for (sk, tokens) in skills.iter().zip(skill_tokens.iter().copied()) {
        if tokens == 0 {
            continue;
        }
        let note = if sk.inline {
            "Skill đã được nạp toàn văn trong phiên Codex (ước tính từ rollout)."
        } else {
            "Mục skill trong danh sách nạp đầu phiên Codex (ước tính từ rollout)."
        };
        bld.add(
            format!("skill:{}", sk.name),
            GROUP_SKILL,
            sk.name.clone(),
            sk.path.clone(),
            sk.bytes,
            tokens,
            true,
            false,
            note,
        );
        skill_items.push(ContextItem {
            name: sk.name.clone(),
            detail: sk.path.clone(),
            tokens,
            deferred: false,
        });
    }
    if !skill_items.is_empty() {
        sections.push(ContextSection {
            id: "skills".to_string(),
            title: "Skills".to_string(),
            total_tokens: skills_sum,
            items: skill_items,
        });
    }

    // 3. Files read via file tools
    let mut read_items: Vec<ContextItem> = Vec::new();
    for ((path, agg), tokens) in files_read.iter().zip(file_read_tokens.iter().copied()) {
        if tokens == 0 {
            continue;
        }
        let label = file_name(path);
        let note = if agg.reads > 1 {
            format!(
                "Đọc {} lần qua công cụ {} (ước tính từ rollout).",
                agg.reads, agg.tool
            )
        } else {
            format!("Đọc qua công cụ {} (ước tính từ rollout).", agg.tool)
        };
        bld.add(
            format!("file:{path}"),
            GROUP_FILE,
            label.clone(),
            (*path).clone(),
            agg.bytes,
            tokens,
            true,
            false,
            &note,
        );
        read_items.push(ContextItem {
            name: label,
            detail: (*path).clone(),
            tokens,
            deferred: false,
        });
    }
    if !read_items.is_empty() {
        sections.push(ContextSection {
            id: "files_read".to_string(),
            title: "Tệp đã đọc trong hội thoại".to_string(),
            total_tokens: file_read_sum,
            items: read_items,
        });
    }

    // 4. System prompt & unlogged overhead
    bld.add(
        "system:system_prompt".to_string(),
        GROUP_SYSTEM,
        "System prompt".to_string(),
        String::new(),
        acc.base_instructions_bytes + acc.developer_bytes,
        system_tokens,
        true,
        false,
        "Ước tính từ base_instructions và thông điệp developer trong rollout Codex.",
    );
    bld.add(
        "system:unlogged".to_string(),
        GROUP_SYSTEM,
        "Định nghĩa tool & phần hệ thống chưa ghi".to_string(),
        String::new(),
        0,
        rest,
        true,
        false,
        "Phần chênh lệch giữa tổng token thật Codex báo và nội dung đã ghi trong rollout (schema tool tích hợp, reasoning mã hóa, chênh lệch tokenizer).",
    );

    // 5. Attachments
    let mut att_items: Vec<ContextItem> = Vec::new();
    for ((kind, bytes), tokens) in attachments.iter().zip(att_tokens.iter().copied()) {
        if tokens == 0 {
            continue;
        }
        let label = codex_attachment_label(kind).to_string();
        bld.add(
            format!("attachment:{kind}"),
            GROUP_ATTACHMENT,
            label.clone(),
            String::new(),
            **bytes,
            tokens,
            true,
            false,
            "",
        );
        att_items.push(ContextItem {
            name: label,
            detail: String::new(),
            tokens,
            deferred: false,
        });
    }

    // 6. Message parts
    let tool_res_label = if file_read_sum > 0 {
        "Kết quả tool khác"
    } else {
        "Kết quả tool"
    };
    for (id, label, tokens) in [
        ("message:user", "Tin nhắn người dùng", user_tokens),
        ("message:assistant", "Phản hồi của AI", assistant_tokens),
        ("message:thinking", "Suy nghĩ của AI", thinking_tokens),
        ("message:tool_call", "Lệnh gọi tool", tool_call_tokens),
        (
            "message:tool_result",
            tool_res_label,
            non_file_tool_result_tokens,
        ),
    ] {
        bld.add(
            id.to_string(),
            GROUP_MESSAGE,
            label.to_string(),
            String::new(),
            0,
            tokens,
            true,
            false,
            "",
        );
    }

    let mut tools_vec: Vec<ContextToolUsage> = acc
        .per_tool
        .iter()
        .map(|(name, (c, r))| ContextToolUsage {
            name: name.clone(),
            call_tokens: (approx_tokens_len(*c) as f64 * scale).round() as u64,
            result_tokens: (approx_tokens_len(*r) as f64 * scale).round() as u64,
        })
        .filter(|t| t.call_tokens + t.result_tokens > 0)
        .collect();
    tools_vec.sort_by(|a, b| {
        (b.call_tokens + b.result_tokens)
            .cmp(&(a.call_tokens + a.result_tokens))
            .then_with(|| a.name.cmp(&b.name))
    });

    let sources = bld.finish();
    let hints = sources::build_file_hints(&sources, total);
    let compact_note = if acc.compacted_count > 0 {
        " (tính từ mốc nén ngữ cảnh gần nhất)"
    } else {
        ""
    };

    let _ = approx_tokens;
    ContextBreakdown {
        ok: true,
        error: String::new(),
        conversation_id: session.id.clone(),
        provider: "codex".to_string(),
        model,
        estimated: true,
        source_note: format!(
            "Tổng token là số đo thật của Codex. Phân rã theo file và từng thành phần được ước tính (≈ 4 byte UTF-8/token) từ file rollout đầy đủ của phiên{compact_note}."
        ),
        total_tokens: total,
        max_tokens: max,
        percentage: if max > 0 {
            total as f64 * 100.0 / max as f64
        } else {
            0.0
        },
        auto_compact_threshold: None,
        categories,
        messages: Some(ContextMessages {
            user_tokens,
            assistant_tokens,
            thinking_tokens,
            tool_call_tokens,
            tool_result_tokens,
            attachment_tokens: att_sum,
            other_tokens: 0,
            tools: tools_vec,
            attachments: att_items,
        }),
        sections,
        sources,
        hints,
        fetched_at: chrono::Utc::now().to_rfc3339(),
    }
}

fn approx_tokens_len(bytes: u64) -> u64 {
    bytes.div_ceil(4)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::io::Write;
    use std::sync::atomic::{AtomicU32, Ordering};

    static SEQ: AtomicU32 = AtomicU32::new(0);

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "muop-codex-ctx-{tag}-{}-{}",
            std::process::id(),
            SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write_rollout(dir: &Path, lines: &[Value]) -> PathBuf {
        let p = dir.join("rollout.jsonl");
        let mut f = File::create(&p).unwrap();
        for l in lines {
            writeln!(f, "{l}").unwrap();
        }
        p
    }

    #[test]
    fn parses_codex_rollout_instructions_skills_files_and_hints() {
        let root = temp_dir("full");
        let proj = root.join("demo");
        let home = root.join("codex_home");
        std::fs::create_dir_all(proj.join(".git")).unwrap();
        std::fs::create_dir_all(&home).unwrap();
        let agents_content = format!("# Project Guide\n{}", "x".repeat(39_984));
        std::fs::write(proj.join("AGENTS.md"), &agents_content).unwrap();

        let instr_msg = format!(
            "# AGENTS.md instructions for {}\n\n<INSTRUCTIONS>\n{}\n\n## Skills\n- review: Code review (file: /h/.codex/skills/review/SKILL.md)\n</INSTRUCTIONS>",
            proj.display(),
            agents_content
        );
        let rollout = write_rollout(
            &root,
            &[
                json!({"type": "session_meta", "payload": {
                    "id": "c1", "cwd": proj.display().to_string(),
                    "base_instructions": {"text": "s".repeat(4000)}
                }}),
                json!({"type": "turn_context", "payload": {"cwd": proj.display().to_string(), "model": "gpt-6"}}),
                json!({"type": "response_item", "payload": {"type": "message", "role": "developer", "content": [{"type": "input_text", "text": "d".repeat(2000)}]}}),
                json!({"type": "response_item", "payload": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": instr_msg}]}}),
                json!({"type": "response_item", "payload": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "<environment_context><cwd>/demo</cwd></environment_context>"}]}}),
                json!({"type": "response_item", "payload": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "Sửa lỗi giúp"}]}}),
                json!({"type": "response_item", "payload": {"type": "function_call", "call_id": "call1", "name": "read_file", "arguments": "{\"path\":\"src/app.rs\"}"}}),
                json!({"type": "response_item", "payload": {"type": "function_call_output", "call_id": "call1", "output": "f".repeat(8000)}}),
                json!({"type": "response_item", "payload": {"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "Đã kiểm tra."}]}}),
            ],
        );

        let mut session = crate::context_usage::blank_session("c1", "codex");
        session.project_path = proj.display().to_string();
        session.context_tokens = 20_000;
        session.context_model = "codex:gpt-6".into();
        let mut limits = HashMap::new();
        limits.insert("codex:gpt-6".to_string(), 400_000u64);

        let b = parse_codex_rollout(&session, &rollout, &home, &limits).expect("parsed");
        assert!(b.ok && b.estimated);
        assert_eq!(b.provider, "codex");
        assert_eq!(b.total_tokens, 20_000);
        assert_eq!(b.max_tokens, 400_000);

        let agents_path = proj.join("AGENTS.md").display().to_string();
        let agents = b
            .sources
            .iter()
            .find(|s| s.id == format!("instruction:{agents_path}"))
            .expect("AGENTS.md source");
        assert_eq!(agents.group, GROUP_INSTRUCTIONS);
        assert_eq!(agents.tokens, 10_000);
        assert!((agents.percent - 50.0).abs() < 0.1);

        // Skill extracted from ## Skills
        let skill = b
            .sources
            .iter()
            .find(|s| s.id == "skill:review")
            .expect("skill source");
        assert_eq!(skill.group, GROUP_SKILL);
        assert_eq!(skill.path, "/h/.codex/skills/review/SKILL.md");

        // File read extracted from full function_call_output (8000 bytes -> 2000 tokens)
        let read_path = proj.join("src/app.rs").display().to_string();
        let read_src = b
            .sources
            .iter()
            .find(|s| s.id == format!("file:{read_path}"))
            .expect("read file source");
        assert_eq!(read_src.group, GROUP_FILE);
        assert_eq!(read_src.tokens, 2_000);

        // Sum of all sources equals exact total_tokens
        let sum: u64 = b.sources.iter().map(|s| s.tokens).sum();
        assert_eq!(sum, 20_000);

        // Warn hint fired for AGENTS.md (50% >= 10%)
        assert_eq!(b.hints.len(), 1);
        assert_eq!(b.hints[0].severity, "warn");
        assert_eq!(b.hints[0].source_id, format!("instruction:{agents_path}"));

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn splits_global_and_project_agents_md_and_handles_compacted() {
        let root = temp_dir("multi");
        let proj = root.join("repo");
        let home = root.join("codex_home");
        std::fs::create_dir_all(proj.join(".git")).unwrap();
        std::fs::create_dir_all(&home).unwrap();
        let global_txt = format!("GLOBAL_RULE_{}", "g".repeat(1000));
        let proj_txt = format!("PROJECT_RULE_{}", "p".repeat(3000));
        std::fs::write(home.join("AGENTS.md"), &global_txt).unwrap();
        std::fs::write(proj.join("AGENTS.md"), &proj_txt).unwrap();

        let merged = format!(
            "# AGENTS.md instructions for {}\n\n<INSTRUCTIONS>\n{global_txt}\n\n{proj_txt}\n</INSTRUCTIONS>",
            proj.display()
        );
        let rollout = write_rollout(
            &root,
            &[
                json!({"type": "session_meta", "payload": {"cwd": proj.display().to_string(), "base_instructions": {"text": "b".repeat(400)}}}),
                json!({"type": "response_item", "payload": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "old message".repeat(500)}]}}),
                json!({"type": "compacted", "payload": {"replacement_history": [
                    {"type": "message", "role": "user", "content": [{"type": "input_text", "text": merged}]},
                    {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "<skill>\n<name>my-skill</name>\n<path>/p/my-skill/SKILL.md</path>\nbody\n</skill>"}]}
                ]}}),
            ],
        );
        let mut session = crate::context_usage::blank_session("c2", "codex");
        session.project_path = proj.display().to_string();
        session.context_tokens = 1_500;
        session.context_model = "codex:gpt-6".into();
        let b = parse_codex_rollout(&session, &rollout, &home, &HashMap::new()).unwrap();
        assert!(b.source_note.contains("mốc nén ngữ cảnh"));
        let g_src = b
            .sources
            .iter()
            .find(|s| s.path == home.join("AGENTS.md").display().to_string())
            .expect("global AGENTS.md");
        let p_src = b
            .sources
            .iter()
            .find(|s| s.path == proj.join("AGENTS.md").display().to_string())
            .expect("project AGENTS.md");
        assert!(p_src.tokens > g_src.tokens);
        // Inline skill parsed
        assert!(b.sources.iter().any(|s| s.id == "skill:my-skill"));
        // Old pre-compaction message dropped
        assert_eq!(b.messages.as_ref().unwrap().user_tokens, 0);
        // Sum still matches real total_tokens
        assert_eq!(b.sources.iter().map(|s| s.tokens).sum::<u64>(), 1_500);

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn scales_proportionally_when_estimates_exceed_real_total() {
        let root = temp_dir("scale");
        let rollout = write_rollout(
            &root,
            &[
                json!({"type": "session_meta", "payload": {"cwd": "/virtual/p"}}),
                json!({"type": "response_item", "payload": {"type": "message", "role": "user", "content": [
                    {"type": "input_text", "text": format!("# AGENTS.md instructions for /virtual/p\n\n<INSTRUCTIONS>\n{}\n</INSTRUCTIONS>", "a".repeat(20_000))}
                ]}}),
                json!({"type": "response_item", "payload": {"type": "message", "role": "assistant", "content": [
                    {"type": "output_text", "text": "b".repeat(20_000)}
                ]}}),
            ],
        );
        let mut session = crate::context_usage::blank_session("c3", "codex");
        session.project_path = "/virtual/p".into();
        session.context_tokens = 4_000; // thấp hơn ước tính thô (~10K)
        let b = parse_codex_rollout(&session, &rollout, &root, &HashMap::new()).unwrap();
        assert_eq!(b.sources.iter().map(|s| s.tokens).sum::<u64>(), 4_000);
        assert!(b.sources.iter().all(|s| s.id != "system:unlogged"));

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn breakdown_uses_account_codex_home_for_agents_md() {
        if std::env::var_os("MUOP_CODEX_CTX_ACCOUNT_TEST").is_none() {
            let home = temp_dir("account-home");
            let status = std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "context_usage::codex::tests::breakdown_uses_account_codex_home_for_agents_md",
                ])
                .env("HOME", &home)
                .env("CODEX_HOME", home.join(".codex"))
                .env("MUOP_CODEX_CTX_ACCOUNT_TEST", &home)
                .status()
                .unwrap();
            let _ = std::fs::remove_dir_all(&home);
            assert!(status.success());
            return;
        }

        let cid = "01a29d4c-34dd-7771-be86-4163df6ed0e6";
        let sb_id = "sb-cccccccccccc";
        let missing_id = "sb-dddddddddddd";
        let home = std::path::PathBuf::from(std::env::var_os("HOME").unwrap());
        let proj = home.join("proj");
        std::fs::create_dir_all(proj.join(".git")).unwrap();

        let main_codex = crate::scanner::codex_rollout::codex_home();
        let sb_codex = crate::scanner::codex_rollout::codex_home_for(Some(sb_id)).unwrap();
        std::fs::create_dir_all(main_codex.join("sessions")).unwrap();
        std::fs::create_dir_all(sb_codex.join("sessions")).unwrap();

        for acc in [sb_id, missing_id] {
            crate::infra::store::save_cli_sandbox_account(
                &crate::infra::store::CliSandboxAccountRow {
                    provider: "codex".into(),
                    id: acc.into(),
                    label: acc.into(),
                    created_at: "2026-12-28T00:00:00Z".into(),
                    share_git: false,
                    share_ssh: false,
                },
            )
            .unwrap();
        }

        let main_rule = format!("MAIN_ONLY_RULE_{}", "m".repeat(400));
        let sb_rule = format!("SANDBOX_ONLY_RULE_{}", "s".repeat(400));
        std::fs::write(main_codex.join("AGENTS.md"), &main_rule).unwrap();
        std::fs::write(sb_codex.join("AGENTS.md"), &sb_rule).unwrap();

        let write_for = |codex_home: &Path, rule: &str| {
            let instr = format!(
                "# AGENTS.md instructions for {}\n\n<INSTRUCTIONS>\n{rule}\n</INSTRUCTIONS>",
                proj.display()
            );
            let p = codex_home
                .join("sessions")
                .join(format!("rollout-2026-12-28T10-00-00-{cid}.jsonl"));
            let lines = [
                json!({"type": "session_meta", "payload": {"id": cid, "cwd": proj.display().to_string()}}),
                json!({"type": "response_item", "payload": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": instr}]}}),
            ];
            let mut f = File::create(&p).unwrap();
            for l in lines {
                writeln!(f, "{l}").unwrap();
            }
        };
        write_for(&main_codex, &main_rule);
        write_for(&sb_codex, &sb_rule);

        let mut session = crate::context_usage::blank_session(cid, "codex");
        session.project_path = proj.display().to_string();
        session.context_tokens = 2_000;
        session.context_model = "codex:gpt-6".into();
        let limits = HashMap::new();

        let main_b = breakdown_for_account(&session, None, &limits);
        assert!(main_b
            .sources
            .iter()
            .any(|s| s.path == main_codex.join("AGENTS.md").display().to_string()));
        assert!(!main_b
            .sources
            .iter()
            .any(|s| s.path == sb_codex.join("AGENTS.md").display().to_string()));

        let sb_b = breakdown_for_account(&session, Some(sb_id), &limits);
        assert!(sb_b
            .sources
            .iter()
            .any(|s| s.path == sb_codex.join("AGENTS.md").display().to_string()));
        assert!(!sb_b
            .sources
            .iter()
            .any(|s| s.path == main_codex.join("AGENTS.md").display().to_string()));

        // Liên kết cid -> sandbox: breakdown() tự dùng CODEX_HOME của sandbox
        crate::infra::store::set_conversation_cli_account(cid, "codex", sb_id).unwrap();
        let auto_b = breakdown(&session, &limits);
        assert!(auto_b
            .sources
            .iter()
            .any(|s| s.path == sb_codex.join("AGENTS.md").display().to_string()));
        assert!(!auto_b
            .sources
            .iter()
            .any(|s| s.path == main_codex.join("AGENTS.md").display().to_string()));

        // Gốc thiếu không được rơi về AGENTS.md của Main
        let missing_b = breakdown_for_account(&session, Some(missing_id), &limits);
        assert!(!missing_b.ok);
        assert!(!missing_b
            .sources
            .iter()
            .any(|s| s.path == main_codex.join("AGENTS.md").display().to_string()));
    }

    #[test]
    fn falls_back_to_rollout_context_window_when_limits_missing() {
        let root = temp_dir("window-fallback");
        let rollout_token_count = write_rollout(
            &root,
            &[
                json!({"type": "session_meta", "payload": {"id": "w1", "cwd": "/work"}}),
                json!({"type": "event_msg", "payload": {"type": "task_started", "turn_id": "t1", "model_context_window": 200_000}}),
                json!({"type": "event_msg", "payload": {"type": "token_count", "info": {"model_context_window": 475_000}}}),
                json!({"type": "event_msg", "payload": {"type": "token_count", "info": {"model_context_window": 0}}}),
            ],
        );

        let mut session = crate::context_usage::blank_session("w1", "codex");
        session.context_tokens = 47_500;
        session.context_model = "codex:gpt-6.2-sol@sb-123".into();

        // Bảng limits rỗng -> lấy fallback 475_000 từ rollout
        let b = parse_codex_rollout(&session, &rollout_token_count, &root, &HashMap::new())
            .expect("parsed");
        assert_eq!(b.max_tokens, 475_000);
        assert!((b.percentage - 10.0).abs() < 0.01);
        assert!(b
            .categories
            .iter()
            .any(|c| c.id == "free_space" && c.tokens == 427_500));

        // Bảng limits đã có model (bỏ @sb-123) -> ưu tiên bảng limits
        let mut limits = HashMap::new();
        limits.insert("codex:gpt-6.2-sol".to_string(), 500_000u64);
        let b_lim = parse_codex_rollout(&session, &rollout_token_count, &root, &limits)
            .expect("parsed with limits");
        assert_eq!(b_lim.max_tokens, 500_000);
        assert!((b_lim.percentage - 9.5).abs() < 0.01);

        // Chỉ có task_started -> vẫn lấy được fallback
        let rollout_task = write_rollout(
            &root,
            &[
                json!({"type": "event_msg", "payload": {"type": "task_started", "turn_id": "t1", "model_context_window": 272_000}}),
            ],
        );
        let b_task =
            parse_codex_rollout(&session, &rollout_task, &root, &HashMap::new()).expect("parsed");
        assert_eq!(b_task.max_tokens, 272_000);

        let _ = std::fs::remove_dir_all(&root);
    }
}
