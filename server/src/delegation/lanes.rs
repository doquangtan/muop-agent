//! Chuyển các bản ghi `delegated_tasks` thành `SubagentLane` để hiện trong Agent map
//! như một sub-agent thật (hỗ trợ cả đa tầng theo `parent_conversation_id`).

use crate::infra::store::{self, DelegatedTaskRow};
use crate::models::{ChatTurnStreamState, SubagentLane};
use std::collections::HashMap;

const MAX_LANE_STEPS: usize = 25;

pub fn short_model_label(model: &str) -> String {
    let clean = model
        .trim()
        .trim_start_matches("claude-cli:")
        .trim_start_matches("agy:");
    if clean.is_empty() {
        return "auto".to_string();
    }
    clean.to_string()
}

fn map_lane_status(status: &str, child_running: bool) -> String {
    if child_running {
        return "running".to_string();
    }
    match status {
        "queued" | "running" => "running".to_string(),
        "completed" => "completed".to_string(),
        "interrupted" => "interrupted".to_string(),
        "failed" | "cancelled" => "failed".to_string(),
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
            let (steps, files_modified, last_step_index, action_text) = if include_steps {
                if let Some(child) = crate::scanner::get_single_session_raw_no_redirect(
                    &row.child_conversation_id,
                    active_streams,
                ) {
                    let total = child.steps.len();
                    let start = total.saturating_sub(MAX_LANE_STEPS);
                    let tail = child.steps[start..].to_vec();
                    let files: Vec<String> = child
                        .files_touched
                        .iter()
                        .map(|f| f.path.clone())
                        .collect::<std::collections::BTreeSet<_>>()
                        .into_iter()
                        .collect();
                    let last_idx = tail.last().map(|s| s.step_index).unwrap_or(0);
                    let action = tail
                        .iter()
                        .rev()
                        .find(|s| !s.vietnamese_title.is_empty() || !s.content.trim().is_empty())
                        .map(|s| {
                            if !s.vietnamese_title.is_empty() {
                                s.vietnamese_title.clone()
                            } else {
                                s.content.chars().take(120).collect()
                            }
                        })
                        .unwrap_or_default();
                    (tail, files, last_idx, action)
                } else {
                    (Vec::new(), Vec::new(), 0, String::new())
                }
            } else {
                (Vec::new(), Vec::new(), 0, String::new())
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
                "failed" | "interrupted" => 1.0,
                _ => 0.5,
            };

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
                status,
                current_phase: if child_running || row.status == "running" {
                    "running".to_string()
                } else if row.status == "completed" {
                    "completed".to_string()
                } else if row.status == "interrupted" {
                    "interrupted".to_string()
                } else {
                    "failed".to_string()
                },
                current_step_index: last_step_index,
                current_action_text: if !action_text.is_empty() {
                    action_text
                } else if !row.summary.is_empty() {
                    row.summary.chars().take(120).collect()
                } else if !row.error.is_empty() {
                    row.error.chars().take(120).collect()
                } else {
                    String::new()
                },
                current_tool_name: String::new(),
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
            }
        })
        .collect()
}
