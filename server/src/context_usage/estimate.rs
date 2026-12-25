//! Ước tính phân rã context cho provider không có API phân rã (agy, Codex).
//!
//! Tổng token và giới hạn là số thật của provider (`context_tokens`, bảng giới hạn model). Phần tin nhắn
//! gần đây được ước tính theo độ dài chữ của các bước đang tải; phần còn lại (system prompt, tool, các
//! tin cũ ngoài cửa sổ bước đã tải) gộp vào một nhóm riêng. Không giả vờ biết chi tiết hơn thế.

use super::{ContextBreakdown, ContextCategory, ContextMessages, ContextToolUsage};
use crate::models::{AgentStep, ConversationSession};
use std::collections::HashMap;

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

fn provider_of(source: &str) -> &'static str {
    match source {
        "codex" => "codex",
        _ => "agy",
    }
}

/// Giới hạn context của model: `context_model` (id đầy đủ) rồi model đã chọn, bỏ hậu tố mức suy luận
/// nếu bảng giới hạn không có id nguyên. 0 nếu không rõ.
pub(super) fn limit_of_ids(ctx: &str, selected: &str, limits: &HashMap<String, u64>) -> u64 {
    for id in [ctx, selected] {
        let id = id.trim();
        if id.is_empty() {
            continue;
        }
        if let Some(v) = limits.get(id) {
            return *v;
        }
        if let Some((base, _)) = id.rsplit_once('-') {
            if let Some(v) = limits.get(base) {
                return *v;
            }
        }
    }
    0
}

pub(super) fn from_session(
    session: &ConversationSession,
    limits: &HashMap<String, u64>,
) -> ContextBreakdown {
    let provider = provider_of(&session.source);
    if session.context_tokens == 0 {
        return ContextBreakdown::failure(
            &session.id,
            "Chưa có số liệu context cho conversation này (provider chưa báo số token)",
        );
    }
    let total = session.context_tokens;
    let max = limit_of_ids(&session.context_model, &session.selected_model, limits);
    let t = measure_steps(&session.steps);
    let measured = t.user + t.assistant + t.thinking + t.tool_call + t.tool_result;
    // Ước tính không được vượt số đo thật
    let scale = if measured > total {
        total as f64 / measured as f64
    } else {
        1.0
    };
    let sc = |v: u64| (v as f64 * scale).round() as u64;
    let (user, assistant, thinking, call, result) = (
        sc(t.user),
        sc(t.assistant),
        sc(t.thinking),
        sc(t.tool_call),
        sc(t.tool_result),
    );
    let accounted = user + assistant + thinking + call + result;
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

    let step_count = session.steps.len();
    ContextBreakdown {
        ok: true,
        error: String::new(),
        conversation_id: session.id.clone(),
        provider: provider.to_string(),
        model: session.context_model.clone(),
        estimated: true,
        source_note: format!(
            "Chỉ tổng token là số đo thật của provider. Các thành phần được ước tính từ {step_count} bước gần nhất đang tải ({}); kết quả tool chỉ tính phần tóm tắt nên có thể thấp hơn thực tế.",
            if provider == "codex" { "Codex" } else { "agy" }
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
        sections: Vec::new(),
        sources: Vec::new(),
        hints: Vec::new(),
        fetched_at: chrono::Utc::now().to_rfc3339(),
    }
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
}
