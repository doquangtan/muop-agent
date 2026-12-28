use crate::chat::AppState;
use crate::delegation::{self, events, knobs};
use crate::infra::store;
use crate::models::{
    DelegationCancelRequest, DelegationReplyRequest, DelegationSettings, DelegationStartRequest,
    PmModeSetRequest, PmPlanActionRequest, PmPlanDto, PmPlanEditRequest, PmPlanRevisionRequest,
    PmPlanSubmitRequest, PmPlanSubmitTask, PmPlanTaskNoteRequest, PmPlanTaskOverrideRequest,
};
use axum::{
    extract::{
        rejection::{JsonRejection, QueryRejection},
        Query, State,
    },
    http::StatusCode,
    response::IntoResponse,
    Json,
};
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::time::{Duration, Instant};

fn status_code(code: u16) -> StatusCode {
    StatusCode::from_u16(code).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR)
}

type ApiResponse = (StatusCode, Json<Value>);

fn api_error(code: u16, error: impl AsRef<str>) -> ApiResponse {
    (
        status_code(code),
        Json(json!({ "ok": false, "error": error.as_ref() })),
    )
}

fn json_error(_: JsonRejection) -> ApiResponse {
    api_error(
        400,
        "Nội dung JSON không hợp lệ hoặc thiếu trường bắt buộc.",
    )
}

fn plan_response(result: Result<PmPlanDto, (u16, String)>) -> ApiResponse {
    match result {
        Ok(plan) => (StatusCode::OK, Json(json!({ "ok": true, "plan": plan }))),
        Err((code, error)) => api_error(code, error),
    }
}

fn delegation_root(parent_id: &str) -> String {
    store::delegated_task_by_child(parent_id)
        .map(|task| task.root_conversation_id)
        .unwrap_or_else(|| crate::chat::thread::root_of(parent_id))
}

/// `GET /api/delegation/settings`
pub async fn handle_get_settings() -> impl IntoResponse {
    let settings = delegation::get_settings();
    (
        StatusCode::OK,
        Json(json!({ "ok": true, "settings": settings })),
    )
}

/// `PUT /api/delegation/settings`
pub async fn handle_set_settings(Json(settings): Json<DelegationSettings>) -> impl IntoResponse {
    match delegation::save_settings(settings) {
        Ok(saved) => (
            StatusCode::OK,
            Json(json!({ "ok": true, "settings": saved })),
        ),
        Err(error) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "ok": false, "error": error })),
        ),
    }
}

/// `GET /api/delegation/models` — bảng model priority kèm trạng thái bận/quota hiện tại.
pub async fn handle_list_models() -> impl IntoResponse {
    let settings = delegation::get_settings();
    let running = delegation::running_by_model_map(&settings);
    let quota = delegation::current_quota_pct_map();
    let items: Vec<_> = settings
        .models
        .iter()
        .enumerate()
        .map(|(idx, rule)| {
            let run_count = running.get(&rule.model).copied().unwrap_or(0);
            let q_pct = quota.get(&rule.model).copied();
            json!({
                "priority": idx + 1,
                "model": rule.model,
                "accountId": crate::chat::provider::split_account(&rule.model).1,
                "enabled": rule.enabled,
                "roleHint": rule.role_hint,
                "maxConcurrent": rule.max_concurrent,
                "runningCount": run_count,
                "skipWhenQuotaBelowPct": rule.skip_when_quota_below_pct,
                "quotaPct": q_pct,
            })
        })
        .collect();
    (
        StatusCode::OK,
        Json(json!({
            "ok": true,
            "enabled": settings.enabled,
            "maxDepth": settings.max_depth,
            "maxSubagents": settings.max_subagents,
            "maxConcurrentTotal": settings.max_concurrent_total,
            "autoFallbackOnError": settings.auto_fallback_on_error,
            "coordinatorQuotaCeilingPct": settings.coordinator_quota_ceiling_pct,
            "models": items,
        })),
    )
}

/// `GET /api/delegation/quota?conversationId=...` — quota 5h/tuần từng CLI, task đang chạy và model khả dụng.
/// Chỉ đọc quota đã lưu (DB), không gọi CLI.
pub async fn handle_quota_get(Query(q): Query<HashMap<String, String>>) -> impl IntoResponse {
    let cid = q
        .get("conversationId")
        .or_else(|| q.get("id"))
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    let report = tokio::task::spawn_blocking(move || delegation::quota_guard::report_for(&cid))
        .await
        .unwrap_or_else(|_| json!({ "ok": false, "error": "Không đọc được quota" }));
    (StatusCode::OK, Json(report))
}

/// `GET /api/delegation/pm-mode?conversationId=...`
pub async fn handle_pm_mode_get(Query(q): Query<HashMap<String, String>>) -> impl IntoResponse {
    let cid = q
        .get("conversationId")
        .or_else(|| q.get("id"))
        .map(String::as_str)
        .unwrap_or("");
    let status = delegation::pm_mode_status(cid);
    (
        StatusCode::OK,
        Json(json!({ "ok": true, "status": status })),
    )
}

/// `PUT /api/delegation/pm-mode` `{ conversationId, enabled }`
pub async fn handle_pm_mode_set(Json(req): Json<PmModeSetRequest>) -> impl IntoResponse {
    let cid = req.conversation_id.trim();
    if cid.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({ "ok": false, "error": "Thiếu conversationId" })),
        );
    }
    let root_id = crate::chat::thread::root_of(cid);
    if !store::set_pm_mode_enabled(&root_id, req.enabled) {
        return (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "ok": false, "error": "Không lưu được trạng thái PM Mode" })),
        );
    }
    let status = delegation::pm_mode_status(cid);
    (
        StatusCode::OK,
        Json(json!({ "ok": true, "status": status })),
    )
}

/// `POST /api/delegation/start`
pub async fn handle_start(
    State(state): State<AppState>,
    Json(req): Json<DelegationStartRequest>,
) -> impl IntoResponse {
    match delegation::start_task(state, req).await {
        Ok((task, remaining)) => (
            StatusCode::OK,
            Json(json!({
                "ok": true,
                "task": task,
                "taskId": task.task_id,
                "childConversationId": task.child_conversation_id,
                "assignedModel": task.assigned_model,
                "depth": task.depth,
                "remainingSubagents": remaining,
                "status": task.status,
            })),
        ),
        Err((code, error)) => (
            status_code(code),
            Json(json!({ "ok": false, "error": error })),
        ),
    }
}

/// `POST /api/delegation/reply` `{ taskId, prompt, model? }`
pub async fn handle_reply(
    State(state): State<AppState>,
    req: Result<Json<DelegationReplyRequest>, JsonRejection>,
) -> impl IntoResponse {
    let req = match req {
        Ok(Json(req)) => req,
        Err(err) => return json_error(err),
    };
    match delegation::reply_task(state, req).await {
        Ok(task) => (
            StatusCode::OK,
            Json(json!({ "ok": true, "task": task, "status": task.status })),
        ),
        Err((code, error)) => (
            status_code(code),
            Json(json!({ "ok": false, "error": error })),
        ),
    }
}

/// `GET /api/delegation/status?taskId=...`
pub async fn handle_status(Query(q): Query<HashMap<String, String>>) -> impl IntoResponse {
    let task_id = q
        .get("taskId")
        .or_else(|| q.get("id"))
        .map(String::as_str)
        .unwrap_or("")
        .trim();
    if task_id.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({ "ok": false, "error": "Thiếu taskId" })),
        );
    }
    match store::delegated_task_by_id(task_id) {
        Some(row) => {
            let task = delegation::row_to_dto(row);
            (StatusCode::OK, Json(json!({ "ok": true, "task": task })))
        }
        None => (
            StatusCode::NOT_FOUND,
            Json(json!({ "ok": false, "error": format!("Không tìm thấy task {task_id}") })),
        ),
    }
}

/// `GET /api/delegation/wait?taskId=...&timeoutSecs=20` — chờ tối đa 25s mỗi chặng để tránh timeout HTTP.
pub async fn handle_wait(Query(q): Query<HashMap<String, String>>) -> impl IntoResponse {
    let task_id = q
        .get("taskId")
        .or_else(|| q.get("id"))
        .map(String::as_str)
        .unwrap_or("")
        .trim()
        .to_string();
    if task_id.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({ "ok": false, "error": "Thiếu taskId" })),
        );
    }
    let timeout_secs = q
        .get("timeoutSecs")
        .and_then(|v| v.parse::<u64>().ok())
        .unwrap_or(22)
        .clamp(1, 25);
    let deadline = Instant::now() + Duration::from_secs(timeout_secs);
    loop {
        match store::delegated_task_by_id(&task_id) {
            None => {
                return (
                    StatusCode::NOT_FOUND,
                    Json(json!({ "ok": false, "error": format!("Không tìm thấy task {task_id}") })),
                );
            }
            Some(row) => {
                let running = matches!(row.status.as_str(), "queued" | "running");
                if !running || Instant::now() >= deadline {
                    let task = delegation::row_to_dto(row);
                    return (
                        StatusCode::OK,
                        Json(json!({
                            "ok": true,
                            "stillRunning": running,
                            "task": task,
                        })),
                    );
                }
            }
        }
        tokio::time::sleep(Duration::from_millis(500)).await;
    }
}

/// `GET /api/delegation/list?parentId=...`
pub async fn handle_list(Query(q): Query<HashMap<String, String>>) -> impl IntoResponse {
    let parent_id = q
        .get("parentId")
        .or_else(|| q.get("rootId"))
        .or_else(|| q.get("id"))
        .map(String::as_str)
        .unwrap_or("")
        .trim();
    if parent_id.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({ "ok": false, "error": "Thiếu parentId" })),
        );
    }
    let root_id = delegation_root(parent_id);
    let settings = delegation::get_settings();
    let tasks: Vec<_> = store::delegated_tasks_by_root(&root_id)
        .into_iter()
        .map(delegation::row_to_dto)
        .collect();
    let created = tasks.len() as u32;
    let running = tasks
        .iter()
        .filter(|t| matches!(t.status.as_str(), "queued" | "running"))
        .count() as u32;
    // Slot đang giữ = task đang chạy; task xong/lỗi/hủy trả slot
    let used = running;
    (
        StatusCode::OK,
        Json(json!({
            "ok": true,
            "rootConversationId": root_id,
            "usedSubagents": used,
            "createdSubagents": created,
            "maxSubagents": settings.max_subagents,
            "remainingSubagents": settings.max_subagents.saturating_sub(used),
            "runningSubagents": running,
            "maxConcurrentTotal": settings.max_concurrent_total,
            "maxDepth": settings.max_depth,
            "tasks": tasks,
        })),
    )
}

/// `GET /api/subagent/detail?taskId=... | childId=... | (parentId=...&laneId=...) | (planId=...&planTaskId=...)`
/// Trả về thông tin đầy đủ nhất của một sub-agent: prompt gốc không cắt, tổng token, model + mức suy nghĩ,
/// live text/thinking hiện tại từ `active_streams`, danh sách bước đầy đủ, file changes có diff và ngữ cảnh PM.
pub async fn handle_subagent_detail(
    State(state): State<AppState>,
    Query(q): Query<HashMap<String, String>>,
) -> ApiResponse {
    let get = |k: &str| q.get(k).map(|s| s.trim().to_string()).unwrap_or_default();
    let task_id = get("taskId");
    let child_id = get("childId");
    let parent_id = get("parentId");
    let lane_id = get("laneId");
    let plan_id = get("planId");
    let plan_task_id = get("planTaskId");

    let has_lookup = !task_id.is_empty()
        || !child_id.is_empty()
        || (!parent_id.is_empty() && !lane_id.is_empty())
        || (!plan_id.is_empty() && !plan_task_id.is_empty());
    if !has_lookup {
        return api_error(
            400,
            "Thiếu tham số tra cứu sub-agent (taskId, childId, parentId+laneId hoặc planId+planTaskId).",
        );
    }

    let streams = state
        .active_streams
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();
    let result = tokio::task::spawn_blocking(move || {
        delegation::lanes::build_subagent_detail(
            &task_id,
            &child_id,
            &parent_id,
            &lane_id,
            &plan_id,
            &plan_task_id,
            &streams,
        )
    })
    .await;

    match result {
        Ok(Some(detail)) => (
            StatusCode::OK,
            Json(json!({ "ok": true, "detail": detail })),
        ),
        Ok(None) => api_error(404, "Không tìm thấy thông tin chi tiết sub-agent."),
        Err(_) => api_error(500, "Lỗi khi đọc chi tiết sub-agent."),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PmEventsQuery {
    parent_id: String,
    #[serde(default)]
    after_seq: i64,
    #[serde(default)]
    timeout_secs: u64,
    /// Chỉ đọc lịch sử: không ack, không đánh dấu waiter, không tính idle (dùng cho UI/script đối soát).
    #[serde(default)]
    peek: bool,
}

/// Số sự kiện tối đa một lần `peek` (khớp ngưỡng dọn của nhật ký đã ack).
const PEEK_LIMIT: usize = 500;

struct EventWaiter(String);

impl EventWaiter {
    fn new(parent: String) -> Self {
        events::waiter_touch(&parent);
        Self(parent)
    }
}

impl Drop for EventWaiter {
    fn drop(&mut self) {
        events::waiter_touch(&self.0);
    }
}

/// `GET /api/delegation/events?parentId=...&afterSeq=0&timeoutSecs=0`
pub async fn handle_events(query: Result<Query<PmEventsQuery>, QueryRejection>) -> ApiResponse {
    handle_events_with_knobs(query, knobs::get()).await
}

async fn handle_events_with_knobs(
    query: Result<Query<PmEventsQuery>, QueryRejection>,
    timing: &knobs::PmKnobs,
) -> ApiResponse {
    let Ok(Query(query)) = query else {
        return api_error(400, "Thiếu parentId hoặc tham số sự kiện không hợp lệ.");
    };
    let parent_id = query.parent_id.trim().to_string();
    if parent_id.is_empty() {
        return api_error(400, "Thiếu parentId");
    }
    if query.after_seq < 0 || query.timeout_secs > knobs::EVENT_MAX_TIMEOUT_SECS {
        return api_error(400, "afterSeq phải từ 0 và timeoutSecs phải từ 0 đến 25.");
    }
    let timeout_secs = query.timeout_secs.min(timing.event_max_timeout_secs);

    let Ok((root, parent)) = tokio::task::spawn_blocking(move || {
        let root = delegation_root(&parent_id);
        // Kế hoạch ghi sự kiện bằng ID conversation đã nộp kế hoạch, kể cả thành viên của root.
        let parent = store::latest_pm_plan_for_root(&root)
            .map(|plan| plan.parent_conversation_id)
            .unwrap_or_else(|| root.clone());
        (root, parent)
    })
    .await
    else {
        return api_error(500, "Không xác định được conversation của kế hoạch PM.");
    };
    if query.peek {
        let after_seq = query.after_seq;
        let parent_for_read = parent.clone();
        let Ok(batch) = tokio::task::spawn_blocking(move || {
            store::pm_events_after(&parent_for_read, after_seq, PEEK_LIMIT)
        })
        .await
        else {
            return api_error(500, "Không đọc được nhật ký sự kiện PM.");
        };
        let Ok((running, pending_decisions, tasks)) = tokio::task::spawn_blocking(move || {
            let plan = store::latest_pm_plan_for_root(&root);
            pm_progress(plan.as_ref())
        })
        .await
        else {
            return api_error(500, "Không đọc được tiến độ kế hoạch PM.");
        };
        let next_seq = batch.last().map_or(after_seq, |event| event.seq);
        return (
            StatusCode::OK,
            Json(json!({
                "ok": true,
                "events": batch,
                "nextSeq": next_seq,
                "idle": false,
                "idlePolls": 0,
                "suggestion": "",
                "running": running,
                "pendingDecisions": pending_decisions,
                "tasks": tasks,
            })),
        );
    }
    let waiter = EventWaiter::new(parent.clone());
    let Ok(Some((after_seq, mut batch))) = tokio::task::spawn_blocking(move || {
        if !store::pm_event_ack(&parent, query.after_seq) {
            return None;
        }
        let after_seq = store::pm_event_cursor(&parent).max(query.after_seq);
        Some((
            after_seq,
            store::pm_events_after(&parent, after_seq, usize::MAX),
        ))
    })
    .await
    else {
        return api_error(500, "Không xác nhận được sự kiện PM.");
    };
    if batch.is_empty() && timeout_secs > 0 {
        batch = events::wait_batch(&waiter.0, after_seq, Duration::from_secs(timeout_secs)).await;
    }
    let Ok((running, pending_decisions, tasks)) = tokio::task::spawn_blocking(move || {
        let plan = store::latest_pm_plan_for_root(&root);
        pm_progress(plan.as_ref())
    })
    .await
    else {
        return api_error(500, "Không đọc được tiến độ kế hoạch PM.");
    };
    let idle = batch.is_empty();
    let idle_polls = if idle {
        events::note_idle(&waiter.0)
    } else {
        events::reset_idle(&waiter.0);
        0
    };
    let suggestion = if idle_polls >= timing.idle_yield_polls {
        "yield"
    } else {
        ""
    };
    let next_seq = batch.last().map_or(after_seq, |event| event.seq);
    (
        StatusCode::OK,
        Json(json!({
            "ok": true,
            "events": batch,
            "nextSeq": next_seq,
            "idle": idle,
            "idlePolls": idle_polls,
            "suggestion": suggestion,
            "running": running,
            "pendingDecisions": pending_decisions,
            "tasks": tasks,
        })),
    )
}

fn pm_progress(plan: Option<&PmPlanDto>) -> (usize, Vec<Value>, Vec<Value>) {
    let Some(plan) = plan else {
        return (0, Vec::new(), Vec::new());
    };
    let running = plan
        .tasks
        .iter()
        .filter(|task| matches!(task.status.as_str(), "queued" | "running"))
        .count();
    let pending = plan
        .tasks
        .iter()
        .filter(|task| {
            matches!(plan.status.as_str(), "executing" | "needs_fix")
                && match task.status.as_str() {
                    "failed" | "interrupted" => true,
                    "cancelled" => task.failure_kind != "dependency_cancelled",
                    "blocked" => !task.failure_kind.is_empty(),
                    _ => false,
                }
        })
        .map(|task| {
            json!({
                "planTaskId": task.id, "taskId": task.task_id,
                "failureKind": task.failure_kind, "error": task.error,
            })
        })
        .collect();
    let tasks = plan
        .tasks
        .iter()
        .map(|task| {
            json!({
                "planTaskId": task.id, "taskId": task.task_id, "title": task.title,
                "status": task.status, "model": task.assigned_model,
            })
        })
        .collect();
    (running, pending, tasks)
}

/// `POST /api/delegation/cancel` `{ taskId }`
pub async fn handle_cancel(
    State(state): State<AppState>,
    Json(req): Json<DelegationCancelRequest>,
) -> impl IntoResponse {
    match delegation::cancel_task(&state, req) {
        Ok(task) => (
            StatusCode::OK,
            Json(json!({ "ok": true, "task": task, "status": task.status })),
        ),
        Err((code, error)) => (
            status_code(code),
            Json(json!({ "ok": false, "error": error })),
        ),
    }
}

/// `POST /api/delegation/plan` — nộp bản phân rã công việc chuẩn từ PM Mode.
pub async fn handle_plan_submit(
    State(state): State<AppState>,
    Json(req): Json<PmPlanSubmitRequest>,
) -> impl IntoResponse {
    match delegation::plan::submit_plan(&state, req) {
        Ok(plan) => (
            StatusCode::OK,
            Json(json!({
                "ok": true,
                "planId": plan.plan_id,
                "status": plan.status,
                "autoApproved": plan.auto_approved,
                "plan": plan,
            })),
        ),
        Err((code, error)) => (
            status_code(code),
            Json(json!({ "ok": false, "error": error })),
        ),
    }
}

/// `GET /api/delegation/plan?parentId=...` hoặc `?planId=...`
pub async fn handle_plan_get(Query(q): Query<HashMap<String, String>>) -> impl IntoResponse {
    if let Some(pid) = q.get("planId").map(|s| s.trim()).filter(|s| !s.is_empty()) {
        return match store::pm_plan_by_id(pid) {
            Some(plan) => (StatusCode::OK, Json(json!({ "ok": true, "plan": plan }))),
            None => (
                StatusCode::NOT_FOUND,
                Json(json!({ "ok": false, "error": format!("Không tìm thấy kế hoạch {pid}") })),
            ),
        };
    }
    let parent_id = q
        .get("parentId")
        .or_else(|| q.get("rootId"))
        .or_else(|| q.get("conversationId"))
        .map(String::as_str)
        .unwrap_or("")
        .trim();
    if parent_id.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({ "ok": false, "error": "Thiếu parentId hoặc planId" })),
        );
    }
    let root_id = delegation_root(parent_id);
    let latest = store::latest_pm_plan_for_root(&root_id);
    let plans = store::list_pm_plans_for_root(&root_id);
    (
        StatusCode::OK,
        Json(json!({ "ok": true, "plan": latest, "plans": plans })),
    )
}

/// `POST /api/delegation/plan/approve` `{ planId, enableAutoApprove? }`
pub async fn handle_plan_approve(
    State(state): State<AppState>,
    Json(req): Json<PmPlanActionRequest>,
) -> impl IntoResponse {
    match delegation::plan::approve_plan(state, &req.plan_id, req.enable_auto_approve).await {
        Ok(plan) => (
            StatusCode::OK,
            Json(json!({ "ok": true, "plan": plan, "status": plan.status })),
        ),
        Err((code, error)) => (
            status_code(code),
            Json(json!({ "ok": false, "error": error })),
        ),
    }
}

/// `POST /api/delegation/plan/reject` `{ planId, reason? }`
pub async fn handle_plan_reject(
    State(state): State<AppState>,
    Json(req): Json<PmPlanActionRequest>,
) -> impl IntoResponse {
    match delegation::plan::reject_plan(&state, &req.plan_id, &req.reason) {
        Ok(plan) => (
            StatusCode::OK,
            Json(json!({ "ok": true, "plan": plan, "status": plan.status })),
        ),
        Err((code, error)) => (
            status_code(code),
            Json(json!({ "ok": false, "error": error })),
        ),
    }
}

/// `POST /api/delegation/plan/cancel` `{ planId, reason? }` — hủy kế hoạch đang chạy
/// (`approved`/`executing`/`verifying`/`needs_fix`) và ngắt mọi worker con đang chạy.
pub async fn handle_plan_cancel(
    State(state): State<AppState>,
    Json(req): Json<PmPlanActionRequest>,
) -> impl IntoResponse {
    let reason = if req.reason.trim().is_empty() {
        "Người dùng đã hủy kế hoạch."
    } else {
        req.reason.as_str()
    };
    match delegation::plan::cancel_plan(&state, &req.plan_id, reason) {
        Ok(plan) => (
            StatusCode::OK,
            Json(json!({ "ok": true, "plan": plan, "status": plan.status })),
        ),
        Err((code, error)) => (
            status_code(code),
            Json(json!({ "ok": false, "error": error })),
        ),
    }
}

/// `PUT /api/delegation/plan/task-model` `{ planId, planTaskId, model }`
pub async fn handle_plan_task_model(
    State(state): State<AppState>,
    Json(req): Json<PmPlanTaskOverrideRequest>,
) -> impl IntoResponse {
    match delegation::plan::override_task_model(&state, &req.plan_id, &req.plan_task_id, &req.model)
    {
        Ok(plan) => (StatusCode::OK, Json(json!({ "ok": true, "plan": plan }))),
        Err((code, error)) => (
            status_code(code),
            Json(json!({ "ok": false, "error": error })),
        ),
    }
}

/// `POST /api/delegation/plan/task-note` `{ planId, planTaskId, note }` (note rỗng = xóa ghi chú)
pub async fn handle_plan_task_note(
    State(state): State<AppState>,
    Json(req): Json<PmPlanTaskNoteRequest>,
) -> impl IntoResponse {
    match delegation::plan::set_task_note(&state, &req.plan_id, &req.plan_task_id, &req.note) {
        Ok(plan) => (StatusCode::OK, Json(json!({ "ok": true, "plan": plan }))),
        Err((code, error)) => (
            status_code(code),
            Json(json!({ "ok": false, "error": error })),
        ),
    }
}

/// `POST /api/delegation/plan/request-revision` `{ planId, generalNote? }`
pub async fn handle_plan_request_revision(
    State(state): State<AppState>,
    Json(req): Json<PmPlanRevisionRequest>,
) -> impl IntoResponse {
    match delegation::plan::request_revision(&state, &req.plan_id, &req.general_note) {
        Ok(plan) => (StatusCode::OK, Json(json!({ "ok": true, "plan": plan }))),
        Err((code, error)) => (
            status_code(code),
            Json(json!({ "ok": false, "error": error })),
        ),
    }
}

/// `POST /api/delegation/plan/edit` — điều phối viên sửa kế hoạch đang chờ duyệt (nguyên tử).
pub async fn handle_plan_edit(
    State(state): State<AppState>,
    Json(req): Json<PmPlanEditRequest>,
) -> impl IntoResponse {
    match delegation::plan::edit_plan(&state, req) {
        Ok(plan) => (
            StatusCode::OK,
            Json(json!({ "ok": true, "plan": plan, "revision": plan.revision })),
        ),
        Err((code, error)) => (
            status_code(code),
            Json(json!({ "ok": false, "error": error })),
        ),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PmAddTaskRequest {
    plan_id: String,
    task: PmPlanSubmitTask,
    replaces: Option<String>,
}

pub(crate) fn pm_plan_task_input_schema() -> Value {
    json!({
        "type": "object",
        "properties": {
            "id": { "type": "string", "description": "ID ngắn duy nhất trong kế hoạch, ví dụ T1." },
            "title": { "type": "string" },
            "role": { "type": "string" },
            "preferredRoleHint": { "type": "string" },
            "model": { "type": "string", "minLength": 1, "description": "BẮT BUỘC: Model ID đầy đủ do điều phối viên tự chọn theo Priority và delegate_quota." },
            "scopeFiles": { "type": "array", "items": { "type": "string" } },
            "dependsOn": { "type": "array", "items": { "type": "string" } },
            "prompt": { "type": "string" },
            "acceptanceCriteria": { "type": "array", "items": { "type": "string" } },
            "estimatedComplexity": { "type": "string", "enum": ["small", "medium", "large"] }
        },
        "required": ["id", "title", "model", "prompt"]
    })
}

/// `POST /api/delegation/plan/add-task`
pub async fn handle_plan_add_task(
    State(state): State<AppState>,
    req: Result<Json<PmAddTaskRequest>, JsonRejection>,
) -> Result<ApiResponse, ApiResponse> {
    let Json(req) = req.map_err(json_error)?;
    if req.plan_id.trim().is_empty() {
        return Err(api_error(400, "Thiếu planId"));
    }
    Ok(plan_response(
        delegation::plan::add_task(&state, &req.plan_id, req.task, req.replaces.as_deref()).await,
    ))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PmEditTaskRequest {
    plan_id: String,
    task: crate::models::PmPlanTaskEdit,
}

/// `POST /api/delegation/plan/edit-task` `{ planId, task: { id, ...trường cần sửa } }`
pub async fn handle_plan_edit_task(
    State(state): State<AppState>,
    req: Result<Json<PmEditTaskRequest>, JsonRejection>,
) -> Result<ApiResponse, ApiResponse> {
    let Json(req) = req.map_err(json_error)?;
    if req.plan_id.trim().is_empty() || req.task.id.trim().is_empty() {
        return Err(api_error(400, "Thiếu planId hoặc task.id"));
    }
    Ok(plan_response(
        delegation::plan::edit_task(&state, &req.plan_id, req.task).await,
    ))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PmSkipTaskRequest {
    plan_id: String,
    plan_task_id: String,
    reason: String,
    unblock_dependents: bool,
}

/// `POST /api/delegation/task/skip`
pub async fn handle_task_skip(
    State(state): State<AppState>,
    req: Result<Json<PmSkipTaskRequest>, JsonRejection>,
) -> Result<ApiResponse, ApiResponse> {
    let Json(req) = req.map_err(json_error)?;
    if req.plan_id.trim().is_empty() || req.plan_task_id.trim().is_empty() {
        return Err(api_error(400, "Thiếu planId hoặc planTaskId"));
    }
    Ok(plan_response(
        delegation::plan::skip_task(
            &state,
            &req.plan_id,
            &req.plan_task_id,
            &req.reason,
            req.unblock_dependents,
        )
        .await,
    ))
}

/// `POST /api/delegation/coordinator/switch` `{ conversationId, model, reason?, clientMessageId? }`
/// Dừng điều phối viên PM hiện tại (không dừng worker con) và giao vai trò cho model mới.
pub async fn handle_coordinator_switch(
    State(state): State<AppState>,
    req: Result<Json<delegation::coordinator::SwitchRequest>, JsonRejection>,
) -> Result<ApiResponse, ApiResponse> {
    let Json(req) = req.map_err(json_error)?;
    if req.conversation_id.trim().is_empty() || req.model.trim().is_empty() {
        return Err(api_error(400, "Thiếu conversationId hoặc model"));
    }
    match delegation::coordinator::switch(&state, req).await {
        Ok(out) => Ok((
            StatusCode::OK,
            Json(json!({
                "ok": true,
                "conversationId": out.conversation_id,
                "model": out.model,
                "plan": out.plan,
                "stopped": out.stopped,
                "duplicate": out.duplicate,
            })),
        )),
        Err((code, error)) => Err(api_error(code, error)),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PmVerifyReportRequest {
    plan_id: String,
    verdict: String,
    notes: String,
    failed_tasks: Vec<String>,
}

/// `POST /api/delegation/plan/verify-report`
pub async fn handle_plan_verify_report(
    State(state): State<AppState>,
    req: Result<Json<PmVerifyReportRequest>, JsonRejection>,
) -> Result<ApiResponse, ApiResponse> {
    let Json(req) = req.map_err(json_error)?;
    if req.plan_id.trim().is_empty() {
        return Err(api_error(400, "Thiếu planId"));
    }
    if !matches!(req.verdict.trim(), "pass" | "fail") {
        return Err(api_error(400, "Kết quả kiểm chứng phải là pass hoặc fail."));
    }
    Ok(plan_response(delegation::plan::report_verification(
        &state,
        &req.plan_id,
        &req.verdict,
        &req.notes,
        &req.failed_tasks,
    )))
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{
        body::{to_bytes, Body},
        http::Request,
        Router,
    };
    use tower::Service;

    fn app() -> Router {
        let (_, io) = socketioxide::SocketIo::new_layer();
        io.ns("/", || {});
        crate::api::router().with_state(AppState::new(io))
    }

    async fn request(app: &mut Router, uri: &str, body: Option<Value>) -> (StatusCode, Value) {
        let req = Request::builder().uri(uri);
        let req = match body {
            Some(body) => req
                .method("POST")
                .header("content-type", "application/json")
                .body(Body::from(body.to_string()))
                .unwrap(),
            None => req.body(Body::empty()).unwrap(),
        };
        let res = app.call(req).await.unwrap();
        let status = res.status();
        let body = to_bytes(res.into_body(), 64 * 1024).await.unwrap();
        (status, serde_json::from_slice(&body).unwrap())
    }

    struct TestJournal(String);

    impl Drop for TestJournal {
        fn drop(&mut self) {
            let db = rusqlite::Connection::open(crate::infra::paths::db_path()).unwrap();
            db.busy_timeout(Duration::from_secs(2)).unwrap();
            db.execute(
                "DELETE FROM pm_events WHERE parent_conversation_id = ?1",
                [&self.0],
            )
            .unwrap();
            db.execute(
                "DELETE FROM pm_event_cursor WHERE parent_conversation_id = ?1",
                [&self.0],
            )
            .unwrap();
            db.execute(
                "DELETE FROM pm_plans WHERE parent_conversation_id = ?1",
                [&self.0],
            )
            .unwrap();
        }
    }

    #[tokio::test]
    async fn isolated_events_cap_the_wait_and_yield_at_the_configured_poll() {
        let timing = knobs::PmKnobs::read(|name| match name {
            "MUOP_ISOLATED" => Some("1".to_owned()),
            "MUOP_PM_IDLE_YIELD_POLLS" => Some("3".to_owned()),
            "MUOP_PM_EVENT_MAX_TIMEOUT_SECS" => Some("1".to_owned()),
            _ => None,
        });
        let journal = TestJournal(format!("test-pm-events-knobs-{}", uuid::Uuid::new_v4()));
        let query = |timeout_secs| {
            Ok(Query(PmEventsQuery {
                parent_id: journal.0.clone(),
                after_seq: 0,
                timeout_secs,
                peek: false,
            }))
        };
        let (status, _) = handle_events_with_knobs(query(26), &timing).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);

        for poll in 1..=3 {
            let started = Instant::now();
            let timeout_secs = if poll == 1 { 25 } else { 0 };
            let (status, Json(body)) = tokio::time::timeout(
                Duration::from_secs(5),
                handle_events_with_knobs(query(timeout_secs), &timing),
            )
            .await
            .expect("Thời gian chờ phải được hạ xuống một giây");
            assert_eq!(status, StatusCode::OK);
            assert_eq!(body["idle"], true);
            assert_eq!(body["idlePolls"], poll);
            assert_eq!(body["suggestion"], if poll == 3 { "yield" } else { "" });
            if poll == 1 {
                assert!(started.elapsed() >= Duration::from_secs(1));
            }
        }
    }

    #[tokio::test]
    async fn events_returns_backlog_acks_cursor_and_yields_after_twelve_idle_polls() {
        let journal = TestJournal(format!("test-pm-events-{}", uuid::Uuid::new_v4()));
        let parent = &journal.0;
        let first = store::pm_event_append(
            parent,
            "",
            "plan_approved",
            "",
            json!({ "autoApproved": true }),
        )
        .unwrap();
        let second = store::pm_event_append(
            parent,
            "",
            "task_started",
            "worker",
            json!({ "planTaskId": "T1" }),
        )
        .unwrap();
        let uri = format!("/api/delegation/events?parentId={parent}");
        let mut app = app();
        let (status, body) = tokio::time::timeout(
            Duration::from_secs(3),
            request(
                &mut app,
                &format!("{uri}&afterSeq={}&timeoutSecs=25", first.seq),
                None,
            ),
        )
        .await
        .expect("Sự kiện có sẵn phải trả về trước khi hết thời gian chờ");
        assert_eq!(status, StatusCode::OK);
        assert_eq!(body["events"], json!([second]));
        assert_eq!(body["nextSeq"], second.seq);
        assert_eq!(body["idle"], false);
        assert_eq!(body["idlePolls"], 0);
        assert_eq!(store::pm_event_cursor(parent), first.seq);
        assert!(events::waiter_seen_within(parent, Duration::from_secs(3)));

        for poll in 1..=13 {
            let after_seq = if poll == 1 { second.seq } else { 0 };
            let (status, body) =
                request(&mut app, &format!("{uri}&afterSeq={after_seq}"), None).await;
            assert_eq!(status, StatusCode::OK);
            assert_eq!(body["events"], json!([]));
            assert_eq!(body["nextSeq"], second.seq);
            assert_eq!(body["idle"], true);
            assert_eq!(body["idlePolls"], poll);
            assert_eq!(body["suggestion"], if poll >= 12 { "yield" } else { "" });
        }
        assert_eq!(store::pm_event_cursor(parent), second.seq);
        let third =
            store::pm_event_append(parent, "", "plan_closed", "", json!({"verdict": "pass"}))
                .unwrap();
        let (status, body) = request(&mut app, &uri, None).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(body["events"], json!([third]));
        assert_eq!(body["idle"], false);
        assert_eq!(body["idlePolls"], 0);
        assert_eq!(body["suggestion"], "");
        let (_, body) = request(&mut app, &format!("{uri}&afterSeq={}", third.seq), None).await;
        assert_eq!(body["idlePolls"], 1);
    }

    #[tokio::test]
    async fn events_peek_reads_acked_history_without_side_effects() {
        let journal = TestJournal(format!("test-pm-peek-{}", uuid::Uuid::new_v4()));
        let parent = &journal.0;
        let first =
            store::pm_event_append(parent, "", "task_started", "w", json!({"planTaskId": "T1"}))
                .unwrap();
        let second = store::pm_event_append(
            parent,
            "",
            "task_completed",
            "w",
            json!({"planTaskId": "T1"}),
        )
        .unwrap();
        let uri = format!("/api/delegation/events?parentId={parent}");
        let mut app = app();
        // Model đã nhận và ack mọi sự kiện.
        let (_, body) = request(&mut app, &format!("{uri}&afterSeq={}", second.seq), None).await;
        assert_eq!(body["idle"], true);
        assert_eq!(store::pm_event_cursor(parent), second.seq);
        let polls_before = body["idlePolls"].as_u64().unwrap();

        // Chỉ đọc: thấy lại toàn bộ lịch sử dù đã ack.
        std::thread::sleep(Duration::from_millis(3500));
        let (status, body) = request(&mut app, &format!("{uri}&peek=true"), None).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(body["events"], json!([first, second]));
        assert_eq!(body["nextSeq"], second.seq);
        // Không ack, không tính idle, không đánh dấu waiter (đường đánh thức không bị chặn).
        assert_eq!(store::pm_event_cursor(parent), second.seq);
        assert_eq!(body["idlePolls"], 0);
        assert_eq!(body["suggestion"], "");
        assert!(!events::waiter_seen_within(parent, Duration::from_secs(3)));
        let (_, body) = request(&mut app, &format!("{uri}&afterSeq={}", second.seq), None).await;
        assert_eq!(body["idlePolls"].as_u64().unwrap(), polls_before + 1);

        // afterSeq vẫn lọc ở chế độ peek và không ack.
        let (_, body) = request(
            &mut app,
            &format!("{uri}&peek=true&afterSeq={}", first.seq),
            None,
        )
        .await;
        assert_eq!(body["events"], json!([second]));
    }

    #[tokio::test]
    async fn events_reads_plan_journal_from_root_and_returns_updated_progress() {
        let journal = TestJournal(format!("test-pm-parent-{}", uuid::Uuid::new_v4()));
        let root = format!("root-{}", journal.0);
        let now = chrono::Utc::now().to_rfc3339();
        let plan: PmPlanDto = serde_json::from_value(json!({
            "planId": format!("plan-{}", journal.0),
            "rootConversationId": root,
            "parentConversationId": journal.0,
            "projectPath": "",
            "goal": "Sửa và kiểm chứng",
            "status": "executing",
            "tasks": [{
                "id": "T1", "taskId": "", "title": "Task bị lỗi", "role": "backend",
                "assignedModel": "claude-cli:sonnet", "prompt": "Thực hiện", "status": "failed",
                "failureKind": "worker_failed", "error": "Worker gặp lỗi"
            }],
            "createdAt": now,
            "updatedAt": now
        }))
        .unwrap();
        assert!(store::upsert_pm_plan(&plan, None, &[]));
        let event = store::pm_event_append(
            &journal.0,
            &plan.plan_id,
            "task_failed",
            "",
            json!({"planTaskId": "T1"}),
        )
        .unwrap();
        let mut app = app();
        let uri = format!("/api/delegation/events?parentId={root}");
        let (status, body) = request(&mut app, &uri, None).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(body["events"], json!([event]));
        assert_eq!(
            body["pendingDecisions"],
            json!([{
                "planTaskId": "T1", "taskId": "", "failureKind": "worker_failed", "error": "Worker gặp lỗi"
            }])
        );
        assert_eq!(
            body["tasks"],
            json!([{
                "planTaskId": "T1", "taskId": "", "title": "Task bị lỗi", "status": "failed",
                "model": "claude-cli:sonnet"
            }])
        );

        let (status, body) = request(&mut app, "/api/delegation/task/skip", Some(json!({
            "planId": plan.plan_id, "planTaskId": "T1", "reason": "Task tùy chọn", "unblockDependents": true
        }))).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(body["plan"]["status"], "verifying");
        let (status, body) = request(&mut app, "/api/delegation/plan/verify-report", Some(json!({
            "planId": plan.plan_id, "verdict": "pass", "notes": "Kiểm tra đã đạt", "failedTasks": []
        }))).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(body["plan"]["status"], "completed");

        let (status, body) =
            request(&mut app, &format!("{uri}&afterSeq={}", event.seq), None).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(store::pm_event_cursor(&journal.0), event.seq);
        let kinds: Vec<_> = body["events"]
            .as_array()
            .unwrap()
            .iter()
            .map(|event| event["kind"].as_str().unwrap())
            .collect();
        assert_eq!(kinds, ["task_skipped", "verify_requested", "plan_closed"]);
        assert_eq!(body["pendingDecisions"], json!([]));
        assert_eq!(body["tasks"][0]["status"], "skipped");
    }

    #[tokio::test]
    async fn rejects_missing_required_event_and_mutation_fields_in_vietnamese() {
        let mut app = app();
        for (uri, body) in [
            ("/api/delegation/events", None),
            ("/api/delegation/events?parentId=test&afterSeq=-1", None),
            ("/api/delegation/events?parentId=test&timeoutSecs=26", None),
            (
                "/api/delegation/plan/add-task",
                Some(json!({"planId": "plan"})),
            ),
            (
                "/api/delegation/plan/edit-task",
                Some(json!({"planId": "plan", "task": {"id": " "}})),
            ),
            (
                "/api/delegation/task/skip",
                Some(json!({"planId": "plan", "planTaskId": "T1", "reason": ""})),
            ),
            (
                "/api/delegation/plan/verify-report",
                Some(json!({"planId": "plan", "verdict": "pass", "notes": ""})),
            ),
            (
                "/api/delegation/plan/verify-report",
                Some(
                    json!({"planId": "plan", "verdict": "unknown", "notes": "", "failedTasks": []}),
                ),
            ),
            (
                "/api/delegation/reply",
                Some(json!({"taskId": "task", "model": "claude-cli:sonnet"})),
            ),
        ] {
            let (status, body) = request(&mut app, uri, body).await;
            assert_eq!(status, StatusCode::BAD_REQUEST, "{uri}: {body}");
            assert_eq!(body["ok"], false);
            let error = body["error"].as_str().unwrap();
            assert!(
                error.contains("Thiếu") || error.contains("thiếu") || error.contains("phải"),
                "{uri}: {error}"
            );
        }
    }

    #[tokio::test]
    async fn coordinator_switch_rejects_missing_fields_and_conversations_without_plan() {
        let mut app = app();
        let uri = "/api/delegation/coordinator/switch";
        for body in [
            json!({"conversationId": "", "model": "agy:x"}),
            json!({"conversationId": "c", "model": " "}),
            json!({"conversationId": "c"}),
        ] {
            let (status, body) = request(&mut app, uri, Some(body)).await;
            assert_eq!(status, StatusCode::BAD_REQUEST, "{body}");
            assert_eq!(body["ok"], false);
        }
        let cid = format!("no-plan-{}", uuid::Uuid::new_v4());
        let (status, body) = request(
            &mut app,
            uri,
            Some(json!({"conversationId": cid, "model": "agy:x"})),
        )
        .await;
        assert_eq!(status, StatusCode::CONFLICT, "{body}");
        assert!(body["error"].as_str().unwrap().contains("kế hoạch PM"));

        // Có kế hoạch nhưng model không có trong danh sách: 400
        let root = format!("sw-root-{}", uuid::Uuid::new_v4());
        let now = chrono::Utc::now().to_rfc3339();
        let plan: PmPlanDto = serde_json::from_value(json!({
            "planId": format!("sw-plan-{root}"), "rootConversationId": root,
            "parentConversationId": root, "projectPath": "", "goal": "g", "status": "executing",
            "tasks": [{"id": "T1", "title": "t", "role": "backend", "prompt": "p", "status": "running"}],
            "createdAt": now, "updatedAt": now
        }))
        .unwrap();
        assert!(store::upsert_pm_plan(&plan, None, &[]));
        let (status, body) = request(
            &mut app,
            uri,
            Some(json!({"conversationId": root, "model": "agy:khong-ton-tai"})),
        )
        .await;
        let _ = store::delete_pm_data_for_root(&root, &[]);
        assert_eq!(status, StatusCode::BAD_REQUEST, "{body}");
        assert!(body["error"].as_str().unwrap().contains("danh sách model"));
    }

    #[tokio::test]
    async fn subagent_detail_returns_pm_plan_task_with_model_effort_and_full_prompt() {
        let journal = TestJournal(format!("test-subagent-detail-{}", uuid::Uuid::new_v4()));
        let root = format!("root-{}", journal.0);
        let now = chrono::Utc::now().to_rfc3339();
        let long_prompt = "Chi tiết yêu cầu rất dài cho sub-agent. ".repeat(30);
        let plan: PmPlanDto = serde_json::from_value(json!({
            "planId": format!("plan-{}", journal.0),
            "rootConversationId": root,
            "parentConversationId": journal.0,
            "projectPath": "/work/muop-agent",
            "goal": "Thống nhất UI sub-agent",
            "status": "pending_approval",
            "tasks": [{
                "id": "T1",
                "title": "Dựng endpoint chi tiết",
                "role": "backend",
                "assignedModel": "codex:gpt-6.2-sol-high",
                "prompt": long_prompt,
                "scopeFiles": ["server/src/api/delegation.rs"],
                "acceptanceCriteria": ["cargo test sạch"],
                "wave": 0,
                "status": "planned"
            }],
            "createdAt": now,
            "updatedAt": now
        }))
        .unwrap();
        assert!(store::upsert_pm_plan(&plan, None, &[]));

        let mut app = app();
        let (status, body) = request(&mut app, "/api/subagent/detail", None).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert_eq!(body["ok"], false);

        let uri = format!("/api/subagent/detail?planId={}&planTaskId=T1", plan.plan_id);
        let (status, body) = request(&mut app, &uri, None).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        assert_eq!(body["ok"], true);
        let detail = &body["detail"];
        assert_eq!(detail["name"], "T1 · Dựng endpoint chi tiết");
        assert_eq!(detail["assignedModel"], "codex:gpt-6.2-sol-high");
        assert_eq!(detail["reasoningEffort"], "high");
        assert_eq!(detail["provider"], "codex-cli");
        assert_eq!(detail["prompt"], long_prompt);
        assert_eq!(detail["pmContext"]["planTaskId"], "T1");
        assert_eq!(
            detail["pmContext"]["scopeFiles"],
            json!(["server/src/api/delegation.rs"])
        );
    }
}
