//! Nguồn token theo file/thành phần của cửa sổ ngữ cảnh: mỗi file hướng dẫn, file bộ nhớ,
//! skill, tool MCP, tệp đã đọc... chiếm bao nhiêu token, kèm gợi ý tối ưu.
//!
//! - Claude: thành phần lấy từ phân rã của CLI (`sections`, `categories`, `messages`) có token thật;
//!   attachment `instructions` đọc phần đầu transcript để chia theo tỉ lệ ký tự.
//! - agy và Codex: dùng chung kiểu `ContextSource`/`ContextHint`, hàm chia tỉ lệ `allocate` và
//!   sinh gợi ý `build_file_hints` ở đây.

use super::{file_name, ContextBreakdown};
use serde::Serialize;
use serde_json::Value;
use std::cmp::Reverse;
use std::collections::{HashMap, HashSet};
use std::fs::File;
use std::io::{BufRead, BufReader, Read};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::SystemTime;

/// Số dòng tối đa đọc ở đầu transcript để tìm bản ghi `instructions`.
const MAX_LINES: usize = 400;
/// Số byte tối đa đọc ở đầu transcript (kể cả dòng dài ~700 KB của bản ghi `instructions`).
const MAX_BYTES: u64 = 4 * 1024 * 1024;
/// Số gợi ý tối đa.
const MAX_HINTS: usize = 5;
/// Ngưỡng phần trăm cửa sổ để phát gợi ý.
const WARN_PERCENT: f64 = 10.0;
const INFO_PERCENT: f64 = 3.0;
const CACHE_MAX: usize = 32;

pub const GROUP_INSTRUCTIONS: &str = "instructions";
pub const GROUP_MEMORY: &str = "memory";
pub const GROUP_SKILL: &str = "skill";
pub const GROUP_MCP: &str = "mcp";
pub const GROUP_SYSTEM: &str = "system";
pub const GROUP_ATTACHMENT: &str = "attachment";
pub const GROUP_MESSAGE: &str = "message";
pub const GROUP_FILE: &str = "file";

const RENDERED_ID: &str = "instructions_rendered";

/// Một nguồn token (một file hoặc một thành phần).
#[derive(Debug, Clone, Default, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ContextSource {
    pub id: String,
    /// `instructions` | `memory` | `skill` | `mcp` | `system` | `attachment` | `message`
    pub group: String,
    pub label: String,
    /// Rỗng nếu không phải file
    pub path: String,
    /// 0 nếu không biết
    pub bytes: u64,
    pub tokens: u64,
    /// `tokens * 100 / totalTokens` của breakdown (0 nếu total = 0 hoặc mục chưa nạp)
    pub percent: f64,
    pub estimated: bool,
    /// `true` nếu chưa nạp vào context (tool trì hoãn): không cộng vào phần đang dùng
    pub deferred: bool,
    pub note: String,
}

/// Gợi ý tối ưu hiển thị cho người dùng (tiếng Việt).
#[derive(Debug, Clone, Default, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ContextHint {
    /// `warn` | `info`
    pub severity: String,
    pub source_id: String,
    pub title: String,
    pub detail: String,
}

/// Độ dài một file hướng dẫn trong attachment `instructions` (không giữ nội dung).
#[derive(Debug, Clone, PartialEq)]
pub struct InstructionFile {
    pub path: String,
    pub bytes: u64,
    pub chars: u64,
}

/// Kết quả đọc attachment `instructions` ở đầu transcript.
#[derive(Debug, Clone, PartialEq)]
pub struct InstructionFiles {
    pub files: Vec<InstructionFile>,
    /// Số ký tự của bản `rendered` mà CLI nạp vào prompt (nếu có)
    pub rendered_chars: Option<u64>,
}

// ---------------------------------------------------------------------------
// Đọc attachment `instructions` từ transcript
// ---------------------------------------------------------------------------

type InstructionCache = HashMap<(PathBuf, Option<SystemTime>), Option<InstructionFiles>>;
static INSTRUCTION_CACHE: OnceLock<Mutex<InstructionCache>> = OnceLock::new();

fn instruction_cache() -> &'static Mutex<InstructionCache> {
    INSTRUCTION_CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Đọc độ dài từng file hướng dẫn từ phần đầu transcript. Dừng ngay ở bản ghi `instructions` đầu tiên,
/// hoặc sau `MAX_LINES` dòng / `MAX_BYTES` byte. Kết quả được nhớ theo (đường dẫn, mtime).
pub fn read_instruction_files(transcript_path: &Path) -> Option<InstructionFiles> {
    let mtime = std::fs::metadata(transcript_path)
        .ok()
        .and_then(|m| m.modified().ok());
    let key = (transcript_path.to_path_buf(), mtime);
    if let Ok(guard) = instruction_cache().lock() {
        if let Some(hit) = guard.get(&key) {
            return hit.clone();
        }
    }
    let found = scan_instruction_files(transcript_path);
    if let Ok(mut guard) = instruction_cache().lock() {
        if guard.len() >= CACHE_MAX {
            guard.clear();
        }
        guard.insert(key, found.clone());
    }
    found
}

fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    haystack.windows(needle.len()).any(|w| w == needle)
}

fn scan_instruction_files(path: &Path) -> Option<InstructionFiles> {
    let mut reader = BufReader::new(File::open(path).ok()?);
    let mut buf: Vec<u8> = Vec::new();
    let mut read: u64 = 0;
    for _ in 0..MAX_LINES {
        let remaining = MAX_BYTES.saturating_sub(read);
        if remaining == 0 {
            return None;
        }
        buf.clear();
        // `take` chặn cả dòng rất dài: tổng byte đọc không bao giờ vượt MAX_BYTES
        let n = Read::take(&mut reader, remaining)
            .read_until(b'\n', &mut buf)
            .ok()?;
        if n == 0 {
            return None;
        }
        read += n as u64;
        if !contains(&buf, b"\"instructions\"") {
            continue;
        }
        let Ok(record) = serde_json::from_slice::<Value>(&buf) else {
            continue;
        };
        let Some(att) = record.get("attachment") else {
            continue;
        };
        if att.get("type").and_then(Value::as_str) != Some("instructions") {
            continue;
        }
        return Some(parse_instruction_record(&record, att)).filter(|i| !i.files.is_empty());
    }
    None
}

fn parse_instruction_record(record: &Value, att: &Value) -> InstructionFiles {
    let files = att
        .get("files")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|f| {
                    let content = f.get("content").and_then(Value::as_str).unwrap_or("");
                    let chars = content.chars().count() as u64;
                    (chars > 0).then(|| InstructionFile {
                        path: f
                            .get("path")
                            .and_then(Value::as_str)
                            .unwrap_or_default()
                            .to_string(),
                        bytes: content.len() as u64,
                        chars,
                    })
                })
                .collect()
        })
        .unwrap_or_default();
    // `rendered` là trường cấp ngoài của bản ghi (anh em với `attachment`); dự phòng: `attachment.rendered`
    let rendered_chars =
        rendered_len(record.get("rendered")).or_else(|| rendered_len(att.get("rendered")));
    InstructionFiles {
        files,
        rendered_chars,
    }
}

/// Số ký tự của bản `rendered`: chuỗi, hoặc mảng phần tử có `content` (chuỗi hoặc mảng khối `{type:text, text}`).
fn rendered_len(v: Option<&Value>) -> Option<u64> {
    fn content_len(c: &Value) -> u64 {
        match c {
            Value::String(t) => t.chars().count() as u64,
            Value::Array(blocks) => blocks
                .iter()
                .filter_map(|b| b.get("text").and_then(Value::as_str))
                .map(|t| t.chars().count() as u64)
                .sum(),
            _ => 0,
        }
    }
    match v? {
        Value::String(t) => Some(t.chars().count() as u64),
        Value::Array(items) => Some(
            items
                .iter()
                .map(|it| match it.get("content") {
                    Some(c) => content_len(c),
                    None => content_len(it),
                })
                .sum(),
        ),
        _ => None,
    }
}

// ---------------------------------------------------------------------------
// Ghép nguồn
// ---------------------------------------------------------------------------

pub(super) fn percent_of(tokens: u64, total: u64) -> f64 {
    if total == 0 {
        0.0
    } else {
        tokens as f64 * 100.0 / total as f64
    }
}

/// Chia `total` theo tỉ lệ `weights` sao cho tổng đúng bằng `total` (phần dư chia theo phần thập phân lớn nhất).
pub(super) fn allocate(total: u64, weights: &[u64]) -> Vec<u64> {
    let sum: u128 = weights.iter().map(|w| *w as u128).sum();
    if sum == 0 {
        return vec![0; weights.len()];
    }
    let mut out: Vec<u64> = weights
        .iter()
        .map(|w| (total as u128 * *w as u128 / sum) as u64)
        .collect();
    let rest = total.saturating_sub(out.iter().sum::<u64>()) as usize;
    let mut order: Vec<usize> = (0..weights.len()).collect();
    order.sort_by_key(|&i| Reverse((total as u128 * weights[i] as u128) % sum));
    for &i in order.iter().take(rest) {
        out[i] += 1;
    }
    out
}

fn attachment_label(name: &str) -> String {
    match name {
        "instructions" => "Hướng dẫn project",
        "prompt_snapshot" => "Bản chụp system prompt",
        "skill_listing" => "Danh sách skill",
        "agent_listing_delta" => "Danh sách agent",
        "session_context" => "Ngữ cảnh phiên",
        "deferred_tools_delta" => "Tool trì hoãn (thay đổi)",
        "mcp_instructions_delta" => "Hướng dẫn MCP (thay đổi)",
        "environment" => "Môi trường",
        "model" => "Model",
        other => other,
    }
    .to_string()
}

pub(super) struct SourceBuilder {
    total: u64,
    items: Vec<ContextSource>,
    seen: HashSet<String>,
}

impl SourceBuilder {
    pub(super) fn new(total: u64) -> Self {
        Self {
            total,
            items: Vec::new(),
            seen: HashSet::new(),
        }
    }

    pub(super) fn len(&self) -> usize {
        self.items.len()
    }

    pub(super) fn id_at(&self, index: usize) -> Option<&str> {
        self.items.get(index).map(|i| i.id.as_str())
    }

    pub(super) fn finish(mut self) -> Vec<ContextSource> {
        self.items
            .sort_by(|a, b| b.tokens.cmp(&a.tokens).then_with(|| a.id.cmp(&b.id)));
        self.items
    }

    #[allow(clippy::too_many_arguments)]
    pub(super) fn add(
        &mut self,
        id: String,
        group: &str,
        label: String,
        path: String,
        bytes: u64,
        tokens: u64,
        estimated: bool,
        deferred: bool,
        note: &str,
    ) {
        if tokens == 0 {
            return;
        }
        let mut unique = id.clone();
        let mut n = 2;
        while !self.seen.insert(unique.clone()) {
            unique = format!("{id}#{n}");
            n += 1;
        }
        self.items.push(ContextSource {
            id: unique,
            group: group.to_string(),
            label,
            path,
            bytes,
            tokens,
            percent: if deferred {
                0.0
            } else {
                percent_of(tokens, self.total)
            },
            estimated,
            deferred,
            note: note.to_string(),
        });
    }
}

/// Dựng danh sách nguồn và gợi ý từ phân rã đã parse. `instr` là kết quả đọc transcript (có thể `None`).
pub fn build_sources(
    b: &ContextBreakdown,
    instr: Option<&InstructionFiles>,
) -> (Vec<ContextSource>, Vec<ContextHint>) {
    let mut bld = SourceBuilder::new(b.total_tokens);

    // 1. Thành phần có token thật từ CLI
    for c in &b.categories {
        let key = format!("{} {}", c.id, c.name).to_lowercase();
        let is_system = key.contains("system") && c.kind == "used";
        if is_system {
            bld.add(
                format!("system:{}", c.id),
                GROUP_SYSTEM,
                c.name.clone(),
                String::new(),
                0,
                c.tokens,
                false,
                false,
                "",
            );
        }
    }
    for section in &b.sections {
        for item in &section.items {
            match section.id.as_str() {
                "memory_files" => {
                    let (kind, path) = item
                        .detail
                        .split_once(" · ")
                        .map(|(k, p)| (k.to_string(), p.to_string()))
                        .unwrap_or_else(|| (String::new(), String::new()));
                    let label = if path.is_empty() {
                        item.name.clone()
                    } else {
                        file_name(&path)
                    };
                    bld.add(
                        format!(
                            "memory:{}",
                            if path.is_empty() { &item.name } else { &path }
                        ),
                        GROUP_MEMORY,
                        label,
                        path,
                        0,
                        item.tokens,
                        false,
                        false,
                        &kind,
                    );
                }
                "skills" => bld.add(
                    format!("skill:{}", item.name),
                    GROUP_SKILL,
                    item.name.clone(),
                    String::new(),
                    0,
                    item.tokens,
                    false,
                    false,
                    &item.detail,
                ),
                "mcp_instructions" => bld.add(
                    format!("mcp_instructions:{}", item.name),
                    GROUP_MCP,
                    format!("MCP server instructions · {}", item.name),
                    String::new(),
                    0,
                    item.tokens,
                    false,
                    false,
                    "",
                ),
                "mcp_tools" => bld.add(
                    format!("mcp_tool:{}", item.name),
                    GROUP_MCP,
                    item.name.clone(),
                    String::new(),
                    0,
                    item.tokens,
                    false,
                    item.deferred,
                    &item.detail,
                ),
                "slash_commands" => bld.add(
                    "system:slash_commands".to_string(),
                    GROUP_SYSTEM,
                    format!("Slash commands ({})", item.name),
                    String::new(),
                    0,
                    item.tokens,
                    false,
                    false,
                    "",
                ),
                "agents" => bld.add(
                    format!("agent:{}", item.name),
                    GROUP_SYSTEM,
                    format!("Agent · {}", item.name),
                    String::new(),
                    0,
                    item.tokens,
                    false,
                    false,
                    &item.detail,
                ),
                _ => {}
            }
        }
    }

    let messages = b.messages.as_ref();
    let instr_tokens = messages
        .and_then(|m| m.attachments.iter().find(|a| a.name == "instructions"))
        .map(|a| a.tokens)
        .unwrap_or(0);
    let instr = instr.filter(|i| instr_tokens > 0 && !i.files.is_empty());

    // 2. Attachment (instructions tách theo file ở bước 3)
    if let Some(m) = messages {
        for a in &m.attachments {
            if a.name == "instructions" && instr.is_some() {
                continue;
            }
            bld.add(
                format!("attachment:{}", a.name),
                GROUP_ATTACHMENT,
                attachment_label(&a.name),
                String::new(),
                0,
                a.tokens,
                false,
                false,
                "",
            );
        }
    }

    // 3. Tách instructions theo file (tỉ lệ theo số ký tự)
    let mut largest: Option<(String, String)> = None; // (id, nhãn) của file lớn nhất
    let mut instr_total_tokens = 0u64;
    if let Some(i) = instr {
        let weights: Vec<u64> = i.files.iter().map(|f| f.chars).collect();
        let shares = allocate(instr_tokens, &weights);
        let mut best = 0u64;
        for (f, tokens) in i.files.iter().zip(shares) {
            let label = file_name(&f.path);
            let before = bld.len();
            bld.add(
                format!("instruction:{}", f.path),
                GROUP_INSTRUCTIONS,
                label.clone(),
                f.path.clone(),
                f.bytes,
                tokens,
                true,
                false,
                "Ước tính theo tỉ lệ số ký tự trong attachment hướng dẫn project.",
            );
            instr_total_tokens += tokens;
            if bld.len() > before && tokens >= best {
                best = tokens;
                if let Some(id) = bld.id_at(before) {
                    largest = Some((id.to_string(), label));
                }
            }
        }
    }

    // 4. Phần chưa gán (`otherTokens`)
    let other = messages.map(|m| m.other_tokens).unwrap_or(0);
    let mut rendered_total = 0u64;
    let rendered_matches = instr.is_some_and(|i| {
        let files_chars: u64 = i.files.iter().map(|f| f.chars).sum();
        i.rendered_chars
            .is_some_and(|r| (r as f64 - files_chars as f64).abs() <= 0.1 * files_chars as f64)
            && other as f64 >= 0.5 * instr_tokens as f64
    });
    if rendered_matches {
        rendered_total = other;
        bld.add(
            RENDERED_ID.to_string(),
            GROUP_INSTRUCTIONS,
            "Bản render của hướng dẫn project (CLI đếm trùng nội dung)".to_string(),
            String::new(),
            0,
            other,
            true,
            false,
            "Có vẻ cùng nội dung với các file hướng dẫn ở trên; API thật cũng tính khoảng này nên mỗi lượt vẫn tốn token.",
        );
    } else {
        bld.add(
            "unattributed".to_string(),
            GROUP_MESSAGE,
            "Chưa phân loại".to_string(),
            String::new(),
            0,
            other,
            true,
            false,
            "",
        );
    }

    // 5. Tin nhắn thật
    if let Some(m) = messages {
        for (id, label, tokens) in [
            ("message:user", "Tin nhắn người dùng", m.user_tokens),
            ("message:assistant", "Phản hồi của AI", m.assistant_tokens),
            ("message:thinking", "Suy nghĩ của AI", m.thinking_tokens),
            ("message:tool_call", "Lệnh gọi tool", m.tool_call_tokens),
            ("message:tool_result", "Kết quả tool", m.tool_result_tokens),
        ] {
            bld.add(
                id.to_string(),
                GROUP_MESSAGE,
                label.to_string(),
                String::new(),
                0,
                tokens,
                false,
                false,
                "",
            );
        }
    }

    let sources = bld.finish();

    let hints = build_hints(
        &sources,
        b.total_tokens,
        largest.as_ref(),
        instr_total_tokens + rendered_total,
        rendered_matches,
    );
    (sources, hints)
}

/// Sinh gợi ý tối ưu tiếng Việt cho các file hướng dẫn / bộ nhớ (dùng chung cho agy và Codex).
pub(super) fn build_file_hints(sources: &[ContextSource], total: u64) -> Vec<ContextHint> {
    build_hints(sources, total, None, 0, false)
}

fn format_k(tokens: u64) -> String {
    if tokens >= 1000 {
        format!("{}K", (tokens + 500) / 1000)
    } else {
        tokens.to_string()
    }
}

fn build_hints(
    sources: &[ContextSource],
    total: u64,
    largest: Option<&(String, String)>,
    related_tokens: u64,
    rendered_matches: bool,
) -> Vec<ContextHint> {
    let mut hints: Vec<ContextHint> = Vec::new();
    if let (true, Some((id, label))) = (rendered_matches, largest) {
        hints.push(ContextHint {
            severity: "warn".to_string(),
            source_id: id.clone(),
            title: format!(
                "Tổng token liên quan đến {label} ≈ {} ({:.0}% cửa sổ)",
                format_k(related_tokens),
                percent_of(related_tokens, total)
            ),
            detail: "Gồm nội dung các file hướng dẫn và bản render mà CLI đếm thêm; cả hai đều được nạp mỗi lượt. Rút gọn file lớn nhất sẽ giảm cả hai phần.".to_string(),
        });
    }
    let mut files: Vec<&ContextSource> = sources
        .iter()
        .filter(|s| {
            (s.group == GROUP_INSTRUCTIONS || s.group == GROUP_MEMORY)
                && s.id != RENDERED_ID
                && s.percent >= INFO_PERCENT
        })
        .collect();
    files.sort_by(|a, b| b.percent.total_cmp(&a.percent));
    for s in files {
        let warn = s.percent >= WARN_PERCENT;
        let size = if s.bytes > 0 {
            format!("{} KB ≈ ", (s.bytes + 512) / 1024)
        } else {
            "≈ ".to_string()
        };
        hints.push(ContextHint {
            severity: if warn { "warn" } else { "info" }.to_string(),
            source_id: s.id.clone(),
            title: format!("{} chiếm {:.0}% cửa sổ ngữ cảnh", s.label, s.percent),
            detail: format!(
                "{size}{} token và được nạp MỖI lượt. Gợi ý: rút gọn, tách phần chi tiết sang docs/ và chỉ giữ mục lục trong file này.",
                format_k(s.tokens)
            ),
        });
    }
    // warn trước info (sort ổn định giữ thứ tự theo phần trăm giảm dần)
    hints.sort_by_key(|h| h.severity != "warn");
    hints.truncate(MAX_HINTS);
    hints
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::context_usage::{parse_claude_with, ContextCategory};
    use serde_json::json;
    use std::io::Write;
    use std::sync::atomic::{AtomicU32, Ordering};

    static SEQ: AtomicU32 = AtomicU32::new(0);

    fn temp_file(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "muop-ctx-src-{}-{}",
            std::process::id(),
            SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir.join(name)
    }

    fn write_lines(path: &Path, lines: &[String]) {
        let mut f = File::create(path).unwrap();
        for l in lines {
            writeln!(f, "{l}").unwrap();
        }
    }

    fn instructions_record(files: &[(&str, usize)], rendered: Option<usize>) -> String {
        let files: Vec<Value> = files
            .iter()
            .map(|(p, n)| json!({"path": p, "type": "Project", "content": "a".repeat(*n)}))
            .collect();
        let att = json!({"type": "instructions", "files": files});
        // Hình dạng thật: `rendered` là trường cấp ngoài, mảng `[{content}]`
        let mut rec = json!({"type": "attachment", "attachment": att});
        if let Some(r) = rendered {
            rec["rendered"] = json!([{"content": "r".repeat(r)}]);
            rec["renderedRole"] = json!("user");
        }
        rec.to_string()
    }

    fn raw(instr_tokens: u64, other: u64) -> Value {
        json!({
            "categories": [
                {"id": "system_prompt", "name": "System prompt", "tokens": 3000, "kind": "used"},
                {"id": "messages", "name": "Messages", "tokens": 189000, "kind": "used"},
                {"id": "free_space", "name": "Free space", "tokens": 700000, "kind": "free"}
            ],
            "totalTokens": 200000, "maxTokens": 1000000, "model": "m",
            "memoryFiles": [{"path": "/h/.claude/memory/MEMORY.md", "type": "AutoMem", "tokens": 800}],
            "mcpTools": [
                {"name": "mcp__x__a", "serverName": "x", "tokens": 99, "isLoaded": false},
                {"name": "mcp__x__b", "serverName": "x", "tokens": 50, "isLoaded": true}
            ],
            "skills": {"skillFrontmatter": [{"name": "loop", "source": "built-in", "tokens": 115}]},
            "messageBreakdown": {
                "userMessageTokens": 15, "assistantMessageTokens": 20,
                "toolCallTokens": 0, "toolResultTokens": 0,
                "unattributedTokens": other, "redirectedContextTokens": 0,
                "attachmentsByType": [
                    {"name": "instructions", "tokens": instr_tokens},
                    {"name": "prompt_snapshot", "tokens": 16000},
                    {"name": "weird_kind", "tokens": 10}
                ]
            }
        })
    }

    fn two_files() -> InstructionFiles {
        InstructionFiles {
            files: vec![
                InstructionFile {
                    path: "/p/AGENTS.md".into(),
                    bytes: 3000,
                    chars: 3000,
                },
                InstructionFile {
                    path: "/p/CLAUDE.md".into(),
                    bytes: 1001,
                    chars: 1000,
                },
            ],
            rendered_chars: None,
        }
    }

    #[test]
    fn reads_instruction_files_and_real_bytes() {
        let p = temp_file("a.jsonl");
        write_lines(
            &p,
            &[
                json!({"type": "user", "message": "hi"}).to_string(),
                instructions_record(&[("/p/AGENTS.md", 300), ("/p/CLAUDE.md", 100)], Some(400)),
            ],
        );
        let got = read_instruction_files(&p).expect("có instructions");
        assert_eq!(got.files.len(), 2);
        assert_eq!(got.files[0].path, "/p/AGENTS.md");
        assert_eq!((got.files[0].bytes, got.files[0].chars), (300, 300));
        assert_eq!(got.rendered_chars, Some(400));
    }

    #[test]
    fn multibyte_content_counts_chars_and_bytes_separately() {
        let p = temp_file("m.jsonl");
        let rec = json!({"type": "attachment", "attachment": {
            "type": "instructions",
            "files": [{"path": "/p/A.md", "type": "Project", "content": "đđđđ"}]
        }});
        write_lines(&p, &[rec.to_string()]);
        let got = read_instruction_files(&p).unwrap();
        assert_eq!((got.files[0].chars, got.files[0].bytes), (4, 8));
    }

    #[test]
    fn none_without_instructions_record() {
        let p = temp_file("b.jsonl");
        write_lines(
            &p,
            &[
                json!({"type": "user", "message": "xin hướng \"instructions\""}).to_string(),
                json!({"type": "attachment", "attachment": {"type": "skill_listing"}}).to_string(),
            ],
        );
        assert!(read_instruction_files(&p).is_none());
        assert!(read_instruction_files(&temp_file("missing.jsonl")).is_none());
    }

    #[test]
    fn stops_at_first_instructions_record_without_reading_the_rest() {
        let p = temp_file("c.jsonl");
        let mut f = File::create(&p).unwrap();
        writeln!(f, "{}", instructions_record(&[("/p/A.md", 50)], None)).unwrap();
        // Phần sau không phải JSON/UTF-8 hợp lệ: nếu bị đọc thì sẽ lỗi hoặc đổi kết quả
        f.write_all(&[0xff, 0xfe, b'\n', b'{', b'\n']).unwrap();
        drop(f);
        let got = read_instruction_files(&p).unwrap();
        assert_eq!(got.files.len(), 1);
    }

    #[test]
    fn respects_line_and_byte_limits() {
        // Quá 400 dòng
        let p = temp_file("d.jsonl");
        let mut lines: Vec<String> = (0..MAX_LINES)
            .map(|i| json!({"type": "user", "n": i}).to_string())
            .collect();
        lines.push(instructions_record(&[("/p/A.md", 10)], None));
        write_lines(&p, &lines);
        assert!(read_instruction_files(&p).is_none());

        // Quá 4 MB: dòng đệm 4,5 MB chặn trước bản ghi instructions
        let q = temp_file("e.jsonl");
        write_lines(
            &q,
            &[
                format!("{{\"pad\":\"{}\"}}", "x".repeat(4_500_000)),
                instructions_record(&[("/p/A.md", 10)], None),
            ],
        );
        assert!(read_instruction_files(&q).is_none());

        // Dòng instructions lớn (~700 KB) vẫn đọc được
        let r = temp_file("f.jsonl");
        write_lines(&r, &[instructions_record(&[("/p/A.md", 700_000)], None)]);
        assert_eq!(read_instruction_files(&r).unwrap().files[0].chars, 700_000);
    }

    #[test]
    fn allocate_sums_exactly_and_follows_weights() {
        assert_eq!(allocate(1000, &[3000, 1000]), vec![750, 250]);
        let v = allocate(100, &[1, 1, 1]);
        assert_eq!(v.iter().sum::<u64>(), 100);
        assert_eq!(allocate(5, &[0, 0]), vec![0, 0]);
    }

    #[test]
    fn splits_instructions_by_file_and_sums_to_attachment() {
        let instr = two_files();
        let b = parse_claude_with("c", &raw(1000, 0), Some(&instr));
        let files: Vec<&ContextSource> = b
            .sources
            .iter()
            .filter(|s| s.group == GROUP_INSTRUCTIONS)
            .collect();
        assert_eq!(files.len(), 2);
        assert_eq!(files.iter().map(|s| s.tokens).sum::<u64>(), 1000);
        let agents = files.iter().find(|s| s.label == "AGENTS.md").unwrap();
        assert_eq!(agents.tokens, 750);
        assert_eq!(agents.path, "/p/AGENTS.md");
        assert_eq!(agents.bytes, 3000);
        assert!(agents.estimated);
        let claude = files.iter().find(|s| s.label == "CLAUDE.md").unwrap();
        assert_eq!(claude.bytes, 1001);
        // Không còn dòng gộp
        assert!(b.sources.iter().all(|s| s.id != "attachment:instructions"));
    }

    #[test]
    fn keeps_single_instructions_row_when_files_unknown() {
        let b = parse_claude_with("c", &raw(1000, 0), None);
        let row = b
            .sources
            .iter()
            .find(|s| s.id == "attachment:instructions")
            .expect("dòng gộp");
        assert_eq!(row.label, "Hướng dẫn project");
        assert_eq!(row.tokens, 1000);
        assert!(b.sources.iter().all(|s| s.group != GROUP_INSTRUCTIONS));
    }

    #[test]
    fn percent_sort_labels_and_deferred() {
        let b = parse_claude_with("c", &raw(1000, 0), None);
        // percent theo totalTokens = 200000
        let snap = b
            .sources
            .iter()
            .find(|s| s.id == "attachment:prompt_snapshot")
            .unwrap();
        assert_eq!(snap.label, "Bản chụp system prompt");
        assert!((snap.percent - 8.0).abs() < 1e-9);
        // sắp theo tokens giảm dần
        assert!(b.sources.windows(2).all(|w| w[0].tokens >= w[1].tokens));
        // tên lạ giữ nguyên
        assert!(b.sources.iter().any(|s| s.label == "weird_kind"));
        // tool deferred: liệt kê, percent 0
        let d = b
            .sources
            .iter()
            .find(|s| s.id == "mcp_tool:mcp__x__a")
            .unwrap();
        assert!(d.deferred && d.percent == 0.0);
        let l = b
            .sources
            .iter()
            .find(|s| s.id == "mcp_tool:mcp__x__b")
            .unwrap();
        assert!(!l.deferred && l.percent > 0.0);
        // memory có path và system prompt có mặt
        let mem = b.sources.iter().find(|s| s.group == GROUP_MEMORY).unwrap();
        assert_eq!(mem.path, "/h/.claude/memory/MEMORY.md");
        assert_eq!(mem.label, "MEMORY.md");
        assert!(!mem.estimated);
        assert!(b
            .sources
            .iter()
            .any(|s| s.group == GROUP_SYSTEM && s.label == "System prompt"));
        // chỉ category dạng used/system, không có Free space
        assert!(b.sources.iter().all(|s| s.label != "Free space"));
    }

    #[test]
    fn zero_total_gives_zero_percent() {
        let mut r = raw(1000, 0);
        r["totalTokens"] = json!(0);
        let b = parse_claude_with("c", &r, None);
        assert!(b.sources.iter().all(|s| s.percent == 0.0));
    }

    #[test]
    fn warn_hint_at_ten_percent_and_info_at_three() {
        // instructions 40000/200000 = 20% chia 3:1 → 15% (warn) và 5% (info)
        let instr = two_files();
        let b = parse_claude_with("c", &raw(40_000, 0), Some(&instr));
        assert!(b.hints.len() <= MAX_HINTS);
        let warn = b.hints.iter().find(|h| h.severity == "warn").unwrap();
        assert_eq!(warn.source_id, "instruction:/p/AGENTS.md");
        assert!(
            warn.title.starts_with("AGENTS.md chiếm 15%"),
            "{}",
            warn.title
        );
        assert!(warn.detail.contains("3 KB ≈ 30K token"), "{}", warn.detail);
        assert!(warn.detail.contains("MỖI lượt"));
        let info = b.hints.iter().find(|h| h.severity == "info").unwrap();
        assert_eq!(info.source_id, "instruction:/p/CLAUDE.md");
        // warn đứng trước info
        assert_eq!(b.hints[0].severity, "warn");
        // dưới 3% thì không có gợi ý
        let small = parse_claude_with("c", &raw(1000, 0), Some(&instr));
        assert!(small.hints.is_empty());
    }

    #[test]
    fn rendered_matching_adds_source_and_summary_hint() {
        let mut instr = two_files();
        instr.rendered_chars = Some(4100); // lệch 2,5% so với 4000
        let b = parse_claude_with("c", &raw(40_000, 36_000), Some(&instr));
        let r = b
            .sources
            .iter()
            .find(|s| s.id == RENDERED_ID)
            .expect("bản render");
        assert_eq!(r.tokens, 36_000);
        assert!(r.estimated && r.group == GROUP_INSTRUCTIONS);
        assert!(r.note.contains("API thật cũng tính"));
        assert!(b.sources.iter().all(|s| s.id != "unattributed"));
        let first = &b.hints[0];
        assert_eq!(first.severity, "warn");
        assert!(
            first
                .title
                .starts_with("Tổng token liên quan đến AGENTS.md ≈ 76K (38% cửa sổ)"),
            "{}",
            first.title
        );
        assert!(b.hints.len() <= MAX_HINTS);
    }

    #[test]
    fn rendered_mismatch_or_small_other_falls_back_to_unattributed() {
        let mut instr = two_files();
        instr.rendered_chars = Some(9000); // lệch quá 10%
        let b = parse_claude_with("c", &raw(40_000, 36_000), Some(&instr));
        assert!(b.sources.iter().all(|s| s.id != RENDERED_ID));
        let u = b.sources.iter().find(|s| s.id == "unattributed").unwrap();
        assert_eq!((u.tokens, u.group.as_str()), (36_000, GROUP_MESSAGE));
        assert_eq!(u.label, "Chưa phân loại");

        instr.rendered_chars = Some(4000);
        let small = parse_claude_with("c", &raw(40_000, 1000), Some(&instr));
        assert!(small.sources.iter().all(|s| s.id != RENDERED_ID));
        assert!(small.sources.iter().any(|s| s.id == "unattributed"));
    }

    #[test]
    fn rendered_content_as_text_blocks_and_legacy_attachment_string() {
        let p = temp_file("blocks.jsonl");
        let blocks = json!({"type": "attachment",
        "attachment": {"type": "instructions", "files": [{"path": "/p/A.md", "content": "aaaa"}]},
        "rendered": [
            {"content": [{"type": "text", "text": "rrr"}, {"type": "text", "text": "đđ"}]},
            {"content": "xx"}
        ]});
        write_lines(&p, &[blocks.to_string()]);
        assert_eq!(read_instruction_files(&p).unwrap().rendered_chars, Some(7));

        let q = temp_file("legacy.jsonl");
        let legacy = json!({"type": "attachment",
            "attachment": {"type": "instructions", "rendered": "rrrrr",
                "files": [{"path": "/p/A.md", "content": "aaaa"}]}});
        write_lines(&q, &[legacy.to_string()]);
        assert_eq!(read_instruction_files(&q).unwrap().rendered_chars, Some(5));

        // không có `rendered` ở đâu cả
        let r = temp_file("none.jsonl");
        write_lines(&r, &[instructions_record(&[("/p/A.md", 10)], None)]);
        assert_eq!(read_instruction_files(&r).unwrap().rendered_chars, None);
    }

    #[test]
    fn real_shaped_record_end_to_end_matches_rendered() {
        // files 334304 ký tự, rendered 336393 (lệch ~0,6%) như transcript thật
        let p = temp_file("real.jsonl");
        write_lines(
            &p,
            &[
                json!({"type": "user", "message": "hi"}).to_string(),
                instructions_record(&[("/p/AGENTS.md", 334_304)], Some(336_393)),
            ],
        );
        let instr = read_instruction_files(&p).expect("có instructions");
        assert_eq!(instr.files[0].chars, 334_304);
        assert_eq!(instr.rendered_chars, Some(336_393));
        let b = parse_claude_with("c", &raw(84_000, 79_800), Some(&instr));
        let r = b
            .sources
            .iter()
            .find(|s| s.id == RENDERED_ID)
            .expect("bản render");
        assert!(r.estimated && r.group == GROUP_INSTRUCTIONS && !r.note.is_empty());
        assert_eq!(r.tokens, 79_800);
        assert!(b.sources.iter().all(|s| s.id != "unattributed"));
        let hint = b
            .hints
            .iter()
            .find(|h| h.title.starts_with("Tổng token liên quan đến AGENTS.md"))
            .expect("hint tổng hợp");
        assert_eq!(hint.severity, "warn");

        // rendered lệch > 10% thì thành `unattributed`
        let q = temp_file("real-off.jsonl");
        write_lines(
            &q,
            &[instructions_record(
                &[("/p/AGENTS.md", 334_304)],
                Some(400_000),
            )],
        );
        let off = read_instruction_files(&q).unwrap();
        let b2 = parse_claude_with("c", &raw(84_000, 79_800), Some(&off));
        assert!(b2.sources.iter().all(|s| s.id != RENDERED_ID));
        assert!(b2.sources.iter().any(|s| s.id == "unattributed"));
    }

    /// Kiểm tay trên transcript thật: `MUOP_CTX_PROBE_TRANSCRIPT=<file.jsonl> cargo test probe_real -- --ignored --nocapture`
    #[test]
    #[ignore]
    fn probe_real_transcript() {
        let Ok(path) = std::env::var("MUOP_CTX_PROBE_TRANSCRIPT") else {
            eprintln!("bỏ qua: chưa đặt MUOP_CTX_PROBE_TRANSCRIPT");
            return;
        };
        let instr = read_instruction_files(Path::new(&path)).expect("không có instructions");
        let total: u64 = instr.files.iter().map(|f| f.chars).sum();
        eprintln!(
            "files={} totalChars={total} renderedChars={:?}",
            instr.files.len(),
            instr.rendered_chars
        );
        for f in &instr.files {
            eprintln!("  {} bytes={} chars={}", f.path, f.bytes, f.chars);
        }
        assert!(instr.rendered_chars.is_some());
    }

    #[test]
    fn hints_are_capped_at_five() {
        let sources: Vec<ContextSource> = (0..9)
            .map(|i| ContextSource {
                id: format!("memory:{i}"),
                group: GROUP_MEMORY.into(),
                label: format!("m{i}.md"),
                tokens: 20_000,
                percent: 12.0,
                ..ContextSource::default()
            })
            .collect();
        assert_eq!(
            build_hints(&sources, 100_000, None, 0, false).len(),
            MAX_HINTS
        );
    }

    #[test]
    fn serializes_camel_case_and_default_is_empty_arrays() {
        let v = serde_json::to_value(ContextBreakdown::default()).unwrap();
        assert_eq!(v["sources"], json!([]));
        assert_eq!(v["hints"], json!([]));
        let h = serde_json::to_value(ContextHint {
            source_id: "x".into(),
            ..ContextHint::default()
        })
        .unwrap();
        assert!(h.get("sourceId").is_some());
        let _ = ContextCategory::default();
    }
}
