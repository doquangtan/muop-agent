//! Phân rã cửa sổ ngữ cảnh của conversation: tổng token, giới hạn và từng thành phần (giống `/context`).
//!
//! - **Claude** (`claude-cli`): số liệu thật từ CLI (`get_context_usage`), xem `claude::code::context`.
//! - **agy**: số liệu thật từ `tokenBreakdown` + `promptSections` của hub agy kết hợp `transcript.jsonl`
//!   (`agy.rs`); dự phòng ước tính theo file khi hub không chạy.
//! - **Codex**: ước tính theo file và từng thành phần từ file rollout JSONL đầy đủ (`codex.rs`), khớp về
//!   đúng tổng token thật của Codex (`context_tokens`).
//! - **OpenCode**: số liệu thật từ `GET /api/experimental/session/{id}/context/usage` (`opencode.rs`);
//!   dự phòng ước tính khi tiến trình `opencode serve` không khả dụng.
//!
//! Việc gọi CLI/hub có thể mất 1–2 giây nên kết quả được nhớ ngắn hạn theo (conversation, provider, tài khoản, thời điểm đổi, model).

use crate::models::ConversationSession;
use serde::Serialize;
use serde_json::Value;
use std::collections::HashMap;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

mod agy;
mod codex;
mod estimate;
mod opencode;
mod sources;

pub use sources::{ContextHint, ContextSource, InstructionFiles};

/// Thời gian nhớ một kết quả. Conversation đổi (`updated_at`) thì khóa đổi theo nên không dùng bản cũ.
const CACHE_TTL: Duration = Duration::from_secs(120);
const CACHE_MAX: usize = 64;

/// Một nhóm token (ô trên thanh tổng quan). `kind`: `used` | `deferred` | `buffer` | `free`.
#[derive(Debug, Clone, Default, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ContextCategory {
    pub id: String,
    pub name: String,
    pub tokens: u64,
    pub kind: String,
}

/// Một dòng chi tiết trong nhóm (file bộ nhớ, tool MCP, skill...).
#[derive(Debug, Clone, Default, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ContextItem {
    pub name: String,
    /// Chú thích phụ: đường dẫn, tên server MCP, nguồn skill...
    pub detail: String,
    pub tokens: u64,
    /// `true` nếu mục chưa nạp vào context (tool MCP trì hoãn)
    pub deferred: bool,
}

/// Danh sách chi tiết của một nhóm (mở rộng được trên giao diện).
#[derive(Debug, Clone, Default, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ContextSection {
    pub id: String,
    pub title: String,
    pub total_tokens: u64,
    pub items: Vec<ContextItem>,
}

/// Token của một tool trong tin nhắn (lệnh gọi + kết quả).
#[derive(Debug, Clone, Default, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ContextToolUsage {
    pub name: String,
    pub call_tokens: u64,
    pub result_tokens: u64,
}

/// Thành phần của phần "Tin nhắn".
#[derive(Debug, Clone, Default, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ContextMessages {
    pub user_tokens: u64,
    pub assistant_tokens: u64,
    pub thinking_tokens: u64,
    pub tool_call_tokens: u64,
    pub tool_result_tokens: u64,
    pub attachment_tokens: u64,
    /// Phần chưa gán được cho loại nào
    pub other_tokens: u64,
    pub tools: Vec<ContextToolUsage>,
    pub attachments: Vec<ContextItem>,
}

#[derive(Debug, Clone, Default, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ContextBreakdown {
    pub ok: bool,
    pub error: String,
    pub conversation_id: String,
    /// `claude-cli` | `agy` | `codex` | `opencode`
    pub provider: String,
    pub model: String,
    /// `true` nếu các thành phần là ước tính (chỉ tổng token là số đo thật)
    pub estimated: bool,
    /// Giải thích nguồn số liệu, hiện ở chân bảng
    pub source_note: String,
    pub total_tokens: u64,
    pub max_tokens: u64,
    pub percentage: f64,
    pub auto_compact_threshold: Option<u64>,
    pub categories: Vec<ContextCategory>,
    pub messages: Option<ContextMessages>,
    pub sections: Vec<ContextSection>,
    /// Nguồn token theo file/thành phần (Claude, agy và Codex)
    pub sources: Vec<ContextSource>,
    /// Gợi ý tối ưu tiếng Việt (tối đa 5)
    pub hints: Vec<ContextHint>,
    pub fetched_at: String,
}

impl ContextBreakdown {
    pub fn failure(conversation_id: &str, error: impl Into<String>) -> Self {
        Self {
            ok: false,
            error: error.into(),
            conversation_id: conversation_id.to_string(),
            fetched_at: chrono::Utc::now().to_rfc3339(),
            ..Self::default()
        }
    }
}

type CacheKey = (String, String, String, String, String);
type Cache = HashMap<CacheKey, (Instant, ContextBreakdown)>;
static CACHE: OnceLock<Mutex<Cache>> = OnceLock::new();

fn cache() -> &'static Mutex<Cache> {
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn cache_get(key: &CacheKey) -> Option<ContextBreakdown> {
    let guard = cache().lock().ok()?;
    let (at, value) = guard.get(key)?;
    (at.elapsed() < CACHE_TTL).then(|| value.clone())
}

fn cache_put(key: CacheKey, value: &ContextBreakdown) {
    if let Ok(mut guard) = cache().lock() {
        if guard.len() >= CACHE_MAX {
            guard.retain(|_, (at, _)| at.elapsed() < CACHE_TTL);
            if guard.len() >= CACHE_MAX {
                guard.clear();
            }
        }
        guard.insert(key, (Instant::now(), value.clone()));
    }
}

/// Conversation thực sự mang ngữ cảnh: với chuỗi bàn giao là thành viên đang hoạt động, không phải root.
pub fn target_conversation_id(id: &str) -> String {
    let root = crate::chat::thread::root_of(id);
    crate::infra::store::thread_members(&root)
        .into_iter()
        .find(|m| m.is_active)
        .map(|m| m.conversation_id)
        .unwrap_or_else(|| id.to_string())
}

/// Tính phân rã cho `id` (chạy trong luồng chặn: có thể gọi CLI ~2 giây).
/// `force` bỏ qua bộ nhớ đệm (nút làm mới).
pub fn compute(
    id: &str,
    streams: &HashMap<String, crate::models::ChatTurnStreamState>,
    force: bool,
) -> ContextBreakdown {
    let target = target_conversation_id(id);
    let Some(found) = crate::scanner::get_single_session_with_account(&target, streams) else {
        return ContextBreakdown::failure(id, "Không tìm thấy conversation trên máy chủ này");
    };
    let session = found.session;
    let account = (!found.cli_account_id.is_empty()).then_some(found.cli_account_id.as_str());
    let key = (
        target,
        session.source.clone(),
        account.unwrap_or(&found.agy_account_id).to_owned(),
        session.updated_at.clone(),
        session.selected_model.clone(),
    );
    if !force {
        if let Some(hit) = cache_get(&key) {
            return hit;
        }
    }
    let mut out = match session.source.as_str() {
        "claude-cli" => claude_breakdown(&session, account),
        "codex" if account.is_some() => {
            codex::breakdown_for_account(&session, account, &crate::infra::store::context_limits())
        }
        "codex" => codex::breakdown(&session, &crate::infra::store::context_limits()),
        "opencode" => opencode::breakdown(&session, &crate::infra::store::context_limits()),
        _ => agy::breakdown(&session, &crate::infra::store::context_limits()),
    };
    // Trả về id người dùng đang mở (root của chuỗi), không phải id thành viên
    out.conversation_id = id.to_string();
    if out.ok {
        cache_put(key, &out);
    }
    out
}

fn claude_breakdown(session: &ConversationSession, account: Option<&str>) -> ContextBreakdown {
    let cwd = session.project_path.trim();
    if cwd.is_empty() || !std::path::Path::new(cwd).is_dir() {
        return ContextBreakdown::failure(
            &session.id,
            "Không xác định được thư mục project của conversation",
        );
    }
    let model = claude_model_of(&session.selected_model, &session.context_model);
    let args = crate::chat::claude_context_args(&model, &session.id, cwd);
    let usage = match account {
        Some(_) => crate::claude::code::context_usage_raw_for(account, &args, cwd),
        None => crate::claude::code::context_usage_raw(&args, cwd),
    };
    match usage {
        Ok(raw) => {
            let instructions = crate::claude::code::find_session_file_for(account, &session.id)
                .and_then(|path| sources::read_instruction_files(&path));
            // Giới hạn do CLI báo là nguồn thật (như extension); lưu để chip context trên chat dùng,
            // thay cho giá trị seed. Không ghi đè bản `manual`.
            let window = claude_window(&raw);
            if window > 0 {
                let (base, _) = crate::claude::code::split_effort(&model);
                crate::infra::store::upsert_context_limit(
                    &format!("claude-cli:{base}"),
                    window,
                    "claude-cli",
                );
            }
            parse_claude_with(&session.id, &raw, instructions.as_ref())
        }
        Err(e) => ContextBreakdown::failure(&session.id, e),
    }
}

/// Model gửi cho CLI: model đã chọn của conversation (bỏ tiền tố provider), rồi model của lượt gần nhất.
fn claude_model_of(selected: &str, context: &str) -> String {
    for candidate in [selected, context] {
        let m = crate::chat::split_account(candidate)
            .0
            .trim_start_matches("claude-cli:");
        if !m.is_empty() && !m.contains(':') {
            return m.to_string();
        }
    }
    crate::claude::code::CLAUDE_DEFAULT_MODEL.to_string()
}

/// Cửa sổ context Claude theo đúng cách extension Claude Code đọc phản hồi `get_context_usage`:
/// `autoWindowAhead` (cửa sổ tự động sắp áp dụng) nếu có, rồi `rawMaxTokens`, cuối cùng `maxTokens`.
fn claude_window(raw: &Value) -> u64 {
    ["autoWindowAhead", "rawMaxTokens", "maxTokens"]
        .iter()
        .map(|k| u(raw, k))
        .find(|n| *n > 0)
        .unwrap_or(0)
}

fn u(v: &Value, key: &str) -> u64 {
    v.get(key).and_then(Value::as_u64).unwrap_or(0)
}

fn s(v: &Value, key: &str) -> String {
    v.get(key)
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string()
}

fn file_name(path: &str) -> String {
    path.rsplit(['/', '\\'])
        .find(|p| !p.is_empty())
        .unwrap_or(path)
        .to_string()
}

/// Chuyển phản hồi `get_context_usage` của CLI sang DTO của app (không có thông tin file hướng dẫn).
#[cfg(test)]
pub(crate) fn parse_claude(conversation_id: &str, raw: &Value) -> ContextBreakdown {
    parse_claude_with(conversation_id, raw, None)
}

/// Như `parse_claude`, kèm độ dài từng file hướng dẫn (đọc từ transcript) để tách nguồn token theo file.
pub(crate) fn parse_claude_with(
    conversation_id: &str,
    raw: &Value,
    instructions: Option<&InstructionFiles>,
) -> ContextBreakdown {
    let categories = raw
        .get("categories")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .map(|c| ContextCategory {
                    id: s(c, "id"),
                    name: s(c, "name"),
                    tokens: u(c, "tokens"),
                    kind: s(c, "kind"),
                })
                .collect::<Vec<_>>()
        })
        .unwrap_or_default();
    let total = u(raw, "totalTokens");
    let max = claude_window(raw);
    let percentage = if max > 0 {
        total as f64 * 100.0 / max as f64
    } else {
        0.0
    };

    let mut sections: Vec<ContextSection> = Vec::new();
    let mut push = |id: &str, title: &str, items: Vec<ContextItem>| {
        if !items.is_empty() {
            sections.push(ContextSection {
                id: id.to_string(),
                title: title.to_string(),
                total_tokens: items.iter().map(|i| i.tokens).sum(),
                items,
            });
        }
    };
    let array = |key: &str| {
        raw.get(key)
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default()
    };

    push(
        "memory_files",
        "Memory files",
        array("memoryFiles")
            .iter()
            .map(|f| ContextItem {
                name: file_name(&s(f, "path")),
                detail: format!("{} · {}", s(f, "type"), s(f, "path")),
                tokens: u(f, "tokens"),
                deferred: false,
            })
            .collect(),
    );
    push(
        "mcp_instructions",
        "MCP server instructions",
        array("mcpInstructions")
            .iter()
            .map(|f| ContextItem {
                name: s(f, "serverName"),
                detail: String::new(),
                tokens: u(f, "tokens"),
                deferred: false,
            })
            .collect(),
    );
    push(
        "mcp_tools",
        "MCP tools",
        array("mcpTools")
            .iter()
            .map(|t| ContextItem {
                name: s(t, "name"),
                detail: s(t, "serverName"),
                tokens: u(t, "tokens"),
                deferred: !t.get("isLoaded").and_then(Value::as_bool).unwrap_or(true),
            })
            .collect(),
    );
    if let Some(skills) = raw.get("skills") {
        push(
            "skills",
            "Skills",
            skills
                .get("skillFrontmatter")
                .and_then(Value::as_array)
                .map(|a| {
                    a.iter()
                        .map(|k| ContextItem {
                            name: s(k, "name"),
                            detail: s(k, "source"),
                            tokens: u(k, "tokens"),
                            deferred: false,
                        })
                        .collect()
                })
                .unwrap_or_default(),
        );
    }
    if let Some(cmds) = raw.get("slashCommands") {
        if u(cmds, "tokens") > 0 {
            push(
                "slash_commands",
                "Slash commands",
                vec![ContextItem {
                    name: format!(
                        "{}/{} lệnh",
                        u(cmds, "includedCommands"),
                        u(cmds, "totalCommands")
                    ),
                    detail: String::new(),
                    tokens: u(cmds, "tokens"),
                    deferred: false,
                }],
            );
        }
    }
    push(
        "agents",
        "Custom agents",
        array("agents")
            .iter()
            .map(|a| ContextItem {
                name: s(a, "agentType"),
                detail: s(a, "source"),
                tokens: u(a, "tokens"),
                deferred: false,
            })
            .collect(),
    );

    let mut out = ContextBreakdown {
        ok: true,
        error: String::new(),
        conversation_id: conversation_id.to_string(),
        provider: "claude-cli".to_string(),
        model: s(raw, "model"),
        estimated: false,
        source_note: "Số liệu do Claude Code CLI đếm (giống lệnh /context).".to_string(),
        total_tokens: total,
        max_tokens: max,
        percentage,
        auto_compact_threshold: raw.get("autoCompactThreshold").and_then(Value::as_u64),
        categories,
        messages: raw.get("messageBreakdown").map(parse_messages),
        sections,
        sources: Vec::new(),
        hints: Vec::new(),
        fetched_at: chrono::Utc::now().to_rfc3339(),
    };
    let (sources, hints) = sources::build_sources(&out, instructions);
    out.sources = sources;
    out.hints = hints;
    out
}

fn parse_messages(m: &Value) -> ContextMessages {
    let tools = m
        .get("toolCallsByType")
        .and_then(Value::as_array)
        .map(|a| {
            let mut v: Vec<ContextToolUsage> = a
                .iter()
                .map(|t| ContextToolUsage {
                    name: s(t, "name"),
                    call_tokens: u(t, "callTokens"),
                    result_tokens: u(t, "resultTokens"),
                })
                .collect();
            v.sort_by_key(|t| std::cmp::Reverse(t.call_tokens + t.result_tokens));
            v
        })
        .unwrap_or_default();
    let attachments = m
        .get("attachmentsByType")
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .map(|t| ContextItem {
                    name: s(t, "name"),
                    detail: String::new(),
                    tokens: u(t, "tokens"),
                    deferred: false,
                })
                .collect()
        })
        .unwrap_or_default();
    ContextMessages {
        user_tokens: u(m, "userMessageTokens"),
        assistant_tokens: u(m, "assistantMessageTokens"),
        thinking_tokens: 0,
        tool_call_tokens: u(m, "toolCallTokens"),
        tool_result_tokens: u(m, "toolResultTokens"),
        attachment_tokens: u(m, "attachmentTokens"),
        other_tokens: u(m, "unattributedTokens") + u(m, "redirectedContextTokens"),
        tools,
        attachments,
    }
}

#[cfg(test)]
pub(super) fn blank_session(id: &str, source: &str) -> ConversationSession {
    ConversationSession {
        id: id.to_string(),
        title: String::new(),
        created_at: String::new(),
        updated_at: String::new(),
        status: String::new(),
        current_phase: String::new(),
        steps: Vec::new(),
        subagent_lanes: Vec::new(),
        lanes_loaded: false,
        files_touched: Vec::new(),
        commands_run: Vec::new(),
        total_input_tokens: 0,
        total_output_tokens: 0,
        total_cache_tokens: 0,
        project_name: String::new(),
        project_path: String::new(),
        is_simulated: false,
        pending_plans: Vec::new(),
        git_sync_status: None,
        is_interrupted: false,
        interrupted_reason: None,
        custom_agents: Vec::new(),
        available_agents: Vec::new(),
        has_parallel_flow: false,
        source: source.to_string(),
        context_tokens: 0,
        context_model: String::new(),
        selected_model: String::new(),
        pinned: false,
        merged_members: Vec::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn sample() -> Value {
        json!({
            "categories": [
                {"id": "system_prompt", "name": "System prompt", "tokens": 3703, "kind": "used"},
                {"id": "messages", "name": "Messages", "tokens": 188901, "kind": "used"},
                {"id": "free_space", "name": "Free space", "tokens": 764450, "kind": "free"}
            ],
            "totalTokens": 202550, "maxTokens": 1000000, "model": "claude-haiku-5-5",
            "autoCompactThreshold": 967000,
            "memoryFiles": [{"path": "/home/u/.claude/memory/MEMORY.md", "type": "AutoMem", "tokens": 792}],
            "mcpTools": [
                {"name": "mcp__x__a", "serverName": "x", "tokens": 99, "isLoaded": false},
                {"name": "mcp__x__b", "serverName": "x", "tokens": 50, "isLoaded": true}
            ],
            "mcpInstructions": [{"serverName": "x", "tokens": 592}],
            "agents": [],
            "slashCommands": {"totalCommands": 31, "includedCommands": 30, "tokens": 917},
            "skills": {"skillFrontmatter": [{"name": "loop", "source": "built-in", "tokens": 115}]},
            "messageBreakdown": {
                "toolCallTokens": 521, "toolResultTokens": 7263, "attachmentTokens": 102602,
                "assistantMessageTokens": 2006, "userMessageTokens": 15,
                "redirectedContextTokens": 4, "unattributedTokens": 76,
                "toolCallsByType": [
                    {"name": "Bash", "callTokens": 1, "resultTokens": 2},
                    {"name": "Read", "callTokens": 10, "resultTokens": 200}
                ],
                "attachmentsByType": [{"name": "instructions", "tokens": 76026}]
            }
        })
    }

    #[test]
    fn parses_claude_categories_total_and_percentage() {
        let b = parse_claude("cid", &sample());
        assert!(b.ok && !b.estimated);
        assert_eq!(b.provider, "claude-cli");
        assert_eq!(b.total_tokens, 202550);
        assert_eq!(b.max_tokens, 1_000_000);
        assert!((b.percentage - 20.255).abs() < 1e-9);
        assert_eq!(b.categories.len(), 3);
        assert_eq!(b.categories[2].kind, "free");
        assert_eq!(b.auto_compact_threshold, Some(967000));
    }

    #[test]
    fn parses_sections_and_skips_empty_ones() {
        let b = parse_claude("cid", &sample());
        let ids: Vec<&str> = b.sections.iter().map(|s| s.id.as_str()).collect();
        assert_eq!(
            ids,
            [
                "memory_files",
                "mcp_instructions",
                "mcp_tools",
                "skills",
                "slash_commands"
            ]
        );
        let mem = &b.sections[0];
        assert_eq!(mem.items[0].name, "MEMORY.md");
        assert_eq!(mem.total_tokens, 792);
        let mcp = &b.sections[2];
        assert_eq!(mcp.total_tokens, 149);
        assert!(mcp.items[0].deferred && !mcp.items[1].deferred);
        assert_eq!(b.sections[4].items[0].name, "30/31 lệnh");
    }

    #[test]
    fn parses_message_breakdown_sorted_by_tool_weight() {
        let m = parse_claude("cid", &sample())
            .messages
            .expect("có messages");
        assert_eq!(m.user_tokens, 15);
        assert_eq!(m.attachment_tokens, 102602);
        assert_eq!(m.other_tokens, 80);
        assert_eq!(m.tools[0].name, "Read");
        assert_eq!(m.attachments[0].tokens, 76026);
    }

    #[test]
    fn empty_response_is_ok_with_zero_total() {
        let b = parse_claude("cid", &json!({}));
        assert!(b.ok);
        assert_eq!(b.total_tokens, 0);
        assert_eq!(b.percentage, 0.0);
        assert!(b.sections.is_empty() && b.messages.is_none());
    }

    #[test]
    fn claude_window_follows_extension_order() {
        // autoWindowAhead > rawMaxTokens > maxTokens; 0 hoặc thiếu thì bỏ qua
        assert_eq!(claude_window(&json!({"maxTokens": 1_000_000})), 1_000_000);
        assert_eq!(
            claude_window(&json!({"maxTokens": 200_000, "rawMaxTokens": 1_000_000})),
            1_000_000
        );
        assert_eq!(
            claude_window(&json!({"rawMaxTokens": 1_000_000, "autoWindowAhead": 400_000})),
            400_000
        );
        assert_eq!(
            claude_window(&json!({"rawMaxTokens": 0, "maxTokens": 200_000})),
            200_000
        );
        assert_eq!(claude_window(&json!({})), 0);
    }

    #[test]
    fn claude_model_prefers_selected_without_provider_prefix() {
        assert_eq!(
            claude_model_of("claude-cli:claude-haiku-5-5-high@sb-123456789abc", "x"),
            "claude-haiku-5-5-high"
        );
        assert_eq!(
            claude_model_of("claude-cli:claude-haiku-5-5-high", "x"),
            "claude-haiku-5-5-high"
        );
        assert_eq!(
            claude_model_of("", "claude-cli:claude-sonnet-5-5"),
            "claude-sonnet-5-5"
        );
        assert_eq!(
            claude_model_of("", ""),
            crate::claude::code::CLAUDE_DEFAULT_MODEL
        );
    }

    #[test]
    fn cache_hits_only_for_same_key() {
        let key: CacheKey = (
            "c1".into(),
            "claude-cli".into(),
            String::new(),
            "t1".into(),
            "m".into(),
        );
        let mut b = ContextBreakdown::failure("c1", "x");
        b.total_tokens = 7;
        cache_put(key.clone(), &b);
        assert_eq!(cache_get(&key).map(|v| v.total_tokens), Some(7));
        let mut other = key.clone();
        other.2 = "sb-123456789abc".into();
        assert!(cache_get(&other).is_none());
        let mut other = key;
        other.3 = "t2".into();
        assert!(cache_get(&other).is_none());
    }
}
