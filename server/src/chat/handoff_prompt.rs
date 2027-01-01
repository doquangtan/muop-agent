//! Dựng prompt bàn giao ngữ cảnh khi đổi provider giữa hai conversation trên cùng máy (`chat/handoff.rs`).
//!
//! - `build_handoff_prompt`: lần đầu sang provider đích, kèm lịch sử của conversation nguồn trong
//!   khối ngữ cảnh (`<muop-handoff-context version="1" mode="full|delta">`, được `strip_handoff_context` gỡ khỏi bong bóng chat).
//! - `build_delta_prompt`: các lần sau, chỉ kèm phần mới phát sinh ở conversation nguồn.
//!
//! Lịch sử được chọn theo ngân sách ký tự: lượt mới nhất đầy đủ, lượt cũ hơn thu thành dòng mục lục.

use crate::chat::attachments::{
    file_names_of, split_agy_attachments, split_file_block, strip_handoff_context,
    HANDOFF_CONTEXT_CLOSE, HANDOFF_CONTEXT_DELTA_OPEN, HANDOFF_CONTEXT_FULL_OPEN,
};
use crate::models::{AgentStep, ConversationSession};
use crate::scanner;

/// Ngưỡng ký tự tối đa của ngữ cảnh tóm tắt chèn trực tiếp vào prompt bàn giao
const MAX_INLINE_CONTEXT_CHARS: usize = 20_000;
/// Số ký tự tối đa của văn bản trong một lượt
const MAX_TURN_TEXT_CHARS: usize = 2_400;

/// URL `/api/session/share` của conversation nguồn trên máy này, để agent đọc đầy đủ các bước cũ
pub fn share_url(cid: &str) -> String {
    format!(
        "http://127.0.0.1:{}/api/session/share?id={cid}&from_step=0&page=0&limit=50",
        scanner::listen_port()
    )
}

/// Trạng thái một lượt đã nhóm (USER_INPUT + các bước phản hồi của agent)
#[derive(Clone)]
struct TurnSlice {
    steps: Vec<AgentStep>,
}

fn group_into_turns(steps: Vec<AgentStep>) -> Vec<TurnSlice> {
    let mut turns: Vec<TurnSlice> = Vec::new();
    let mut current: Vec<AgentStep> = Vec::new();
    for step in steps {
        if step.step_type == "USER_INPUT" && !current.is_empty() {
            turns.push(TurnSlice {
                steps: std::mem::take(&mut current),
            });
        }
        current.push(step);
    }
    if !current.is_empty() {
        turns.push(TurnSlice { steps: current });
    }
    turns
}

fn truncate_chars(text: &str, max_chars: usize) -> String {
    let trimmed = text.trim();
    if trimmed.chars().count() <= max_chars {
        return trimmed.to_string();
    }
    let head: String = trimmed.chars().take(max_chars).collect();
    format!("{head}…")
}

/// Nội dung người dùng đã gỡ khối ảnh, khối tệp và khối ngữ cảnh bàn giao; kèm tên các tệp đính kèm
fn clean_user_text_and_files(raw: &str) -> (String, Vec<String>) {
    let (without_img, _) = split_agy_attachments(raw);
    let (without_files, files) = split_file_block(&without_img);
    (strip_handoff_context(&without_files), file_names_of(&files))
}

/// Văn bản người dùng cho bàn giao/mục lục: không lộ khối tệp thô, ghi `[kèm N tệp]` nếu có tệp
fn clean_user_display_text(raw: &str) -> String {
    let (text, files) = clean_user_text_and_files(raw);
    match (files.len(), text.is_empty()) {
        (0, _) => text,
        (n, true) => format!("[kèm {n} tệp]"),
        (n, false) => format!("{text} [kèm {n} tệp]"),
    }
}

/// Phần cuối của văn bản, tối đa `max_chars` ký tự (giữ câu trả lời kết luận nằm cuối lượt)
fn tail_chars(text: &str, max_chars: usize) -> String {
    let trimmed = text.trim();
    let total = trimmed.chars().count();
    if total <= max_chars {
        return trimmed.to_string();
    }
    let skip = total - max_chars;
    let tail: String = trimmed.chars().skip(skip).collect();
    format!("…{tail}")
}

/// Số ký tự câu hỏi giữ trong dòng mục lục của một lượt cũ
const OUTLINE_QUESTION_CHARS: usize = 120;

/// Một dòng mục lục cho lượt cũ: câu hỏi rút gọn và số thao tác (không có nội dung trả lời)
fn format_turn_outline(turn: &TurnSlice, idx: usize) -> String {
    let question = turn
        .steps
        .iter()
        .find(|s| s.step_type == "USER_INPUT")
        .map(|s| clean_user_display_text(&s.content))
        .unwrap_or_default();
    let question = truncate_chars(&question.replace('\n', " "), OUTLINE_QUESTION_CHARS);
    let question = if question.is_empty() {
        "(không có nội dung)".to_string()
    } else {
        question
    };
    let tools: usize = turn.steps.iter().map(|s| s.tool_calls.len()).sum();
    let tools_note = if tools > 0 {
        format!(" · {tools} thao tác")
    } else {
        String::new()
    };
    format!("- Lượt {}: {}{}", idx + 1, question, tools_note)
}

/// Nội dung lịch sử đã chọn cho prompt và thống kê để báo cho model biết phần nào chỉ có mục lục
#[derive(Debug, Default, PartialEq)]
struct ContextBody {
    text: String,
    full: usize,
    outlined: usize,
    dropped: usize,
}

/// Chọn lượt cho prompt trong `budget` ký tự. Lượt mới nhất đi trước và được giữ đầy đủ; lượt cũ hơn
/// chuyển thành một dòng mục lục khi hết chỗ; mục lục không vừa thì bỏ (đếm vào `dropped`, phần chi tiết
/// còn đọc được qua link). `pin_first`: lượt đầu luôn đầy đủ (mục tiêu ban đầu của cuộc trò chuyện).
fn build_context_body(turns: &[TurnSlice], budget: usize, pin_first: bool) -> ContextBody {
    let n = turns.len();
    if n == 0 {
        return ContextBody::default();
    }
    let fulls: Vec<String> = turns
        .iter()
        .enumerate()
        .map(|(i, t)| format_turn_summary(t, i))
        .collect();
    let outlines: Vec<String> = turns
        .iter()
        .enumerate()
        .map(|(i, t)| format_turn_outline(t, i))
        .collect();
    let outline_len = |i: usize| outlines[i].chars().count() + 1;

    let mut full = vec![false; n];
    let mut used = 0usize;
    if pin_first {
        full[0] = true;
        used += fulls[0].chars().count() + 1;
    }
    for i in (0..n).rev() {
        if full[i] {
            continue;
        }
        let len = fulls[i].chars().count() + 1;
        // Chỗ dành cho mục lục của các lượt cũ hơn vẫn chưa được chọn đầy đủ
        let older_outlines: usize = (0..i).filter(|j| !full[*j]).map(outline_len).sum();
        let newest_forced = i == n - 1 && used == 0;
        if newest_forced || used + len + older_outlines <= budget {
            full[i] = true;
            used += len;
        } else {
            break;
        }
    }

    let remaining = budget.saturating_sub(used);
    let mut picked_outlines: Vec<usize> = Vec::new();
    let mut outline_used = 0usize;
    for i in (0..n).rev().filter(|i| !full[*i]) {
        let len = outline_len(i);
        if outline_used + len > remaining {
            break;
        }
        outline_used += len;
        picked_outlines.push(i);
    }
    let unchosen = (0..n).filter(|i| !full[*i]).count();
    let dropped = unchosen - picked_outlines.len();
    picked_outlines.sort_unstable();

    let mut text = String::new();
    if dropped > 0 {
        text.push_str(&format!("- ... đã lược {dropped} lượt cũ hơn\n"));
    }
    for i in 0..n {
        if full[i] {
            text.push('\n');
            text.push_str(&fulls[i]);
            text.push('\n');
        } else if picked_outlines.contains(&i) {
            text.push_str(&outlines[i]);
            text.push('\n');
        }
    }
    ContextBody {
        text,
        full: full.iter().filter(|b| **b).count(),
        outlined: picked_outlines.len(),
        dropped,
    }
}

fn format_turn_summary(turn: &TurnSlice, idx: usize) -> String {
    let mut lines: Vec<String> = Vec::new();
    let mut user_text = String::new();
    let mut assistant_parts: Vec<String> = Vec::new();
    let mut tools: Vec<String> = Vec::new();

    for step in &turn.steps {
        if step.step_type == "USER_INPUT" {
            let clean = clean_user_display_text(&step.content);
            if !clean.is_empty() {
                user_text = truncate_chars(&clean, MAX_TURN_TEXT_CHARS);
            }
        } else {
            for tc in &step.tool_calls {
                let label = if !tc.summary_label.trim().is_empty() {
                    tc.summary_label.trim().to_string()
                } else {
                    tc.name.clone()
                };
                let label = if tc.result_brief.trim().is_empty() {
                    label
                } else {
                    format!("{label} → {}", tc.result_brief.trim())
                };
                if !label.is_empty() && tools.len() < 12 {
                    tools.push(label);
                }
            }
            if step.step_type == "PLANNER_RESPONSE" && !step.content.trim().is_empty() {
                assistant_parts.push(truncate_chars(&step.content, MAX_TURN_TEXT_CHARS));
            }
        }
    }

    lines.push(format!("### Lượt {}", idx + 1));
    if !user_text.is_empty() {
        lines.push(format!("Người dùng: {user_text}"));
    }
    if !tools.is_empty() {
        lines.push(format!("Thao tác đã chạy: {}", tools.join("; ")));
    }
    if !assistant_parts.is_empty() {
        lines.push(format!(
            "Trợ lý: {}",
            tail_chars(&assistant_parts.join("\n"), MAX_TURN_TEXT_CHARS)
        ));
    }
    lines.join("\n")
}

/// Prompt bàn giao đầy đủ khi lần đầu chuyển conversation sang provider khác
pub fn build_handoff_prompt(
    session: &ConversationSession,
    share_url: Option<&str>,
    total_share_pages: usize,
    user_prompt: &str,
) -> String {
    let turns = group_into_turns(session.steps.clone());
    let body_pick = build_context_body(&turns, MAX_INLINE_CONTEXT_CHARS, true);
    let truncated = body_pick.dropped > 0 || body_pick.outlined > 0;

    let mut header = format!(
        "{HANDOFF_CONTEXT_FULL_OPEN}\n\
         Cuộc hội thoại \"{}\" được bàn giao từ một model khác sang bạn để tiếp tục thực thi.\n\
         Project: {}.",
        session.title.trim(),
        session.project_path.trim(),
    );

    // Liệt kê tối đa 20 file gần nhất đã chạm tới
    let mut files: Vec<String> = Vec::new();
    for f in session.files_touched.iter().rev() {
        if !files.contains(&f.path) {
            files.push(f.path.clone());
            if files.len() >= 20 {
                break;
            }
        }
    }
    if !files.is_empty() {
        files.reverse();
        header.push_str("\nFile liên quan gần đây:\n- ");
        header.push_str(&files.join("\n- "));
    }

    let mut body = String::new();
    if !body_pick.text.is_empty() {
        body.push_str("\n\nLịch sử hội thoại trước đó:\n");
        body.push_str(&body_pick.text);
    }

    if truncated || total_share_pages > 1 {
        if let Some(url) = share_url {
            let last = total_share_pages.saturating_sub(1);
            body.push_str(&format!(
                "\nNếu cần xem đầy đủ toàn bộ các bước trước đó, hãy đọc API phân trang: {url} \
                 (tổng {total_share_pages} trang, tham số page từ 0 đến {last}).\n"
            ));
        }
    }

    format!(
        "{header}{body}\n{HANDOFF_CONTEXT_CLOSE}\n\n{}",
        user_prompt.trim()
    )
}

/// Prompt cho lượt tiếp tục conversation đích: kèm các lượt mới phát sinh ở conversation nguồn (nếu có),
/// và `share_url` để đọc các lượt chỉ có mục lục. Không có gì để kèm thì trả về đúng nội dung người dùng.
pub fn build_delta_prompt(
    delta_steps: &[AgentStep],
    user_prompt: &str,
    share_url: Option<&str>,
) -> String {
    let turns = group_into_turns(delta_steps.to_vec());
    let pick = build_context_body(&turns, MAX_INLINE_CONTEXT_CHARS, false);
    if pick.text.is_empty() {
        return user_prompt.trim().to_string();
    }
    let mut intro = format!(
        "Các lượt trao đổi mới vừa diễn ra ở conversation gốc sau lần bạn xử lý gần nhất:\n{}\n",
        pick.text
    );
    if pick.outlined > 0 || pick.dropped > 0 {
        if let Some(url) = share_url {
            intro.push_str(&format!(
                "Các lượt cũ chỉ có mục lục. Muốn xem chi tiết, đọc trang: {url}\n"
            ));
        }
    }
    format!(
        "{HANDOFF_CONTEXT_DELTA_OPEN}\n{intro}{HANDOFF_CONTEXT_CLOSE}\n\n{}",
        user_prompt.trim()
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn step(idx: usize, kind: &str, content: &str) -> AgentStep {
        AgentStep {
            step_index: idx,
            source: "MODEL".into(),
            step_type: kind.into(),
            status: "DONE".into(),
            created_at: "2026-12-07T01:00:00Z".into(),
            content: content.into(),
            thinking: String::new(),
            tool_calls: Vec::new(),
            input_tokens: 0,
            output_tokens: 0,
            cache_read_tokens: 0,
            agent_name: "Coordinator".into(),
            phase: String::new(),
            vietnamese_title: String::new(),
            vietnamese_detail: String::new(),
            model: String::new(),
            model_effort: String::new(),
            provider: String::new(),
            image_count: 0,
            image_urls: Vec::new(),
            file_names: Vec::new(),
            agy_result: None,
            pm_mode: false,
            hidden_pm_context: String::new(),
        }
    }

    /// Một lượt: câu hỏi người dùng + `replies` câu trả lời dài `reply_len` ký tự mỗi câu
    fn turn(i: usize, replies: usize, reply_len: usize) -> Vec<AgentStep> {
        let mut out = vec![step(
            i * 100,
            "USER_INPUT",
            &format!("Yêu cầu số {i}: kiểm tra mục {i}."),
        )];
        for r in 0..replies {
            out.push(step(
                i * 100 + r + 1,
                "PLANNER_RESPONSE",
                &"a".repeat(reply_len),
            ));
        }
        out
    }

    fn sample_session() -> ConversationSession {
        ConversationSession {
            id: "loc-1".into(),
            title: "Sửa lỗi auth".into(),
            created_at: "2026-12-05T01:00:00Z".into(),
            updated_at: "2026-12-05T01:05:00Z".into(),
            status: "completed".into(),
            current_phase: String::new(),
            steps: Vec::new(),
            subagent_lanes: Vec::new(),
            lanes_loaded: false,
            files_touched: Vec::new(),
            commands_run: Vec::new(),
            total_input_tokens: 10,
            total_output_tokens: 20,
            total_cache_tokens: 0,
            project_name: "muop-agent".into(),
            project_path: "/home/john/p".into(),
            is_simulated: false,
            pending_plans: Vec::new(),
            git_sync_status: None,
            is_interrupted: false,
            interrupted_reason: None,
            custom_agents: Vec::new(),
            available_agents: Vec::new(),
            has_parallel_flow: false,
            source: "claude-cli".into(),
            context_tokens: 0,
            context_model: String::new(),
            selected_model: String::new(),
            pinned: false,
            merged_members: Vec::new(),
        }
    }

    #[test]
    fn handoff_prompt_wraps_context_and_keeps_user_prompt_after_marker() {
        let mut session = sample_session();
        session.steps = vec![
            step(0, "USER_INPUT", "Kiểm tra login"),
            step(1, "PLANNER_RESPONSE", "Đã thấy lỗi ở token.rs"),
        ];
        let prompt = build_handoff_prompt(
            &session,
            Some("http://127.0.0.1:8787/api/session/share?id=loc-1&from_step=0&page=0&limit=50"),
            1,
            "Sửa nốt unit test",
        );
        assert!(prompt.starts_with(HANDOFF_CONTEXT_FULL_OPEN));
        assert!(prompt.contains("Kiểm tra login"));
        assert!(prompt.contains("Đã thấy lỗi ở token.rs"));
        assert_eq!(strip_handoff_context(&prompt), "Sửa nốt unit test");
    }

    #[test]
    fn delta_without_new_turns_is_just_the_user_prompt() {
        assert_eq!(build_delta_prompt(&[], "  Hỏi tiếp ", None), "Hỏi tiếp");
    }

    #[test]
    fn user_text_never_shows_the_raw_file_block() {
        let raw = "Xem giúp\n\n[Tệp đính kèm]\n- a.pdf (2.0 KB) -> /u/files/1/a.pdf\n- b.txt (3 B) -> /u/files/2/b.txt\nHãy đọc các tệp trên bằng công cụ đọc file trước khi trả lời.";
        let shown = clean_user_display_text(raw);
        assert_eq!(shown, "Xem giúp [kèm 2 tệp]");
        assert!(!shown.contains("/u/files"));
        assert_eq!(
            clean_user_display_text(
                "[Tệp đính kèm]\n- a.pdf (2.0 KB) -> /u/files/1/a.pdf\nHãy đọc các tệp trên bằng công cụ đọc file trước khi trả lời."
            ),
            "[kèm 1 tệp]"
        );
    }

    #[test]
    fn delta_keeps_newest_turn_when_history_exceeds_budget() {
        let steps: Vec<AgentStep> = (1..=30).flat_map(|i| turn(i, 1, 1500)).collect();
        let prompt = build_delta_prompt(&steps, "", None);
        assert!(prompt.contains("Yêu cầu số 30:"), "thiếu lượt mới nhất");
        assert!(prompt.chars().count() <= MAX_INLINE_CONTEXT_CHARS + 500);
    }

    #[test]
    fn turn_summary_shows_tool_result_brief_next_to_tool_name() {
        let mut s = step(1, "PLANNER_RESPONSE", "Đã chạy xong.");
        s.tool_calls.push(crate::models::ToolCallInfo {
            name: "mcp__muop-agent__verify_start".into(),
            args: std::collections::HashMap::new(),
            summary_label: "mcp__muop-agent__verify_start".into(),
            target_path: None,
            repo_tag: String::new(),
            tool_use_id: "toolu_1".into(),
            result_brief: "jobId=job-42, ok=true".into(),
            image_urls: Vec::new(),
        });
        let turns = group_into_turns(vec![step(0, "USER_INPUT", "Verify đi."), s]);
        let summary = format_turn_summary(&turns[0], 0);
        assert!(
            summary.contains("mcp__muop-agent__verify_start → jobId=job-42, ok=true"),
            "{summary}"
        );
    }

    #[test]
    fn old_turns_become_outline_lines_and_link_is_added() {
        let steps: Vec<AgentStep> = (1..=30).flat_map(|i| turn(i, 1, 1500)).collect();
        let turns = group_into_turns(steps.clone());
        let pick = build_context_body(&turns, MAX_INLINE_CONTEXT_CHARS, false);
        assert!(
            pick.full >= 1 && pick.outlined + pick.dropped > 0,
            "{pick:?}"
        );
        assert!(
            pick.text.contains("- Lượt 1: Yêu cầu số 1:"),
            "thiếu mục lục lượt cũ"
        );
        assert!(pick.text.contains("Yêu cầu số 30:"), "thiếu lượt mới nhất");
        let prompt = build_delta_prompt(
            &steps,
            "Hỏi tiếp",
            Some("http://127.0.0.1:8787/api/session/share?id=x&from_step=0&page=0&limit=50"),
        );
        assert!(prompt
            .contains("Muốn xem chi tiết, đọc trang: http://127.0.0.1:8787/api/session/share"));
        assert!(prompt.ends_with("Hỏi tiếp"));
    }

    #[test]
    fn pinned_first_turn_stays_full_in_handoff() {
        let mut steps = turn(1, 1, 3000);
        steps.extend((2..=20).flat_map(|i| turn(i, 1, 1500)));
        let turns = group_into_turns(steps);
        let pick = build_context_body(&turns, MAX_INLINE_CONTEXT_CHARS, true);
        assert!(
            pick.text.contains("Yêu cầu số 1: kiểm tra mục 1."),
            "lượt đầu bị mục lục hóa"
        );
        assert!(pick.text.contains("Yêu cầu số 20:"));
    }

    #[test]
    fn assistant_summary_keeps_the_final_answer() {
        let mut steps = vec![step(0, "USER_INPUT", "Viết báo cáo.")];
        for k in 0..30 {
            steps.push(step(
                k + 1,
                "PLANNER_RESPONSE",
                &format!("đoạn trung gian {k} {}", "x".repeat(300)),
            ));
        }
        steps.push(step(99, "PLANNER_RESPONSE", "KẾT LUẬN CUỐI CÙNG"));
        let turns = group_into_turns(steps);
        let summary = format_turn_summary(&turns[0], 0);
        assert!(
            summary.contains("KẾT LUẬN CUỐI CÙNG"),
            "mất câu trả lời cuối"
        );
        assert!(summary.chars().count() < 3_000, "vượt giới hạn một lượt");
    }

    #[test]
    fn delta_survives_one_oversized_older_turn() {
        // Lượt cũ có 25 câu trả lời dài: tổng vượt ngân sách một mình
        let mut steps = turn(1, 25, 2000);
        steps.extend(turn(2, 1, 200));
        let prompt = build_delta_prompt(&steps, "", None);
        assert!(
            prompt.contains("Yêu cầu số 2:"),
            "lượt sau bị mất vì lượt cũ quá lớn"
        );
        assert!(prompt.chars().count() <= MAX_INLINE_CONTEXT_CHARS + 500);
    }
}
