//! Chuyển các bản ghi `delegated_tasks` thành `SubagentLane` để hiện trong Agent map
//! như một sub-agent thật (hỗ trợ cả đa tầng theo `parent_conversation_id`).

use crate::infra::store::{self, DelegatedTaskRow};
use crate::models::{
    AgentStep, ChatTurnStreamState, FileTouchRecord, PmPlanDto, PmPlanTaskDto, SubagentDetailDto,
    SubagentLane, SubagentLiveStateDto, SubagentPmContextDto,
};
use std::collections::HashMap;

const MAX_LANE_STEPS: usize = 25;
const DETAIL_MAX_STEPS: usize = 200;

pub fn short_model_label(model: &str) -> String {
    // Hậu tố tài khoản sandbox (`@<id>`) chỉ chọn tài khoản, không thuộc tên model hiển thị
    let clean = crate::chat::provider::split_account(model)
        .0
        .trim()
        .trim_start_matches("claude-cli:")
        .trim_start_matches("agy:")
        .trim_start_matches("codex:")
        .trim_start_matches("opencode:");
    if clean.is_empty() {
        return "auto".to_string();
    }
    clean.to_string()
}

/// Tách mức độ suy nghĩ từ hậu tố model id (vd. `codex:gpt-6.2-sol-high` → `"high"`,
/// `opencode:opencode/deepseek-v4.1-flash-free#low` → `"low"`).
pub fn extract_reasoning_effort(model: &str) -> String {
    let clean = short_model_label(model);
    if let Some((_, variant)) = clean.rsplit_once('#') {
        let lower = variant.trim().to_ascii_lowercase();
        return match lower.as_str() {
            "none" | "minimal" | "low" | "medium" | "high" | "xhigh" | "max" => lower,
            _ => String::new(),
        };
    }
    let Some((_, suffix)) = clean.rsplit_once('-') else {
        return String::new();
    };
    let lower = suffix.trim().to_ascii_lowercase();
    match lower.as_str() {
        "none" | "minimal" | "low" | "medium" | "high" | "xhigh" | "max" => lower,
        _ => String::new(),
    }
}

/// Mức suy luận của rollout Codex của worker, đọc đúng gốc của tài khoản trong hậu tố model (`@<id>`);
/// không có hậu tố thì đọc rollout của tài khoản chính.
fn codex_session_effort(model: &str, conversation_id: &str) -> String {
    if !model.trim().starts_with("codex:") {
        return String::new();
    }
    use crate::scanner::codex_rollout;
    match crate::chat::provider::account_of(model) {
        Some((crate::chat::provider::Provider::Codex, account)) => {
            codex_rollout::codex_home_for(Some(&account))
                .map(|root| {
                    codex_rollout::session_effort_in_root(&root, Some(&account), conversation_id)
                })
                .unwrap_or_default()
        }
        // Claude/agy sandbox không có rollout Codex
        Some(_) => String::new(),
        None => codex_rollout::session_effort(conversation_id),
    }
}

pub fn provider_of_model(model: &str, fallback: &str) -> String {
    let trimmed = crate::chat::provider::split_account(model).0;
    if trimmed.starts_with("opencode:") {
        return "opencode".to_string();
    }
    if trimmed.starts_with("claude-cli:") || trimmed.starts_with("claude-") {
        return "claude-cli".to_string();
    }
    if trimmed.starts_with("codex:") {
        return "codex-cli".to_string();
    }
    if trimmed.starts_with("agy:") {
        return "agy".to_string();
    }
    fallback.to_string()
}

fn sum_file_lines(files: &[FileTouchRecord]) -> (usize, usize) {
    let mut added = 0usize;
    let mut removed = 0usize;
    for f in files {
        added += f.added_lines;
        removed += f.removed_lines;
    }
    (added, removed)
}

fn step_action_brief(steps: &[AgentStep]) -> (String, String) {
    let Some(last) = steps.last() else {
        return (String::new(), String::new());
    };
    let tool = last.tool_calls.last();
    let tool_name = tool.map(|t| t.name.clone()).unwrap_or_default();
    if let Some(tc) = tool {
        if !tc.summary_label.trim().is_empty() {
            return (tc.summary_label.clone(), tool_name);
        }
    }
    for s in steps.iter().rev() {
        if !s.vietnamese_detail.trim().is_empty() {
            let label = if !s.vietnamese_title.trim().is_empty()
                && s.vietnamese_title != "Phản hồi của Codex"
            {
                format!("{}: {}", s.vietnamese_title, s.vietnamese_detail)
            } else {
                s.vietnamese_detail.clone()
            };
            return (label, tool_name);
        }
        if !s.vietnamese_title.trim().is_empty() {
            return (s.vietnamese_title.clone(), tool_name);
        }
        if !s.content.trim().is_empty() {
            return (s.content.chars().take(140).collect(), tool_name);
        }
    }
    (String::new(), tool_name)
}

#[cfg(test)]
mod short_label_tests {
    use super::*;

    #[test]
    fn strips_provider_prefix_for_each_provider() {
        assert_eq!(short_model_label("codex:gpt-6-sol-high"), "gpt-6-sol-high");
        assert_eq!(short_model_label("agy:gemini-2.5-pro"), "gemini-2.5-pro");
        assert_eq!(short_model_label("claude-cli:sonnet"), "sonnet");
        assert_eq!(
            short_model_label("opencode:opencode/deepseek-v4.1-flash-free#low"),
            "opencode/deepseek-v4.1-flash-free#low"
        );
        assert_eq!(short_model_label("  "), "auto");
    }

    #[test]
    fn opencode_model_label_effort_and_provider() {
        assert_eq!(
            provider_of_model("opencode:opencode/deepseek-v4.1-flash-free#low", ""),
            "opencode"
        );
        assert_eq!(
            extract_reasoning_effort("opencode:opencode/deepseek-v4.1-flash-free#low"),
            "low"
        );
        assert_eq!(
            extract_reasoning_effort("opencode:muse/muse-glimmer-1.5#high"),
            "high"
        );
        assert_eq!(
            extract_reasoning_effort("opencode:muse/muse-glimmer-1.5"),
            ""
        );
    }

    #[test]
    fn account_suffix_is_not_part_of_label_effort_or_provider() {
        assert_eq!(
            short_model_label("claude-cli:claude-sonnet-5-5-high@sb-dev"),
            "claude-sonnet-5-5-high"
        );
        assert_eq!(
            short_model_label("codex:gpt-6-sol-xhigh@sb-dev"),
            "gpt-6-sol-xhigh"
        );
        assert_eq!(
            extract_reasoning_effort("codex:gpt-6-sol-xhigh@sb-dev"),
            "xhigh"
        );
        assert_eq!(
            extract_reasoning_effort("claude-cli:claude-opus-5-5-high@sb-dev"),
            "high"
        );
        assert_eq!(
            provider_of_model("codex:gpt-6-sol-high@sb-dev", ""),
            "codex-cli"
        );
        assert_eq!(
            provider_of_model("claude-cli:claude-opus-5-5@sb-dev", ""),
            "claude-cli"
        );
    }

    #[test]
    fn extracts_reasoning_effort_from_model_id() {
        assert_eq!(extract_reasoning_effort("codex:gpt-6.2-sol-high"), "high");
        assert_eq!(extract_reasoning_effort("codex:gpt-6.2-sol-xhigh"), "xhigh");
        assert_eq!(
            extract_reasoning_effort("claude-cli:claude-opus-4-6-max"),
            "max"
        );
        assert_eq!(
            extract_reasoning_effort("agy:gemini-3-pro-medium"),
            "medium"
        );
        assert_eq!(extract_reasoning_effort("claude-cli:sonnet"), "");
    }

    #[test]
    fn maps_delegated_statuses_accurately() {
        assert_eq!(map_lane_status("queued", false), "waiting");
        assert_eq!(map_lane_status("running", false), "running");
        assert_eq!(map_lane_status("completed", false), "completed");
        assert_eq!(map_lane_status("failed", false), "error");
        assert_eq!(map_lane_status("cancelled", false), "cancelled");
        assert_eq!(map_lane_status("blocked", false), "blocked");
        assert_eq!(map_lane_status("interrupted", false), "interrupted");
        assert_eq!(map_lane_status("failed", true), "running");
    }
}

pub fn map_lane_status(status: &str, child_running: bool) -> String {
    if child_running {
        return "running".to_string();
    }
    match status {
        "queued" => "waiting".to_string(),
        "running" => "running".to_string(),
        "completed" => "completed".to_string(),
        "interrupted" => "interrupted".to_string(),
        "cancelled" => "cancelled".to_string(),
        "blocked" => "blocked".to_string(),
        "failed" => "error".to_string(),
        other => other.to_string(),
    }
}

fn parent_lane_id(row: &DelegatedTaskRow, is_merged_thread: bool) -> String {
    if row.parent_conversation_id == row.root_conversation_id {
        if is_merged_thread {
            row.root_conversation_id.clone()
        } else {
            "Coordinator".to_string()
        }
    } else {
        row.parent_conversation_id.clone()
    }
}

/// Dựng danh sách lane cho mọi sub-agent được giao việc thuộc `root_id`.
/// `include_steps`: khi `true` (chi tiết session hoặc session đang active) đọc bước & file sửa từ child.
pub fn build_delegated_lanes(
    root_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
    include_steps: bool,
    is_merged_thread: bool,
) -> Vec<SubagentLane> {
    let rows = store::delegated_tasks_by_root(root_id);
    if rows.is_empty() {
        return Vec::new();
    }

    rows.into_iter()
        .map(|row| {
            let child_running = active_streams
                .get(&row.child_conversation_id)
                .is_some_and(|st| st.is_running);
            let status = map_lane_status(&row.status, child_running);
            let mut total_input_tokens = 0u64;
            let mut total_output_tokens = 0u64;
            let mut total_cache_tokens = 0u64;
            let mut context_tokens = 0u64;
            let mut total_steps = 0usize;
            let mut files_added_lines = 0usize;
            let mut files_removed_lines = 0usize;
            let (steps, files_modified, last_step_index, action_text, current_tool_name) =
                if include_steps {
                    if let Some(child) = crate::scanner::get_single_session_raw_no_redirect(
                        &row.child_conversation_id,
                        active_streams,
                    ) {
                        total_input_tokens = child.total_input_tokens;
                        total_output_tokens = child.total_output_tokens;
                        total_cache_tokens = child.total_cache_tokens;
                        context_tokens = child.context_tokens;
                        let total = child.steps.len();
                        total_steps = total;
                        let start = total.saturating_sub(MAX_LANE_STEPS);
                        let tail = child.steps[start..].to_vec();
                        let (added, removed) = sum_file_lines(&child.files_touched);
                        files_added_lines = added;
                        files_removed_lines = removed;
                        let files: Vec<String> = child
                            .files_touched
                            .iter()
                            .map(|f| f.path.clone())
                            .collect::<std::collections::BTreeSet<_>>()
                            .into_iter()
                            .collect();
                        let last_idx = tail.last().map(|s| s.step_index).unwrap_or(0);
                        let (action, tool) = step_action_brief(&tail);
                        (tail, files, last_idx, action, tool)
                    } else {
                        (Vec::new(), Vec::new(), 0, String::new(), String::new())
                    }
                } else {
                    (Vec::new(), Vec::new(), 0, String::new(), String::new())
                };

            let fallback_history: Vec<String> =
                serde_json::from_str(&row.fallback_history_json).unwrap_or_default();
            let role_label = if row.role.trim().is_empty() {
                short_model_label(&row.assigned_model)
            } else {
                format!(
                    "{} · {}",
                    row.role.trim(),
                    short_model_label(&row.assigned_model)
                )
            };
            let progress = match status.as_str() {
                "completed" => 1.0,
                "error" | "cancelled" | "interrupted" => 1.0,
                "waiting" => 0.1,
                _ => {
                    if total_steps > 0 {
                        (total_steps as f64 / (total_steps + 4) as f64).clamp(0.2, 0.9)
                    } else {
                        0.2
                    }
                }
            };
            let mut reasoning_effort = extract_reasoning_effort(&row.assigned_model);
            if reasoning_effort.is_empty() && !row.child_conversation_id.is_empty() {
                reasoning_effort =
                    codex_session_effort(&row.assigned_model, &row.child_conversation_id);
            }

            SubagentLane {
                id: row.child_conversation_id.clone(),
                name: if row.title.trim().is_empty() {
                    short_model_label(&row.assigned_model)
                } else {
                    row.title.clone()
                },
                role: role_label,
                target_repo: std::path::Path::new(&row.project_path)
                    .file_name()
                    .and_then(|n| n.to_str())
                    .unwrap_or("")
                    .to_string(),
                status: status.clone(),
                current_phase: status,
                current_step_index: last_step_index,
                current_action_text: if !action_text.is_empty() {
                    action_text
                } else if !row.summary.is_empty() {
                    row.summary.chars().take(140).collect()
                } else if !row.error.is_empty() {
                    row.error.chars().take(140).collect()
                } else {
                    String::new()
                },
                current_tool_name,
                prompt_brief: row.prompt_brief.clone(),
                steps,
                progress,
                files_modified,
                last_updated: Some(row.updated_at.clone()),
                parent_id: parent_lane_id(&row, is_merged_thread),
                spawned: true,
                spawn_step_index: row.parent_step_index,
                spawned_at: row.spawned_at.clone(),
                member_source: row.parent_member_source.clone(),
                is_delegated: true,
                task_id: row.task_id.clone(),
                child_conversation_id: row.child_conversation_id.clone(),
                assigned_model: row.assigned_model.clone(),
                depth: row.depth,
                fallback_attempts: row.fallback_attempts,
                summary: row.summary.clone(),
                error: row.error.clone(),
                fallback_history,
                total_input_tokens,
                total_output_tokens,
                total_cache_tokens,
                context_tokens,
                total_steps,
                reasoning_effort,
                started_at: row.spawned_at.clone(),
                files_added_lines,
                files_removed_lines,
            }
        })
        .collect()
}

fn live_dto_from_stream(stream: &ChatTurnStreamState) -> SubagentLiveStateDto {
    SubagentLiveStateDto {
        is_running: stream.is_running,
        active_step_type: stream.active_step_type.clone(),
        streaming_text: super::tail_utf8(&stream.streaming_text, 4000),
        thinking_text: super::tail_utf8(&stream.thinking_text, 4000),
        thinking_tokens: stream.thinking_tokens,
        error: stream.error.clone(),
    }
}

fn pm_context_of(plan: &PmPlanDto, task: &PmPlanTaskDto) -> SubagentPmContextDto {
    SubagentPmContextDto {
        plan_id: plan.plan_id.clone(),
        plan_task_id: task.id.clone(),
        plan_status: plan.status.clone(),
        wave: task.wave as u32,
        estimated_complexity: task.estimated_complexity.clone(),
        priority_rank: task.priority_rank,
        scope_files: task.scope_files.clone(),
        depends_on: task.depends_on.clone(),
        acceptance_criteria: task.acceptance_criteria.clone(),
        retries_used: task.retries_used,
    }
}

fn find_pm_task_for_delegated(root_id: &str, task_id: &str) -> Option<(PmPlanDto, PmPlanTaskDto)> {
    if root_id.is_empty() || task_id.is_empty() {
        return None;
    }
    for plan in store::list_pm_plans_for_root(root_id) {
        if let Some(task) = plan.tasks.iter().find(|t| t.task_id == task_id).cloned() {
            return Some((plan, task));
        }
    }
    None
}

fn detail_from_delegated_row(
    row: DelegatedTaskRow,
    plan_pair: Option<(PmPlanDto, PmPlanTaskDto)>,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> SubagentDetailDto {
    let linked_pm =
        plan_pair.or_else(|| find_pm_task_for_delegated(&row.root_conversation_id, &row.task_id));
    let active = active_streams.get(&row.child_conversation_id);
    let child_running = active.is_some_and(|st| st.is_running);
    let status = map_lane_status(&row.status, child_running);
    let fallback_history: Vec<String> =
        serde_json::from_str(&row.fallback_history_json).unwrap_or_default();

    let mut steps = Vec::new();
    let mut files_touched = Vec::new();
    let mut total_input_tokens = 0u64;
    let mut total_output_tokens = 0u64;
    let mut total_cache_tokens = 0u64;
    let mut context_tokens = 0u64;
    let mut total_steps = 0usize;
    let mut executed_model = String::new();

    if let Some(child) = crate::scanner::get_single_session_raw_no_redirect(
        &row.child_conversation_id,
        active_streams,
    ) {
        total_input_tokens = child.total_input_tokens;
        total_output_tokens = child.total_output_tokens;
        total_cache_tokens = child.total_cache_tokens;
        context_tokens = child.context_tokens;
        total_steps = child.steps.len();
        let start = total_steps.saturating_sub(DETAIL_MAX_STEPS);
        steps = child.steps[start..].to_vec();
        files_touched = child.files_touched;
        executed_model = if !child.context_model.is_empty() {
            child.context_model
        } else {
            steps
                .iter()
                .rev()
                .find(|s| !s.model.is_empty())
                .map(|s| s.model.clone())
                .unwrap_or_default()
        };
    }

    let (action_text, current_tool_name) = step_action_brief(&steps);
    let mut reasoning_effort = extract_reasoning_effort(&row.assigned_model);
    if reasoning_effort.is_empty() {
        reasoning_effort = extract_reasoning_effort(&executed_model);
    }
    if reasoning_effort.is_empty() && !row.child_conversation_id.is_empty() {
        reasoning_effort = codex_session_effort(&row.assigned_model, &row.child_conversation_id);
    }
    let prompt = linked_pm
        .as_ref()
        .map(|(_, t)| t.prompt.clone())
        .filter(|p| !p.trim().is_empty())
        .unwrap_or_else(|| row.prompt_brief.clone());

    let name = if !row.title.trim().is_empty() {
        row.title.clone()
    } else if let Some((_, ref t)) = linked_pm {
        format!("{} · {}", t.id, t.title)
    } else {
        short_model_label(&row.assigned_model)
    };
    let role = if !row.role.trim().is_empty() {
        row.role.clone()
    } else {
        linked_pm
            .as_ref()
            .map(|(_, t)| t.role.clone())
            .unwrap_or_default()
    };

    SubagentDetailDto {
        id: if !row.child_conversation_id.is_empty() {
            row.child_conversation_id.clone()
        } else {
            row.task_id.clone()
        },
        task_id: row.task_id.clone(),
        child_conversation_id: row.child_conversation_id.clone(),
        parent_id: row.parent_conversation_id.clone(),
        root_conversation_id: row.root_conversation_id.clone(),
        name,
        role,
        target_repo: std::path::Path::new(&row.project_path)
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("")
            .to_string(),
        status,
        is_delegated: true,
        depth: row.depth,
        provider: provider_of_model(&row.assigned_model, &row.child_provider),
        assigned_model: row.assigned_model.clone(),
        requested_model: row.requested_model.clone(),
        executed_model,
        reasoning_effort,
        prompt,
        current_action_text: action_text,
        current_tool_name,
        started_at: row.spawned_at.clone(),
        updated_at: row.updated_at.clone(),
        finished_at: row.finished_at.clone(),
        total_input_tokens,
        total_output_tokens,
        total_cache_tokens,
        context_tokens,
        total_steps,
        steps,
        files_touched,
        fallback_attempts: row.fallback_attempts,
        fallback_history,
        summary: row.summary.clone(),
        error: row.error.clone(),
        live: active.map(live_dto_from_stream),
        pm_context: linked_pm.map(|(plan, task)| pm_context_of(&plan, &task)),
    }
}

fn detail_from_pm_task_only(plan: &PmPlanDto, task: &PmPlanTaskDto) -> SubagentDetailDto {
    let model = if !task.assigned_model.trim().is_empty() {
        task.assigned_model.clone()
    } else {
        task.requested_model.clone()
    };
    let reasoning_effort = extract_reasoning_effort(&model);
    let files_touched = task
        .files_modified
        .iter()
        .map(|path| FileTouchRecord {
            path: path.clone(),
            action: "EDIT".to_string(),
            repo: std::path::Path::new(&plan.project_path)
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or("")
                .to_string(),
            agent_name: format!("{} · {}", task.id, task.title),
            step_index: 0,
            timestamp: plan.updated_at.clone(),
            added_lines: 0,
            removed_lines: 0,
            diff_preview: String::new(),
            source: String::new(),
        })
        .collect();
    SubagentDetailDto {
        id: if !task.child_conversation_id.is_empty() {
            task.child_conversation_id.clone()
        } else if !task.task_id.is_empty() {
            task.task_id.clone()
        } else {
            format!("{}:{}", plan.plan_id, task.id)
        },
        task_id: task.task_id.clone(),
        child_conversation_id: task.child_conversation_id.clone(),
        parent_id: plan.parent_conversation_id.clone(),
        root_conversation_id: plan.root_conversation_id.clone(),
        name: format!("{} · {}", task.id, task.title),
        role: task.role.clone(),
        target_repo: std::path::Path::new(&plan.project_path)
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("")
            .to_string(),
        status: map_lane_status(&task.status, false),
        is_delegated: true,
        depth: 1,
        provider: provider_of_model(&model, ""),
        assigned_model: task.assigned_model.clone(),
        requested_model: task.requested_model.clone(),
        executed_model: String::new(),
        reasoning_effort,
        prompt: task.prompt.clone(),
        current_action_text: String::new(),
        current_tool_name: String::new(),
        started_at: String::new(),
        updated_at: plan.updated_at.clone(),
        finished_at: None,
        total_input_tokens: 0,
        total_output_tokens: 0,
        total_cache_tokens: 0,
        context_tokens: 0,
        total_steps: 0,
        steps: Vec::new(),
        files_touched,
        fallback_attempts: task.fallback_attempts,
        fallback_history: Vec::new(),
        summary: task.summary.clone(),
        error: task.error.clone(),
        live: None,
        pm_context: Some(pm_context_of(plan, task)),
    }
}

/// Dựng chi tiết đầy đủ cho một sub-agent từ nhiều khóa tra cứu:
/// - `taskId` (delegated worker)
/// - `planId` + `planTaskId` (task trong kế hoạch PM, kể cả khi chưa chạy `planned`)
/// - `childId` (id conversation con)
/// - `parentId` + `laneId` (hỗ trợ cả delegated, Claude native và Antigravity native)
pub fn build_subagent_detail(
    task_id: &str,
    child_id: &str,
    parent_id: &str,
    lane_id: &str,
    plan_id: &str,
    plan_task_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<SubagentDetailDto> {
    let task_id = task_id.trim();
    let child_id = child_id.trim();
    let parent_id = parent_id.trim();
    let lane_id = lane_id.trim();
    let plan_id = plan_id.trim();
    let plan_task_id = plan_task_id.trim();

    // 1. Tra theo PM plan + planTaskId (ghép dữ liệu delegated worker nếu đã khởi chạy)
    if !plan_id.is_empty() && !plan_task_id.is_empty() {
        if let Some(plan) = store::pm_plan_by_id(plan_id) {
            if let Some(task) = plan.tasks.iter().find(|t| t.id == plan_task_id).cloned() {
                if !task.task_id.is_empty() {
                    if let Some(row) = store::delegated_task_by_id(&task.task_id) {
                        return Some(detail_from_delegated_row(
                            row,
                            Some((plan, task)),
                            active_streams,
                        ));
                    }
                }
                if !task.child_conversation_id.is_empty() {
                    if let Some(row) = store::delegated_task_by_child(&task.child_conversation_id) {
                        return Some(detail_from_delegated_row(
                            row,
                            Some((plan, task)),
                            active_streams,
                        ));
                    }
                }
                return Some(detail_from_pm_task_only(&plan, &task));
            }
        }
    }

    // 2. Tra theo taskId
    if !task_id.is_empty() {
        if let Some(row) = store::delegated_task_by_id(task_id) {
            return Some(detail_from_delegated_row(row, None, active_streams));
        }
    }

    // 3. Tra theo childId
    if !child_id.is_empty() {
        if let Some(row) = store::delegated_task_by_child(child_id) {
            return Some(detail_from_delegated_row(row, None, active_streams));
        }
    }

    // 4. Tra theo parentId + laneId (delegated → Claude native → Agy native)
    if !parent_id.is_empty() && !lane_id.is_empty() {
        let root_id = store::delegated_task_by_child(parent_id)
            .map(|t| t.root_conversation_id)
            .unwrap_or_else(|| crate::chat::thread::root_of(parent_id));
        if let Some(row) = store::delegated_tasks_by_root(&root_id)
            .into_iter()
            .find(|r| r.child_conversation_id == lane_id || r.task_id == lane_id)
        {
            return Some(detail_from_delegated_row(row, None, active_streams));
        }
        if let Some(detail) = crate::claude::code::claude_subagent_detail(parent_id, lane_id) {
            return Some(detail);
        }
        if let Some(detail) =
            crate::scanner::agy_subagent_detail(parent_id, lane_id, active_streams)
        {
            return Some(detail);
        }
    }

    // 5. Fallback: childId là subagent Agy native (tự tìm parent từ DB)
    if !child_id.is_empty() {
        if let Some(detail) = crate::scanner::agy_subagent_detail_by_child(child_id, active_streams)
        {
            return Some(detail);
        }
    }

    None
}
