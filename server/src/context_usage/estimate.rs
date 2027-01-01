//! Ước tính phân rã context dự phòng cho agy (khi hub không trả được `tokenBreakdown`) và Codex
//! (khi không đọc được file rollout).
//!
//! Tổng token và giới hạn là số thật của provider (`context_tokens`, bảng giới hạn model). Phần tin nhắn
//! gần đây được ước tính theo độ dài chữ của các bước đang tải; các file hướng dẫn dự kiến trong project
//! (`AGENTS.md`, `.agents/rules/*.md`, `~/.gemini/GEMINI.md`...) được ước tính từ kích thước file trên đĩa;
//! phần còn lại gộp vào `rest`.

use super::sources::{self, SourceBuilder, GROUP_INSTRUCTIONS, GROUP_MESSAGE, GROUP_SYSTEM};
use super::{
    file_name, ContextBreakdown, ContextCategory, ContextItem, ContextMessages, ContextSection,
    ContextToolUsage,
};
use crate::models::{AgentStep, ConversationSession};
use std::collections::HashMap;
use std::path::{Path, PathBuf};

/// Ước lượng token từ số byte UTF-8 (≈ 4 byte/token; chữ có dấu tốn nhiều byte hơn nên gần đúng hơn
/// so với đếm ký tự).
pub(super) fn approx_tokens(text: &str) -> u64 {
    (text.len() as u64).div_ceil(4)
}

/// Loại thành phần của một bước, theo loại bước trong transcript.
#[derive(Debug, Default, PartialEq)]
pub(super) struct StepTotals {
    pub user: u64,
    pub assistant: u64,
    pub thinking: u64,
    pub tool_call: u64,
    pub tool_result: u64,
    pub tools: Vec<ContextToolUsage>,
}

pub(super) fn measure_steps(steps: &[AgentStep]) -> StepTotals {
    let mut t = StepTotals::default();
    let mut per_tool: HashMap<String, (u64, u64)> = HashMap::new();
    for step in steps {
        let content = approx_tokens(&step.content);
        if step.source.eq_ignore_ascii_case("USER") || step.step_type == "USER_INPUT" {
            t.user += content;
        } else if step.step_type == "SYSTEM_MESSAGE" || step.step_type == "PM_EVENT" {
            // Tin hệ thống nằm trong context nhưng không thuộc người dùng hay model
            t.user += content;
        } else {
            t.assistant += content;
        }
        t.thinking += approx_tokens(&step.thinking);
        for call in &step.tool_calls {
            let args = serde_json::to_string(&call.args).unwrap_or_default();
            let call_tokens = approx_tokens(&call.name) + approx_tokens(&args);
            let result_tokens = approx_tokens(&call.result_brief);
            t.tool_call += call_tokens;
            t.tool_result += result_tokens;
            let e = per_tool.entry(call.name.clone()).or_default();
            e.0 += call_tokens;
            e.1 += result_tokens;
        }
    }
    let mut tools: Vec<ContextToolUsage> = per_tool
        .into_iter()
        .map(|(name, (call_tokens, result_tokens))| ContextToolUsage {
            name,
            call_tokens,
            result_tokens,
        })
        .collect();
    tools.sort_by(|a, b| {
        (b.call_tokens + b.result_tokens)
            .cmp(&(a.call_tokens + a.result_tokens))
            .then_with(|| a.name.cmp(&b.name))
    });
    t.tools = tools;
    t
}

/// Giới hạn context của model: `context_model` (id đầy đủ) rồi model đã chọn, bỏ hậu tố mức suy luận
/// nếu bảng giới hạn không có id nguyên. 0 nếu không rõ.
pub(super) fn limit_of_ids(ctx: &str, selected: &str, limits: &HashMap<String, u64>) -> u64 {
    for id in [ctx, selected] {
        let id = crate::chat::provider::split_account(id).0.trim();
        if id.is_empty() {
            continue;
        }
        if let Some(v) = limits.get(id) {
            return *v;
        }
        if let Some((base, _)) = id.rsplit_once('#') {
            if let Some(v) = limits.get(base) {
                return *v;
            }
        }
        if let Some((base, _)) = id.rsplit_once('-') {
            if let Some(v) = limits.get(base) {
                return *v;
            }
        }
    }
    0
}

/// Quét các file hướng dẫn dự kiến trên đĩa khi không đọc được metadata/rollout trực tiếp.
fn discover_fallback_instruction_files(project_path: &str, provider: &str) -> Vec<(PathBuf, u64)> {
    let mut paths: Vec<PathBuf> = Vec::new();
    let proj = Path::new(project_path.trim());
    if !project_path.trim().is_empty() && proj.is_dir() {
        if provider == "codex" {
            for name in ["AGENTS.override.md", "AGENTS.md"] {
                let p = proj.join(name);
                if p.is_file() {
                    paths.push(p);
                    break;
                }
            }
        } else if provider == "opencode" {
            let agents = proj.join("AGENTS.md");
            if agents.is_file() {
                paths.push(agents);
            }
        } else {
            let agents = proj.join("AGENTS.md");
            if agents.is_file() {
                paths.push(agents);
            }
            let rules_dir = proj.join(".agents/rules");
            if let Ok(rd) = std::fs::read_dir(&rules_dir) {
                let mut rule_files: Vec<PathBuf> = rd
                    .flatten()
                    .map(|e| e.path())
                    .filter(|p| p.is_file())
                    .collect();
                rule_files.sort();
                paths.extend(rule_files);
            }
        }
    }
    if provider == "codex" {
        let home = crate::scanner::codex_rollout::codex_home();
        for name in ["AGENTS.override.md", "AGENTS.md"] {
            let p = home.join(name);
            if p.is_file() && !paths.contains(&p) {
                paths.push(p);
                break;
            }
        }
    } else if provider == "opencode" {
        let global_agents = crate::infra::paths::home_dir().join(".config/opencode/AGENTS.md");
        if global_agents.is_file() && !paths.contains(&global_agents) {
            paths.push(global_agents);
        }
    } else {
        let gemini = crate::infra::paths::home_dir().join(".gemini/GEMINI.md");
        if gemini.is_file() && !paths.contains(&gemini) {
            paths.push(gemini);
        }
    }

    let mut out = Vec::new();
    for p in paths {
        if let Ok(meta) = std::fs::metadata(&p) {
            if meta.len() > 0 {
                out.push((p, meta.len()));
            }
        }
    }
    out.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    out
}

pub(super) fn from_session_with_files(
    session: &ConversationSession,
    limits: &HashMap<String, u64>,
    provider: &str,
) -> ContextBreakdown {
    if session.context_tokens == 0 {
        return ContextBreakdown::failure(
            &session.id,
            "Chưa có số liệu context cho conversation này (provider chưa báo số token)",
        );
    }
    let total = session.context_tokens;
    let max = limit_of_ids(&session.context_model, &session.selected_model, limits);
    let t = measure_steps(&session.steps);
    let disk_files = discover_fallback_instruction_files(&session.project_path, provider);

    let instr_raw: Vec<u64> = disk_files.iter().map(|(_, b)| b.div_ceil(4)).collect();
    let mut weights: Vec<u64> = Vec::with_capacity(instr_raw.len() + 5);
    weights.extend_from_slice(&instr_raw);
    weights.push(t.user);
    weights.push(t.assistant);
    weights.push(t.thinking);
    weights.push(t.tool_call);
    weights.push(t.tool_result);

    let measured: u64 = weights.iter().sum();
    let allocated = if measured > total {
        sources::allocate(total, &weights)
    } else {
        weights
    };

    let n_instr = instr_raw.len();
    let instr_tokens = &allocated[..n_instr];
    let user = allocated[n_instr];
    let assistant = allocated[n_instr + 1];
    let thinking = allocated[n_instr + 2];
    let call = allocated[n_instr + 3];
    let result = allocated[n_instr + 4];
    let instr_sum: u64 = instr_tokens.iter().sum();
    let accounted = instr_sum + user + assistant + thinking + call + result;
    let rest = total.saturating_sub(accounted);

    let mut categories = Vec::new();
    let mut add = |id: &str, name: &str, tokens: u64, kind: &str| {
        if tokens > 0 {
            categories.push(ContextCategory {
                id: id.to_string(),
                name: name.to_string(),
                tokens,
                kind: kind.to_string(),
            });
        }
    };
    add(
        "instructions",
        "Hướng dẫn project (ước tính)",
        instr_sum,
        "used",
    );
    add(
        "messages_user",
        "Tin nhắn người dùng (ước tính)",
        user,
        "used",
    );
    add(
        "messages_assistant",
        "Phản hồi của model (ước tính)",
        assistant,
        "used",
    );
    add("messages_thinking", "Suy nghĩ (ước tính)", thinking, "used");
    add(
        "messages_tool_calls",
        "Lệnh gọi tool (ước tính)",
        call,
        "used",
    );
    add(
        "messages_tool_results",
        "Kết quả tool (ước tính)",
        result,
        "used",
    );
    add(
        "rest",
        "System prompt, tool và lịch sử cũ hơn",
        rest,
        "used",
    );
    if max > total {
        add("free_space", "Còn trống", max - total, "free");
    }

    let mut bld = SourceBuilder::new(total);
    let mut sections: Vec<ContextSection> = Vec::new();
    let mut instr_items: Vec<ContextItem> = Vec::new();
    let disk_note = match provider {
        "codex" => {
            "Ước tính từ kích thước file trên đĩa (không tìm thấy file rollout của phiên Codex)."
        }
        "opencode" => {
            "Ước tính từ kích thước file trên đĩa (OpenCode serve chưa phản hồi /context/usage)."
        }
        _ => {
            "Ước tính từ kích thước file trên đĩa (hub agy không khả dụng hoặc chưa có tokenBreakdown)."
        }
    };
    for ((path, bytes), tokens) in disk_files.iter().zip(instr_tokens.iter().copied()) {
        if tokens == 0 {
            continue;
        }
        let path_str = path.display().to_string();
        let label = file_name(&path_str);
        bld.add(
            format!("instruction:{path_str}"),
            GROUP_INSTRUCTIONS,
            label.clone(),
            path_str.clone(),
            *bytes,
            tokens,
            true,
            false,
            disk_note,
        );
        instr_items.push(ContextItem {
            name: label,
            detail: path_str,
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
    bld.add(
        "system:rest".to_string(),
        GROUP_SYSTEM,
        "System prompt, tool và lịch sử cũ hơn".to_string(),
        String::new(),
        0,
        rest,
        true,
        false,
        "",
    );
    for (id, label, tokens) in [
        ("message:user", "Tin nhắn người dùng", user),
        ("message:assistant", "Phản hồi của AI", assistant),
        ("message:thinking", "Suy nghĩ của AI", thinking),
        ("message:tool_call", "Lệnh gọi tool", call),
        ("message:tool_result", "Kết quả tool", result),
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

    let sources = bld.finish();
    let hints = sources::build_file_hints(&sources, total);
    let step_count = session.steps.len();
    let provider_label = match provider {
        "codex" => "Codex",
        "opencode" => "OpenCode",
        _ => "agy",
    };
    ContextBreakdown {
        ok: true,
        error: String::new(),
        conversation_id: session.id.clone(),
        provider: provider.to_string(),
        model: session.context_model.clone(),
        estimated: true,
        source_note: format!(
            "Chỉ tổng token là số đo thật của {provider_label}. Các thành phần được ước tính từ file hướng dẫn trên đĩa và {step_count} bước gần nhất đang tải; kết quả tool chỉ tính phần tóm tắt nên có thể thấp hơn thực tế."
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
            user_tokens: user,
            assistant_tokens: assistant,
            thinking_tokens: thinking,
            tool_call_tokens: call,
            tool_result_tokens: result,
            attachment_tokens: 0,
            other_tokens: rest,
            tools: t.tools,
            attachments: Vec::new(),
        }),
        sections,
        sources,
        hints,
        fetched_at: chrono::Utc::now().to_rfc3339(),
    }
}

#[allow(dead_code)]
fn provider_of(source: &str) -> &'static str {
    match source {
        "codex" => "codex",
        "opencode" => "opencode",
        _ => "agy",
    }
}

#[allow(dead_code)]
pub(super) fn from_session(
    session: &ConversationSession,
    limits: &HashMap<String, u64>,
) -> ContextBreakdown {
    from_session_with_files(session, limits, provider_of(&session.source))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::ToolCallInfo;

    fn step(source: &str, ty: &str, content: &str) -> AgentStep {
        AgentStep {
            source: source.into(),
            step_type: ty.into(),
            content: content.into(),
            ..AgentStep::default()
        }
    }

    #[test]
    fn approx_tokens_rounds_up_by_four_bytes() {
        assert_eq!(approx_tokens(""), 0);
        assert_eq!(approx_tokens("abcd"), 1);
        assert_eq!(approx_tokens("abcde"), 2);
        // "à" là 2 byte UTF-8
        assert_eq!(approx_tokens("àà"), 1);
    }

    #[test]
    fn measure_splits_user_assistant_and_tools() {
        let mut ai = step("MODEL", "PLANNER_RESPONSE", "12345678");
        ai.thinking = "abcd".into();
        let mut call = ToolCallInfo {
            name: "Read".into(),
            args: HashMap::new(),
            summary_label: String::new(),
            target_path: None,
            repo_tag: String::new(),
            tool_use_id: String::new(),
            result_brief: "x".repeat(40),
            image_urls: Vec::new(),
        };
        call.args.insert("path".into(), serde_json::json!("a.rs"));
        ai.tool_calls.push(call);
        let steps = vec![step("USER", "USER_INPUT", "abcdefgh"), ai];
        let t = measure_steps(&steps);
        assert_eq!(t.user, 2);
        assert_eq!(t.assistant, 2);
        assert_eq!(t.thinking, 1);
        assert_eq!(t.tool_result, 10);
        assert!(t.tool_call > 0);
        assert_eq!(t.tools.len(), 1);
        assert_eq!(t.tools[0].name, "Read");
    }

    #[test]
    fn limit_falls_back_to_model_without_effort_suffix() {
        let mut limits = HashMap::new();
        limits.insert("codex:gpt-6".to_string(), 400_000u64);
        limits.insert("agy:gemini-4".to_string(), 1_000_000u64);
        let mk = |ctx: &str, sel: &str| limit_of_ids(ctx, sel, &limits);
        assert_eq!(mk("codex:gpt-6", ""), 400_000);
        assert_eq!(mk("", "codex:gpt-6-high"), 400_000);
        assert_eq!(mk("agy:unknown", ""), 0);
    }

    #[test]
    fn limit_strips_sandbox_account_suffix_before_lookup() {
        let mut limits = HashMap::new();
        limits.insert("codex:gpt-6.2-sol".to_string(), 475_000u64);
        limits.insert("agy:gemini-4".to_string(), 1_000_000u64);
        assert_eq!(
            limit_of_ids("codex:gpt-6.2-sol@sb-abc123", "", &limits),
            475_000
        );
        assert_eq!(
            limit_of_ids("", "codex:gpt-6.2-sol-high@sb-abc123", &limits),
            475_000
        );
        assert_eq!(
            limit_of_ids(" agy:gemini-4-medium@sb-xyz ", "", &limits),
            1_000_000
        );
        assert_eq!(limit_of_ids("codex:unknown@sb-abc123", "", &limits), 0);
    }

    #[test]
    fn fallback_scans_project_agents_md_and_builds_sources_and_hints() {
        let dir = std::env::temp_dir().join(format!("muop-est-fb-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let agents = dir.join("AGENTS.md");
        std::fs::write(&agents, "a".repeat(24_000)).unwrap(); // ~6000 token

        let mut session = crate::context_usage::blank_session("agy-fb", "agy");
        session.project_path = dir.display().to_string();
        session.context_tokens = 20_000;
        session.context_model = "agy:gemini-4".into();
        session.steps = vec![step("USER", "USER_INPUT", "xin chào")];
        let b = from_session_with_files(&session, &HashMap::new(), "agy");
        assert!(b.ok && b.estimated);
        assert_eq!(b.sources.iter().map(|s| s.tokens).sum::<u64>(), 20_000);
        let src = b
            .sources
            .iter()
            .find(|s| s.path == agents.display().to_string())
            .expect("AGENTS.md source");
        assert_eq!(src.group, GROUP_INSTRUCTIONS);
        assert_eq!(src.tokens, 6_000);
        assert!(b
            .hints
            .iter()
            .any(|h| h.severity == "warn" && h.source_id == src.id));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
