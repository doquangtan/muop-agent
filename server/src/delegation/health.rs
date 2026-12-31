//! Nhịp kiểm tra sức khỏe task PM: định kỳ (mặc định 10 phút) đánh thức model điều phối để rà các task đang chạy.
//!
//! Mỗi nhịp, với từng kế hoạch đang chạy có worker `running`, server ghi một sự kiện `health_check` (payload là
//! ảnh chụp từng task: thời gian chạy, thời điểm có bước mới gần nhất, `idleSecs`, cờ `stalled`) rồi đánh thức
//! điều phối viên qua cơ chế `wake` như mọi sự kiện cần xử lý. Server KHÔNG tự ngắt hay hủy task (quy tắc dự án:
//! không kill bằng timeout): điều phối viên tự quyết định (đợi thêm, `delegate_cancel` + `pm_add_task replaces`,
//! `pm_skip_task`...). Không chồng sự kiện: còn `health_check` chưa ack của cùng parent thì bỏ qua nhịp đó.

use super::{events, knobs, wake};
use crate::chat::AppState;
use crate::infra::store;
use crate::models::{ChatTurnStreamState, PmPlanDto};
use chrono::{DateTime, Utc};
use serde_json::{json, Value};
use std::collections::HashMap;
use tokio::time::{self, MissedTickBehavior};

/// Loại sự kiện trong nhật ký PM.
pub const KIND: &str = "health_check";

/// Ảnh chụp một worker đang chạy lúc kiểm tra.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct TaskHealth {
    pub plan_task_id: String,
    pub task_id: String,
    pub title: String,
    pub model: String,
    pub running_secs: i64,
    /// Số giây kể từ bước mới gần nhất (hoặc từ lúc khởi chạy nếu chưa có bước nào).
    pub idle_secs: i64,
    pub last_activity_at: Option<DateTime<Utc>>,
    pub step_count: usize,
    pub last_step: String,
    pub stream_running: bool,
    pub active_step_type: String,
    pub background_tasks: usize,
}

impl TaskHealth {
    pub(crate) fn stalled(&self, stall_after_secs: i64) -> bool {
        self.idle_secs >= stall_after_secs
    }
}

/// Số giây giữa `from` và `now`, không âm.
fn secs_between(from: Option<DateTime<Utc>>, now: DateTime<Utc>) -> i64 {
    from.map_or(0, |at| (now - at).num_seconds().max(0))
}

fn parse_time(value: &str) -> Option<DateTime<Utc>> {
    DateTime::parse_from_rfc3339(value)
        .ok()
        .map(|at| at.with_timezone(&Utc))
}

/// Dựng payload `health_check` từ ảnh chụp các task (hàm thuần để kiểm thử).
pub(crate) fn build_payload(
    plan_id: &str,
    status: &str,
    tasks: &[TaskHealth],
    now: DateTime<Utc>,
    interval_secs: i64,
    stall_after_secs: i64,
) -> Value {
    let stalled: Vec<&str> = tasks
        .iter()
        .filter(|task| task.stalled(stall_after_secs))
        .map(|task| task.plan_task_id.as_str())
        .collect();
    json!({
        "planId": plan_id,
        "planStatus": status,
        "checkedAt": now.to_rfc3339(),
        "intervalSecs": interval_secs,
        "stallAfterSecs": stall_after_secs,
        "runningCount": tasks.len(),
        "stalledTasks": stalled,
        "tasks": tasks.iter().map(|task| json!({
            "planTaskId": task.plan_task_id,
            "taskId": task.task_id,
            "title": task.title,
            "model": task.model,
            "runningSecs": task.running_secs,
            "idleSecs": task.idle_secs,
            "lastActivityAt": task.last_activity_at.map(|at| at.to_rfc3339()),
            "stepCount": task.step_count,
            "lastStep": task.last_step,
            "streamRunning": task.stream_running,
            "activeStepType": task.active_step_type,
            "backgroundTasks": task.background_tasks,
            "stalled": task.stalled(stall_after_secs),
        })).collect::<Vec<_>>(),
        "hint": if stalled.is_empty() {
            "Không task nào đứng quá lâu. Tiếp tục vòng lặp sự kiện."
        } else {
            "Có task không có bước mới quá lâu (stalledTasks). Xem delegate_status rồi quyết định: chờ thêm nếu đang chạy lệnh dài hợp lý, hoặc delegate_cancel + pm_add_task replaces (đổi model/CLI nếu cần), hoặc pm_skip_task."
        },
    })
}

/// Ảnh chụp các worker `running` của một kế hoạch. Đọc SQLite/transcript: gọi trong `spawn_blocking`.
fn snapshot_plan(
    plan: &PmPlanDto,
    streams: &HashMap<String, ChatTurnStreamState>,
    now: DateTime<Utc>,
) -> Vec<TaskHealth> {
    let mut out = Vec::new();
    for task in plan
        .tasks
        .iter()
        .filter(|task| task.status == "running" && !task.task_id.is_empty())
    {
        let row = store::delegated_task_by_id(&task.task_id);
        let spawned = row.as_ref().and_then(|row| parse_time(&row.spawned_at));
        let child = if task.child_conversation_id.is_empty() {
            row.as_ref()
                .map(|row| row.child_conversation_id.clone())
                .unwrap_or_default()
        } else {
            task.child_conversation_id.clone()
        };
        let session = (!child.is_empty())
            .then(|| crate::scanner::get_single_session_raw_no_redirect(&child, &HashMap::new()))
            .flatten();
        let last = session.as_ref().and_then(|session| session.steps.last());
        let last_activity = last
            .and_then(|step| parse_time(&step.created_at))
            .or(spawned);
        let stream = streams.get(&child);
        out.push(TaskHealth {
            plan_task_id: task.id.clone(),
            task_id: task.task_id.clone(),
            title: task.title.clone(),
            model: task.assigned_model.clone(),
            running_secs: secs_between(spawned, now),
            idle_secs: secs_between(last_activity, now),
            last_activity_at: last_activity,
            step_count: session.as_ref().map_or(0, |session| session.steps.len()),
            last_step: last.map_or_else(String::new, |step| {
                let tool = step
                    .tool_calls
                    .first()
                    .map(|call| call.name.as_str())
                    .unwrap_or("");
                format!("{} {}", step.step_type, tool).trim().to_string()
            }),
            stream_running: stream.is_some_and(|stream| stream.is_running),
            active_step_type: stream
                .map(|stream| stream.active_step_type.clone())
                .unwrap_or_default(),
            background_tasks: stream.map_or(0, |stream| stream.background_tasks.len()),
        });
    }
    out
}

/// Còn sự kiện `health_check` chưa ack của parent này không (tránh chồng sự kiện khi PM bận/chưa dậy).
fn has_unacked_health_check(parent: &str) -> bool {
    let cursor = store::pm_event_cursor(parent);
    store::pm_events_after(parent, cursor, usize::MAX)
        .iter()
        .any(|event| event.kind == KIND)
}

/// Một nhịp: ghi `health_check` cho mọi kế hoạch đang chạy có worker `running`. Trả danh sách (parent, seq).
pub(crate) fn run_once(
    state: &AppState,
    streams: &HashMap<String, ChatTurnStreamState>,
    interval_secs: i64,
    stall_after_secs: i64,
) -> Vec<(String, i64)> {
    let now = Utc::now();
    let mut written = Vec::new();
    for plan in store::active_pm_plans() {
        if !matches!(plan.status.as_str(), "executing" | "needs_fix") {
            continue;
        }
        let parent = plan.parent_conversation_id.clone();
        if parent.is_empty() || has_unacked_health_check(&parent) {
            continue;
        }
        let tasks = snapshot_plan(&plan, streams, now);
        if tasks.is_empty() {
            continue;
        }
        let payload = build_payload(
            &plan.plan_id,
            &plan.status,
            &tasks,
            now,
            interval_secs,
            stall_after_secs,
        );
        let seq = events::append(state, &parent, &plan.plan_id, KIND, "", payload);
        if seq > 0 {
            written.push((parent, seq));
        }
    }
    written
}

/// Vòng nền: mỗi `health_interval` chạy [`run_once`] rồi đánh thức PM.
pub fn spawn_loop(state: AppState) {
    tokio::spawn(async move {
        let timing = knobs::get();
        let interval = timing.health_interval;
        let interval_secs = interval.as_secs() as i64;
        let stall_after_secs = timing.health_stall.as_secs() as i64;
        let mut ticker = time::interval(interval);
        ticker.set_missed_tick_behavior(MissedTickBehavior::Delay);
        // Nhịp đầu của `interval` chạy ngay lúc khởi động: bỏ để nhịp đầu tiên là sau đủ một chu kỳ.
        ticker.tick().await;
        loop {
            ticker.tick().await;
            let streams = state
                .active_streams
                .lock()
                .map(|streams| streams.clone())
                .unwrap_or_default();
            let st = state.clone();
            let written = tokio::task::spawn_blocking(move || {
                run_once(&st, &streams, interval_secs, stall_after_secs)
            })
            .await
            .unwrap_or_default();
            for (parent, seq) in written {
                tracing::info!(parent, seq, "Ghi nhịp kiểm tra sức khỏe task PM");
                wake::kick(&parent);
            }
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    fn health(id: &str, idle: i64) -> TaskHealth {
        TaskHealth {
            plan_task_id: id.into(),
            task_id: format!("dt-{id}"),
            title: format!("Việc {id}"),
            model: "agy:gemini-4-neon-high".into(),
            running_secs: idle + 60,
            idle_secs: idle,
            last_activity_at: None,
            step_count: 12,
            last_step: "PLANNER_RESPONSE run_command".into(),
            stream_running: true,
            active_step_type: "tool".into(),
            background_tasks: 0,
        }
    }

    #[test]
    fn payload_flags_only_tasks_idle_at_or_beyond_the_threshold() {
        let now = Utc::now();
        let tasks = [health("T1", 30), health("T2", 600), health("T3", 3600)];
        let payload = build_payload("plan-1", "executing", &tasks, now, 600, 600);
        assert_eq!(payload["runningCount"], 3);
        assert_eq!(payload["stalledTasks"], json!(["T2", "T3"]));
        assert_eq!(payload["tasks"][0]["stalled"], false);
        assert_eq!(payload["tasks"][1]["stalled"], true);
        assert_eq!(payload["tasks"][2]["idleSecs"], 3600);
        assert_eq!(payload["intervalSecs"], 600);
        assert_eq!(payload["stallAfterSecs"], 600);
        assert!(payload["hint"]
            .as_str()
            .unwrap()
            .contains("delegate_cancel"));
    }

    #[test]
    fn payload_without_stalled_tasks_tells_the_pm_to_continue() {
        let payload = build_payload(
            "plan-1",
            "executing",
            &[health("T1", 5)],
            Utc::now(),
            600,
            600,
        );
        assert_eq!(payload["stalledTasks"], json!([]));
        assert!(payload["hint"].as_str().unwrap().contains("Tiếp tục"));
    }

    #[test]
    fn idle_is_never_negative_and_missing_time_counts_as_zero() {
        let now = Utc::now();
        assert_eq!(secs_between(None, now), 0);
        assert_eq!(
            secs_between(Some(now + chrono::Duration::seconds(30)), now),
            0
        );
        assert_eq!(
            secs_between(Some(now - chrono::Duration::seconds(90)), now),
            90
        );
    }
}
