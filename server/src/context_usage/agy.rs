//! Phân rã cửa sổ ngữ cảnh cho Antigravity (`agy`).
//!
//! - **Ưu tiên 1 (số đo thật từ hub)**: gọi `GetCascadeTrajectoryGeneratorMetadata` lấy `chatModel`
//!   của lượt gần nhất (`chatStartMetadata.contextWindowMetadata.tokenBreakdown` + `promptSections`),
//!   kết hợp `transcript.jsonl` để tách:
//!   - Từng file hướng dẫn/quy tắc trong `<user_rules>` (`<RULE[path]>...</RULE[path]>`)
//!   - Từng skill trong `<skills>` (`- name (path): ...`)
//!   - Từng MCP server trong `<mcp_servers>` (`# serverName`)
//!   - Từng công cụ hệ thống (`Tools.children`)
//!   - Từng tệp đã đọc qua `read_file`/`view_file` trong `Chat Messages` (số token thật từng bước)
//! - **Dự phòng (ước tính)**: khi hub không chạy hoặc phản hồi cũ không có `tokenBreakdown`, ước tính
//!   từ các file hướng dẫn trên đĩa (`AGENTS.md`, `.agents/rules/*.md`, `~/.gemini/GEMINI.md`) và các
//!   bước đang tải.

use super::estimate::{self, limit_of_ids};
use super::sources::{
    self, SourceBuilder, GROUP_ATTACHMENT, GROUP_FILE, GROUP_INSTRUCTIONS, GROUP_MCP,
    GROUP_MESSAGE, GROUP_SKILL, GROUP_SYSTEM,
};
use super::{
    file_name, ContextBreakdown, ContextCategory, ContextItem, ContextMessages, ContextSection,
    ContextToolUsage,
};
use crate::models::{AgentStep, ConversationSession};
use serde_json::Value;
use std::collections::{HashMap, VecDeque};
use std::fs::File;
use std::io::{BufRead, BufReader, Read};
use std::path::Path;

/// Giới hạn đọc `transcript.jsonl` khi ghép bước tool → tên tool & đường dẫn file.
const MAX_TRANSCRIPT_LINES: usize = 6_000;
const MAX_TRANSCRIPT_BYTES: u64 = 32 * 1024 * 1024;

pub(super) fn breakdown(
    session: &ConversationSession,
    limits: &HashMap<String, u64>,
) -> ContextBreakdown {
    if let Ok(Some(chat_model)) = crate::chat::context_window::fetch_latest_chat_model(&session.id)
    {
        if has_token_breakdown(&chat_model) {
            let transcript = crate::scanner::agy_transcript_path(&session.id);
            let transcript_opt = transcript.is_file().then_some(transcript.as_path());
            return parse_agy_chat_model(session, &chat_model, transcript_opt, limits);
        }
    }
    estimate::from_session_with_files(session, limits, "agy")
}

fn has_token_breakdown(chat_model: &Value) -> bool {
    chat_model
        .get("chatStartMetadata")
        .and_then(|c| c.get("contextWindowMetadata"))
        .and_then(|w| w.get("tokenBreakdown"))
        .and_then(|tb| tb.get("groups"))
        .and_then(Value::as_array)
        .is_some_and(|g| !g.is_empty())
}

fn json_u64(v: &Value) -> Option<u64> {
    v.as_u64().or_else(|| v.as_str()?.parse().ok())
}

fn u_field(v: &Value, key: &str) -> u64 {
    v.get(key).and_then(json_u64).unwrap_or(0)
}

fn s_field<'a>(v: &'a Value, key: &str) -> &'a str {
    v.get(key).and_then(Value::as_str).unwrap_or("")
}

/// Một khối `<RULE[path]>...</RULE[path]>` trong `promptSections["user_rules"]`.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct RuleBlock {
    pub path: String,
    pub bytes: u64,
    pub chars: u64,
    pub truncated: bool,
}

/// Phân tích các khối `<RULE[/đường/dẫn]>...</RULE[/đường/dẫn]>` trong phần `user_rules`.
pub(crate) fn parse_rule_blocks(content: &str) -> Vec<RuleBlock> {
    let mut out = Vec::new();
    let mut rest = content;
    while let Some(open_pos) = rest.find("<RULE[") {
        let after_open = &rest[open_pos + "<RULE[".len()..];
        let Some(end_bracket) = after_open.find("]>") else {
            break;
        };
        let path = after_open[..end_bracket].trim();
        let body_start = &after_open[end_bracket + "]>".len()..];
        let close_tag = format!("</RULE[{path}]>");
        let (body, next_rest) = match body_start.find(&close_tag) {
            Some(close_pos) => (
                &body_start[..close_pos],
                &body_start[close_pos + close_tag.len()..],
            ),
            None => (body_start, ""),
        };
        let body = body.trim_matches(['\r', '\n']);
        if !path.is_empty() && !body.is_empty() {
            out.push(RuleBlock {
                path: path.to_string(),
                bytes: body.len() as u64,
                chars: body.chars().count() as u64,
                truncated: body.contains("<truncated "),
            });
        }
        rest = next_rest;
    }
    out
}

/// Một dòng skill `- <tên> (<đường dẫn>): <mô tả>` trong `promptSections["skills"]`.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct SkillEntry {
    pub name: String,
    pub path: String,
    pub bytes: u64,
    pub chars: u64,
}

pub(crate) fn parse_skill_entries(content: &str) -> Vec<SkillEntry> {
    let mut out = Vec::new();
    for raw_line in content.lines() {
        let line = raw_line.trim();
        let Some(rest) = line.strip_prefix("- ") else {
            continue;
        };
        let Some(open_paren) = rest.find(" (") else {
            continue;
        };
        let name = rest[..open_paren].trim();
        let after_paren = &rest[open_paren + 2..];
        let Some(close_paren) = after_paren.find("):") else {
            continue;
        };
        let path = after_paren[..close_paren].trim();
        if name.is_empty() || path.is_empty() || (!path.contains('/') && !path.contains('\\')) {
            continue;
        }
        out.push(SkillEntry {
            name: name.to_string(),
            path: path.to_string(),
            bytes: line.len() as u64,
            chars: line.chars().count() as u64,
        });
    }
    out
}

/// Một khối `# <serverName>` trong `promptSections["mcp_servers"]` (bỏ qua khối ví dụ trong ```).
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct McpServerEntry {
    pub name: String,
    pub bytes: u64,
    pub chars: u64,
}

pub(crate) fn parse_mcp_servers(content: &str) -> Vec<McpServerEntry> {
    let mut out: Vec<McpServerEntry> = Vec::new();
    let mut in_fence = false;
    let mut current_name: Option<String> = None;
    let mut current_buf = String::new();

    let flush = |out: &mut Vec<McpServerEntry>, name: &mut Option<String>, buf: &mut String| {
        if let Some(n) = name.take() {
            let trimmed = buf.trim();
            if !n.is_empty() && !trimmed.is_empty() {
                out.push(McpServerEntry {
                    name: n,
                    bytes: trimmed.len() as u64,
                    chars: trimmed.chars().count() as u64,
                });
            }
        }
        buf.clear();
    };

    for raw_line in content.lines() {
        let line = raw_line.trim();
        if line.starts_with("```") {
            in_fence = !in_fence;
            continue;
        }
        if in_fence || line == "</mcp_servers>" || line == "<mcp_servers>" {
            continue;
        }
        if let Some(rest) = line.strip_prefix("# ") {
            let candidate = rest.trim();
            if !candidate.is_empty() && !candidate.starts_with('<') {
                flush(&mut out, &mut current_name, &mut current_buf);
                current_name = Some(candidate.to_string());
                current_buf.push_str(line);
                current_buf.push('\n');
                continue;
            }
        }
        if current_name.is_some() {
            current_buf.push_str(raw_line);
            current_buf.push('\n');
        }
    }
    flush(&mut out, &mut current_name, &mut current_buf);
    out
}

/// Thông tin ánh xạ từ bước kết quả tool (`GENERIC`) về tên tool và đường dẫn tệp (nếu là công cụ đọc file).
#[derive(Debug, Clone)]
struct StepToolInfo {
    tool_name: String,
    read_file_path: Option<String>,
}

fn is_file_read_tool(name: &str) -> bool {
    matches!(
        name,
        "read_file" | "view_file" | "view_file_outline" | "view_code_item" | "Read" | "read"
    )
}

fn clean_arg_str(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.len() >= 2 && trimmed.starts_with('"') && trimmed.ends_with('"') {
        serde_json::from_str::<String>(trimmed)
            .unwrap_or_else(|_| trimmed[1..trimmed.len() - 1].to_string())
    } else {
        trimmed.to_string()
    }
}

fn file_path_from_args_value(args: &Value) -> Option<String> {
    let obj = args.as_object()?;
    for key in ["Path", "path", "file_path", "AbsolutePath", "FilePath"] {
        if let Some(raw) = obj.get(key).and_then(Value::as_str) {
            let cleaned = clean_arg_str(raw);
            if !cleaned.is_empty() {
                return Some(cleaned);
            }
        }
    }
    None
}

/// Đọc `transcript.jsonl` để nối từng bước `GENERIC` với tool call đã sinh ra nó ở `PLANNER_RESPONSE` ngay trước.
fn map_step_tools_from_transcript(path: &Path) -> HashMap<usize, StepToolInfo> {
    let Ok(file) = File::open(path) else {
        return HashMap::new();
    };
    let mut reader = BufReader::new(file);
    let mut buf: Vec<u8> = Vec::new();
    let mut read_bytes: u64 = 0;
    let mut pending: VecDeque<StepToolInfo> = VecDeque::new();
    let mut map: HashMap<usize, StepToolInfo> = HashMap::new();

    for _ in 0..MAX_TRANSCRIPT_LINES {
        let remaining = MAX_TRANSCRIPT_BYTES.saturating_sub(read_bytes);
        if remaining == 0 {
            break;
        }
        buf.clear();
        let Ok(n) = Read::take(&mut reader, remaining).read_until(b'\n', &mut buf) else {
            break;
        };
        if n == 0 {
            break;
        }
        read_bytes += n as u64;
        let Ok(v) = serde_json::from_slice::<Value>(&buf) else {
            continue;
        };
        let Some(step_index) = v.get("step_index").and_then(json_u64).map(|x| x as usize) else {
            continue;
        };
        let step_type = s_field(&v, "type");
        match step_type {
            "PLANNER_RESPONSE" => {
                pending.clear();
                if let Some(calls) = v.get("tool_calls").and_then(Value::as_array) {
                    for call in calls {
                        let name = s_field(call, "name").to_string();
                        if name.is_empty() {
                            continue;
                        }
                        let read_file_path = if is_file_read_tool(&name) {
                            call.get("args").and_then(file_path_from_args_value)
                        } else {
                            None
                        };
                        pending.push_back(StepToolInfo {
                            tool_name: name,
                            read_file_path,
                        });
                    }
                }
            }
            "USER_INPUT" => {
                pending.clear();
            }
            "GENERIC" => {
                if let Some(info) = pending.pop_front() {
                    map.insert(step_index, info);
                }
            }
            _ => {}
        }
    }
    map
}

/// Dự phòng khi không có file `transcript.jsonl`: dựng ánh xạ tool từ `session.steps`.
fn map_step_tools_from_steps(steps: &[AgentStep]) -> HashMap<usize, StepToolInfo> {
    let mut pending: VecDeque<StepToolInfo> = VecDeque::new();
    let mut map: HashMap<usize, StepToolInfo> = HashMap::new();
    for step in steps {
        match step.step_type.as_str() {
            "PLANNER_RESPONSE" => {
                pending.clear();
                for call in &step.tool_calls {
                    let read_file_path = if is_file_read_tool(&call.name) {
                        call.target_path.clone().or_else(|| {
                            ["Path", "path", "file_path", "AbsolutePath", "FilePath"]
                                .iter()
                                .find_map(|k| call.args.get(*k).and_then(Value::as_str))
                                .map(clean_arg_str)
                                .filter(|s| !s.is_empty())
                        })
                    } else {
                        None
                    };
                    pending.push_back(StepToolInfo {
                        tool_name: call.name.clone(),
                        read_file_path,
                    });
                }
            }
            "USER_INPUT" => pending.clear(),
            "GENERIC" => {
                if let Some(info) = pending.pop_front() {
                    map.insert(step.step_index, info);
                }
            }
            _ => {}
        }
    }
    map
}

fn parse_step_child_name(name: &str) -> (Option<usize>, &str) {
    if let Some((idx_str, ty)) = name.split_once(':') {
        if let Ok(idx) = idx_str.trim().parse::<usize>() {
            return (Some(idx), ty.trim());
        }
    }
    (None, name.trim())
}

fn prompt_section_content<'a>(
    sections: &'a [Value],
    title: &str,
    token_type: &str,
) -> Option<&'a str> {
    sections
        .iter()
        .find(|sec| s_field(sec, "title") == title || s_field(sec, "tokenType") == token_type)
        .and_then(|sec| sec.get("content").and_then(Value::as_str))
}

#[derive(Default)]
struct ReadFileAgg {
    tokens: u64,
    reads: usize,
    tool: String,
}

/// Phân tích `chatModel` từ `GetCascadeTrajectoryGeneratorMetadata` thành `ContextBreakdown` đầy đủ.
pub(crate) fn parse_agy_chat_model(
    session: &ConversationSession,
    chat_model: &Value,
    transcript_path: Option<&Path>,
    limits: &HashMap<String, u64>,
) -> ContextBreakdown {
    let window = chat_model
        .get("chatStartMetadata")
        .and_then(|c| c.get("contextWindowMetadata"));
    let tb = window.and_then(|w| w.get("tokenBreakdown"));
    let groups = tb
        .and_then(|t| t.get("groups"))
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();

    let groups_sum: u64 = groups.iter().map(|g| u_field(g, "numTokens")).sum();
    let total = tb
        .and_then(|t| t.get("totalTokens"))
        .and_then(json_u64)
        .filter(|&v| v > 0)
        .or_else(|| {
            window
                .and_then(|w| w.get("estimatedTokensUsed"))
                .and_then(json_u64)
                .filter(|&v| v > 0)
        })
        .or_else(|| (groups_sum > 0).then_some(groups_sum))
        .unwrap_or(session.context_tokens);

    let max = limit_of_ids(&session.context_model, &session.selected_model, limits);
    let model = if !session.context_model.is_empty() {
        session.context_model.clone()
    } else {
        let disp = s_field(chat_model, "modelDisplayName");
        if !disp.is_empty() {
            disp.to_string()
        } else {
            session.selected_model.clone()
        }
    };

    let prompt_sections = chat_model
        .get("promptSections")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();

    let step_tools = match transcript_path {
        Some(p) => {
            let m = map_step_tools_from_transcript(p);
            if m.is_empty() {
                map_step_tools_from_steps(&session.steps)
            } else {
                m
            }
        }
        None => map_step_tools_from_steps(&session.steps),
    };

    let mut categories: Vec<ContextCategory> = Vec::new();
    let mut sections: Vec<ContextSection> = Vec::new();
    let mut bld = SourceBuilder::new(total);
    let mut messages: Option<ContextMessages> = None;

    for g in &groups {
        let tokens = u_field(g, "numTokens");
        if tokens == 0 {
            continue;
        }
        let gtype = s_field(g, "type");
        let gname = s_field(g, "name");
        let children = g
            .get("children")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();

        match gtype {
            "TOKEN_TYPE_SYSTEM_PROMPT" => {
                categories.push(ContextCategory {
                    id: "system_prompt".to_string(),
                    name: "System prompt".to_string(),
                    tokens,
                    kind: "used".to_string(),
                });
                bld.add(
                    "system:system_prompt".to_string(),
                    GROUP_SYSTEM,
                    "System prompt".to_string(),
                    String::new(),
                    0,
                    tokens,
                    false,
                    false,
                    "",
                );
            }
            "TOKEN_TYPE_TOOLS" => {
                categories.push(ContextCategory {
                    id: "system_tools".to_string(),
                    name: "System tools".to_string(),
                    tokens,
                    kind: "used".to_string(),
                });
                bld.add(
                    "system:system_tools".to_string(),
                    GROUP_SYSTEM,
                    "System tools".to_string(),
                    String::new(),
                    0,
                    tokens,
                    false,
                    false,
                    "",
                );
                let mut items: Vec<ContextItem> = children
                    .iter()
                    .filter_map(|c| {
                        let t = u_field(c, "numTokens");
                        (t > 0).then(|| ContextItem {
                            name: s_field(c, "name").to_string(),
                            detail: String::new(),
                            tokens: t,
                            deferred: false,
                        })
                    })
                    .collect();
                items.sort_by(|a, b| b.tokens.cmp(&a.tokens).then_with(|| a.name.cmp(&b.name)));
                if !items.is_empty() {
                    sections.push(ContextSection {
                        id: "system_tools".to_string(),
                        title: "System tools".to_string(),
                        total_tokens: items.iter().map(|i| i.tokens).sum(),
                        items,
                    });
                }
            }
            "TOKEN_TYPE_RULES" => {
                categories.push(ContextCategory {
                    id: "rules".to_string(),
                    name: "Hướng dẫn & quy tắc".to_string(),
                    tokens,
                    kind: "used".to_string(),
                });
                let rules_text =
                    prompt_section_content(&prompt_sections, "user_rules", "TOKEN_TYPE_RULES")
                        .unwrap_or("");
                let blocks = parse_rule_blocks(rules_text);
                if blocks.is_empty() {
                    bld.add(
                        "instruction:user_rules".to_string(),
                        GROUP_INSTRUCTIONS,
                        "Quy tắc người dùng (user_rules)".to_string(),
                        String::new(),
                        rules_text.len() as u64,
                        tokens,
                        false,
                        false,
                        "Số token thật của mục user_rules từ hub agy.",
                    );
                } else {
                    let weights: Vec<u64> = blocks.iter().map(|b| b.chars).collect();
                    let shares = sources::allocate(tokens, &weights);
                    let multi = blocks.len() > 1;
                    let mut rule_items: Vec<ContextItem> = Vec::new();
                    for (blk, share) in blocks.into_iter().zip(shares) {
                        let label = file_name(&blk.path);
                        let note = match (multi, blk.truncated) {
                            (true, true) => {
                                "Ước tính từ mục user_rules của hub agy theo tỉ lệ ký tự (nội dung bị cắt bớt trong prompt)."
                            }
                            (true, false) => {
                                "Ước tính từ mục user_rules của hub agy theo tỉ lệ ký tự."
                            }
                            (false, true) => {
                                "Tách từ mục user_rules của hub agy (nội dung bị cắt bớt trong prompt)."
                            }
                            (false, false) => "Tách từ mục user_rules của hub agy.",
                        };
                        bld.add(
                            format!("instruction:{}", blk.path),
                            GROUP_INSTRUCTIONS,
                            label.clone(),
                            blk.path.clone(),
                            blk.bytes,
                            share,
                            multi,
                            false,
                            note,
                        );
                        if share > 0 {
                            rule_items.push(ContextItem {
                                name: label,
                                detail: blk.path,
                                tokens: share,
                                deferred: false,
                            });
                        }
                    }
                    if !rule_items.is_empty() {
                        sections.push(ContextSection {
                            id: "rules".to_string(),
                            title: "Hướng dẫn & quy tắc".to_string(),
                            total_tokens: rule_items.iter().map(|i| i.tokens).sum(),
                            items: rule_items,
                        });
                    }
                }
            }
            "TOKEN_TYPE_SKILLS" => {
                categories.push(ContextCategory {
                    id: "skills".to_string(),
                    name: "Skills".to_string(),
                    tokens,
                    kind: "used".to_string(),
                });
                let skills_text =
                    prompt_section_content(&prompt_sections, "skills", "TOKEN_TYPE_SKILLS")
                        .unwrap_or("");
                let entries = parse_skill_entries(skills_text);
                if entries.is_empty() {
                    bld.add(
                        "skill:listing".to_string(),
                        GROUP_SKILL,
                        "Danh sách skill".to_string(),
                        String::new(),
                        skills_text.len() as u64,
                        tokens,
                        false,
                        false,
                        "",
                    );
                } else {
                    let weights: Vec<u64> = entries.iter().map(|e| e.chars).collect();
                    let shares = sources::allocate(tokens, &weights);
                    let mut items: Vec<ContextItem> = Vec::new();
                    for (entry, share) in entries.into_iter().zip(shares) {
                        bld.add(
                            format!("skill:{}", entry.name),
                            GROUP_SKILL,
                            entry.name.clone(),
                            entry.path.clone(),
                            entry.bytes,
                            share,
                            true,
                            false,
                            "Ước tính từ danh sách skill của hub agy theo tỉ lệ ký tự.",
                        );
                        if share > 0 {
                            items.push(ContextItem {
                                name: entry.name,
                                detail: entry.path,
                                tokens: share,
                                deferred: false,
                            });
                        }
                    }
                    if !items.is_empty() {
                        sections.push(ContextSection {
                            id: "skills".to_string(),
                            title: "Skills".to_string(),
                            total_tokens: items.iter().map(|i| i.tokens).sum(),
                            items,
                        });
                    }
                }
            }
            "TOKEN_TYPE_MCP_TOOLS" => {
                categories.push(ContextCategory {
                    id: "mcp_tools".to_string(),
                    name: "MCP servers".to_string(),
                    tokens,
                    kind: "used".to_string(),
                });
                let mcp_text =
                    prompt_section_content(&prompt_sections, "mcp_servers", "TOKEN_TYPE_MCP_TOOLS")
                        .unwrap_or("");
                let servers = parse_mcp_servers(mcp_text);
                if servers.is_empty() {
                    bld.add(
                        "mcp:servers".to_string(),
                        GROUP_MCP,
                        "MCP servers".to_string(),
                        String::new(),
                        mcp_text.len() as u64,
                        tokens,
                        false,
                        false,
                        "",
                    );
                } else {
                    let weights: Vec<u64> = servers.iter().map(|s| s.chars).collect();
                    let shares = sources::allocate(tokens, &weights);
                    let multi = servers.len() > 1;
                    let mut items: Vec<ContextItem> = Vec::new();
                    for (srv, share) in servers.into_iter().zip(shares) {
                        bld.add(
                            format!("mcp_server:{}", srv.name),
                            GROUP_MCP,
                            format!("MCP · {}", srv.name),
                            String::new(),
                            srv.bytes,
                            share,
                            multi,
                            false,
                            if multi {
                                "Ước tính từ mục mcp_servers của hub agy theo tỉ lệ ký tự."
                            } else {
                                "Tách từ mục mcp_servers của hub agy."
                            },
                        );
                        if share > 0 {
                            items.push(ContextItem {
                                name: srv.name,
                                detail: String::new(),
                                tokens: share,
                                deferred: false,
                            });
                        }
                    }
                    if !items.is_empty() {
                        sections.push(ContextSection {
                            id: "mcp_tools".to_string(),
                            title: "MCP servers".to_string(),
                            total_tokens: items.iter().map(|i| i.tokens).sum(),
                            items,
                        });
                    }
                }
            }
            "TOKEN_TYPE_SUBAGENTS" => {
                categories.push(ContextCategory {
                    id: "subagents".to_string(),
                    name: "Subagents".to_string(),
                    tokens,
                    kind: "used".to_string(),
                });
                bld.add(
                    "system:subagents".to_string(),
                    GROUP_SYSTEM,
                    "Subagents".to_string(),
                    String::new(),
                    0,
                    tokens,
                    false,
                    false,
                    "",
                );
            }
            "TOKEN_TYPE_PLUGINS" => {
                categories.push(ContextCategory {
                    id: "plugins".to_string(),
                    name: "Plugins".to_string(),
                    tokens,
                    kind: "used".to_string(),
                });
                bld.add(
                    "system:plugins".to_string(),
                    GROUP_SYSTEM,
                    "Featured plugins".to_string(),
                    String::new(),
                    0,
                    tokens,
                    false,
                    false,
                    "",
                );
            }
            "TOKEN_TYPE_CHAT_MESSAGES" => {
                categories.push(ContextCategory {
                    id: "messages".to_string(),
                    name: "Messages".to_string(),
                    tokens,
                    kind: "used".to_string(),
                });
                let mut user_tokens = 0u64;
                let mut assistant_tokens = 0u64;
                let mut tool_result_tokens = 0u64;
                let mut attachment_tokens = 0u64;
                let mut per_tool: HashMap<String, (u64, u64)> = HashMap::new();
                let mut files_read: HashMap<String, ReadFileAgg> = HashMap::new();

                for child in &children {
                    let ctok = u_field(child, "numTokens");
                    if ctok == 0 {
                        continue;
                    }
                    let (step_idx, stype) = parse_step_child_name(s_field(child, "name"));
                    match stype {
                        "USER_INPUT" => user_tokens += ctok,
                        "PLANNER_RESPONSE" => assistant_tokens += ctok,
                        "SYSTEM_MESSAGE" | "PM_EVENT" => attachment_tokens += ctok,
                        _ => {
                            tool_result_tokens += ctok;
                            if let Some(info) = step_idx.and_then(|i| step_tools.get(&i)) {
                                let e = per_tool.entry(info.tool_name.clone()).or_default();
                                e.1 += ctok;
                                if let Some(path) = &info.read_file_path {
                                    let f = files_read.entry(path.clone()).or_default();
                                    f.tokens += ctok;
                                    f.reads += 1;
                                    if f.tool.is_empty() {
                                        f.tool = info.tool_name.clone();
                                    }
                                }
                            }
                        }
                    }
                }
                let accounted =
                    user_tokens + assistant_tokens + tool_result_tokens + attachment_tokens;
                let other_tokens = tokens.saturating_sub(accounted);

                let mut tools_vec: Vec<ContextToolUsage> = per_tool
                    .into_iter()
                    .map(|(name, (call_tokens, result_tokens))| ContextToolUsage {
                        name,
                        call_tokens,
                        result_tokens,
                    })
                    .collect();
                tools_vec.sort_by(|a, b| {
                    (b.call_tokens + b.result_tokens)
                        .cmp(&(a.call_tokens + a.result_tokens))
                        .then_with(|| a.name.cmp(&b.name))
                });

                let mut files_read_total = 0u64;
                let mut file_items: Vec<ContextItem> = Vec::new();
                let mut file_entries: Vec<(String, ReadFileAgg)> = files_read.into_iter().collect();
                file_entries
                    .sort_by(|a, b| b.1.tokens.cmp(&a.1.tokens).then_with(|| a.0.cmp(&b.0)));
                for (path, agg) in file_entries {
                    files_read_total += agg.tokens;
                    let label = file_name(&path);
                    let note = if agg.reads > 1 {
                        format!("Đọc {} lần qua công cụ {}.", agg.reads, agg.tool)
                    } else {
                        format!("Đọc qua công cụ {}.", agg.tool)
                    };
                    bld.add(
                        format!("file:{path}"),
                        GROUP_FILE,
                        label.clone(),
                        path.clone(),
                        0,
                        agg.tokens,
                        false,
                        false,
                        &note,
                    );
                    file_items.push(ContextItem {
                        name: label,
                        detail: path,
                        tokens: agg.tokens,
                        deferred: false,
                    });
                }
                if !file_items.is_empty() {
                    sections.push(ContextSection {
                        id: "files_read".to_string(),
                        title: "Tệp đã đọc trong hội thoại".to_string(),
                        total_tokens: files_read_total,
                        items: file_items,
                    });
                }

                let non_file_tool_results = tool_result_tokens.saturating_sub(files_read_total);
                let tool_result_label = if files_read_total > 0 {
                    "Kết quả tool khác"
                } else {
                    "Kết quả tool"
                };
                bld.add(
                    "message:tool_result".to_string(),
                    GROUP_MESSAGE,
                    tool_result_label.to_string(),
                    String::new(),
                    0,
                    non_file_tool_results,
                    false,
                    false,
                    "",
                );
                bld.add(
                    "message:user".to_string(),
                    GROUP_MESSAGE,
                    "Tin nhắn người dùng".to_string(),
                    String::new(),
                    0,
                    user_tokens,
                    false,
                    false,
                    "",
                );
                bld.add(
                    "message:assistant".to_string(),
                    GROUP_MESSAGE,
                    "Phản hồi của AI".to_string(),
                    String::new(),
                    0,
                    assistant_tokens,
                    false,
                    false,
                    "",
                );
                bld.add(
                    "attachment:system_messages".to_string(),
                    GROUP_ATTACHMENT,
                    "Thông báo hệ thống".to_string(),
                    String::new(),
                    0,
                    attachment_tokens,
                    false,
                    false,
                    "",
                );
                bld.add(
                    "message:other".to_string(),
                    GROUP_MESSAGE,
                    "Tin nhắn khác".to_string(),
                    String::new(),
                    0,
                    other_tokens,
                    false,
                    false,
                    "",
                );

                messages = Some(ContextMessages {
                    user_tokens,
                    assistant_tokens,
                    thinking_tokens: 0,
                    tool_call_tokens: 0,
                    tool_result_tokens,
                    attachment_tokens,
                    other_tokens,
                    tools: tools_vec,
                    attachments: Vec::new(),
                });
            }
            _ => {
                let id = if gtype.is_empty() {
                    gname.to_lowercase().replace(' ', "_")
                } else {
                    gtype.trim_start_matches("TOKEN_TYPE_").to_ascii_lowercase()
                };
                let label = if gname.is_empty() {
                    id.clone()
                } else {
                    gname.to_string()
                };
                categories.push(ContextCategory {
                    id: id.clone(),
                    name: label.clone(),
                    tokens,
                    kind: "used".to_string(),
                });
                bld.add(
                    format!("system:{id}"),
                    GROUP_SYSTEM,
                    label,
                    String::new(),
                    0,
                    tokens,
                    false,
                    false,
                    "",
                );
            }
        }
    }

    if max > total {
        categories.push(ContextCategory {
            id: "free_space".to_string(),
            name: "Còn trống".to_string(),
            tokens: max - total,
            kind: "free".to_string(),
        });
    }

    let sources = bld.finish();
    let hints = sources::build_file_hints(&sources, total);

    ContextBreakdown {
        ok: true,
        error: String::new(),
        conversation_id: session.id.clone(),
        provider: "agy".to_string(),
        model,
        estimated: false,
        source_note: "Số liệu theo tokenBreakdown của hub agy; phân bổ theo từng file trong mục quy tắc/skill/MCP ước tính theo tỉ lệ ký tự.".to_string(),
        total_tokens: total,
        max_tokens: max,
        percentage: if max > 0 {
            total as f64 * 100.0 / max as f64
        } else {
            0.0
        },
        auto_compact_threshold: None,
        categories,
        messages,
        sections,
        sources,
        hints,
        fetched_at: chrono::Utc::now().to_rfc3339(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::io::Write;
    use std::sync::atomic::{AtomicU32, Ordering};

    static SEQ: AtomicU32 = AtomicU32::new(0);

    fn temp_transcript(lines: &[Value]) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "muop-agy-ctx-{}-{}",
            std::process::id(),
            SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("transcript.jsonl");
        let mut f = File::create(&path).unwrap();
        for l in lines {
            writeln!(f, "{l}").unwrap();
        }
        path
    }

    fn sample_session() -> ConversationSession {
        let mut s = crate::context_usage::blank_session("agy-1", "agy");
        s.context_tokens = 100_000;
        s.context_model = "agy:gemini-4-neon".into();
        s.selected_model = "agy:gemini-4-neon-high".into();
        s
    }

    fn sample_chat_model() -> Value {
        json!({
            "modelDisplayName": "Gemini Neon (High)",
            "chatStartMetadata": {
                "contextWindowMetadata": {
                    "estimatedTokensUsed": 50000,
                    "maxContextTokens": 512000,
                    "tokenBreakdown": {
                        "totalTokens": 50000,
                        "groups": [
                            {"name": "System Prompt", "type": "TOKEN_TYPE_SYSTEM_PROMPT", "numTokens": 4000, "children": [{"name": "identity", "numTokens": 4000}]},
                            {"name": "Tools", "type": "TOKEN_TYPE_TOOLS", "numTokens": 6000, "children": [
                                {"name": "read_file", "numTokens": 4000},
                                {"name": "run_command", "numTokens": 2000}
                            ]},
                            {"name": "Rules", "type": "TOKEN_TYPE_RULES", "numTokens": 12000, "children": [{"name": "user_rules", "numTokens": 12000}]},
                            {"name": "Skills", "type": "TOKEN_TYPE_SKILLS", "numTokens": 2000, "children": [{"name": "skills", "numTokens": 2000}]},
                            {"name": "Mcp Tools", "type": "TOKEN_TYPE_MCP_TOOLS", "numTokens": 1000, "children": [{"name": "mcp_servers", "numTokens": 1000}]},
                            {"name": "Chat Messages", "type": "TOKEN_TYPE_CHAT_MESSAGES", "numTokens": 25000, "children": [
                                {"name": "0: USER_INPUT", "numTokens": 200},
                                {"name": "1: PLANNER_RESPONSE", "numTokens": 800},
                                {"name": "2: GENERIC", "numTokens": 15000},
                                {"name": "3: GENERIC", "numTokens": 4000},
                                {"name": "4: PLANNER_RESPONSE", "numTokens": 1000},
                                {"name": "5: GENERIC", "numTokens": 4000}
                            ]}
                        ]
                    }
                }
            },
            "promptSections": [
                {
                    "title": "user_rules",
                    "tokenType": "TOKEN_TYPE_RULES",
                    "content": format!(
                        "<user_rules>\nIntro\n<RULE[/p/AGENTS.md]>\n{}\n</RULE[/p/AGENTS.md]>\n<RULE[/home/u/.gemini/GEMINI.md]>\n{}\n</RULE[/home/u/.gemini/GEMINI.md]>\n</user_rules>",
                        "a".repeat(3000),
                        "b".repeat(1000)
                    )
                },
                {
                    "title": "skills",
                    "tokenType": "TOKEN_TYPE_SKILLS",
                    "content": "<skills>\nAvailable skills:\n- apple-design (/p/.agents/skills/apple-design/SKILL.md): Apple design guide.\n- theme (/h/skills/theme/SKILL.md): Theme builder.\n</skills>"
                },
                {
                    "title": "mcp_servers",
                    "tokenType": "TOKEN_TYPE_MCP_TOOLS",
                    "content": "<mcp_servers>\n```\n# <serverName>\n```\n# muop-agent\nLazy:\nscreen_click\n</mcp_servers>"
                }
            ]
        })
    }

    #[test]
    fn parses_rule_blocks_skills_and_mcp_servers() {
        let rules = parse_rule_blocks(
            "<user_rules>\n<RULE[/p/AGENTS.md]>\nhello\n<truncated 100 bytes>\n</RULE[/p/AGENTS.md]>\n<RULE[/p/B.md]>\nworld\n</RULE[/p/B.md]>\n</user_rules>",
        );
        assert_eq!(rules.len(), 2);
        assert_eq!(rules[0].path, "/p/AGENTS.md");
        assert!(rules[0].truncated);
        assert_eq!(rules[1].path, "/p/B.md");
        assert!(!rules[1].truncated);

        let skills = parse_skill_entries(
            "Available skills:\n- apple-design (/p/SKILL.md): Desc\n- not-a-skill: skip",
        );
        assert_eq!(skills.len(), 1);
        assert_eq!(skills[0].name, "apple-design");
        assert_eq!(skills[0].path, "/p/SKILL.md");

        let mcps = parse_mcp_servers(
            "<mcp_servers>\n```\n# <serverName>\n```\n# muop-agent\nLazy:\na\n# figma\nEager:\nb\n</mcp_servers>",
        );
        assert_eq!(mcps.len(), 2);
        assert_eq!(mcps[0].name, "muop-agent");
        assert_eq!(mcps[1].name, "figma");
    }

    #[test]
    fn parses_agy_chat_model_with_rules_skills_mcp_and_read_files() {
        let transcript = temp_transcript(&[
            json!({"step_index": 0, "type": "USER_INPUT", "content": "hi"}),
            json!({"step_index": 1, "type": "PLANNER_RESPONSE", "tool_calls": [
                {"name": "read_file", "args": {"Path": "\"/p/src/main.rs\""}},
                {"name": "run_command", "args": {"CommandLine": "\"ls\""}}
            ]}),
            json!({"step_index": 2, "type": "GENERIC", "content": "file part 1"}),
            json!({"step_index": 3, "type": "GENERIC", "content": "ls output"}),
            json!({"step_index": 4, "type": "PLANNER_RESPONSE", "tool_calls": [
                {"name": "read_file", "args": {"Path": "\"/p/src/main.rs\""}}
            ]}),
            json!({"step_index": 5, "type": "GENERIC", "content": "file part 2"}),
        ]);
        let mut limits = HashMap::new();
        limits.insert("agy:gemini-4-neon".to_string(), 1_000_000u64);

        let b = parse_agy_chat_model(
            &sample_session(),
            &sample_chat_model(),
            Some(&transcript),
            &limits,
        );
        assert!(b.ok && !b.estimated);
        assert_eq!(b.provider, "agy");
        assert_eq!(b.total_tokens, 50_000);
        assert_eq!(b.max_tokens, 1_000_000);

        // Rule files split 3:1 -> 9000 & 3000
        let agents = b
            .sources
            .iter()
            .find(|s| s.id == "instruction:/p/AGENTS.md")
            .expect("AGENTS.md source");
        assert_eq!(agents.tokens, 9_000);
        assert_eq!(agents.group, GROUP_INSTRUCTIONS);
        assert_eq!(agents.bytes, 3000);
        assert!(agents.estimated);

        let gemini = b
            .sources
            .iter()
            .find(|s| s.id == "instruction:/home/u/.gemini/GEMINI.md")
            .expect("GEMINI.md source");
        assert_eq!(gemini.tokens, 3_000);

        // Read file aggregated across 2 reads (15000 + 4000 = 19000)
        let main_rs = b
            .sources
            .iter()
            .find(|s| s.id == "file:/p/src/main.rs")
            .expect("main.rs read source");
        assert_eq!(main_rs.tokens, 19_000);
        assert_eq!(main_rs.group, GROUP_FILE);
        assert!(!main_rs.estimated);
        assert!(main_rs.note.contains("2 lần"));

        // Non-file tool results only = 4000 (no double counting!)
        let other_tr = b
            .sources
            .iter()
            .find(|s| s.id == "message:tool_result")
            .expect("remaining tool result");
        assert_eq!(other_tr.tokens, 4_000);
        assert_eq!(other_tr.label, "Kết quả tool khác");

        // Sum of all non-deferred sources == total_tokens (50,000)
        let src_sum: u64 = b.sources.iter().map(|s| s.tokens).sum();
        assert_eq!(src_sum, 50_000);

        // Hints generated for AGENTS.md (18% -> warn) and GEMINI.md (6% -> info), NOT for main.rs
        assert_eq!(b.hints.len(), 2);
        assert_eq!(b.hints[0].severity, "warn");
        assert_eq!(b.hints[0].source_id, "instruction:/p/AGENTS.md");
        assert_eq!(b.hints[1].severity, "info");
        assert_eq!(
            b.hints[1].source_id,
            "instruction:/home/u/.gemini/GEMINI.md"
        );

        // Sections include system_tools, rules, skills, mcp_tools, files_read
        let sec_ids: Vec<&str> = b.sections.iter().map(|s| s.id.as_str()).collect();
        assert!(sec_ids.contains(&"system_tools"));
        assert!(sec_ids.contains(&"rules"));
        assert!(sec_ids.contains(&"skills"));
        assert!(sec_ids.contains(&"mcp_tools"));
        assert!(sec_ids.contains(&"files_read"));

        // Messages breakdown has per-tool results
        let m = b.messages.as_ref().expect("messages");
        assert_eq!(m.user_tokens, 200);
        assert_eq!(m.assistant_tokens, 1_800);
        assert_eq!(m.tool_result_tokens, 23_000);
        assert_eq!(m.tools[0].name, "read_file");
        assert_eq!(m.tools[0].result_tokens, 19_000);
    }
}
