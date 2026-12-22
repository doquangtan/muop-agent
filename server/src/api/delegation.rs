use crate::chat::AppState;
use crate::delegation;
use crate::infra::store;
use crate::models::{
    DelegationCancelRequest, DelegationReplyRequest, DelegationSettings, DelegationStartRequest,
    PmModeSetRequest, PmPlanActionRequest, PmPlanSubmitRequest, PmPlanTaskOverrideRequest,
};
use axum::{
    extract::{Query, State},
    http::StatusCode,
    response::IntoResponse,
    Json,
};
use serde_json::json;
use std::collections::HashMap;
use std::time::{Duration, Instant};

fn status_code(code: u16) -> StatusCode {
    StatusCode::from_u16(code).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR)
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
            "models": items,
        })),
    )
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

/// `POST /api/delegation/reply`
pub async fn handle_reply(
    State(state): State<AppState>,
    Json(req): Json<DelegationReplyRequest>,
) -> impl IntoResponse {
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
    let root_id = if let Some(t) = store::delegated_task_by_child(parent_id) {
        t.root_conversation_id
    } else {
        crate::chat::thread::root_of(parent_id)
    };
    let settings = delegation::get_settings();
    let tasks: Vec<_> = store::delegated_tasks_by_root(&root_id)
        .into_iter()
        .map(delegation::row_to_dto)
        .collect();
    let used = tasks.len() as u32;
    let running = tasks
        .iter()
        .filter(|t| matches!(t.status.as_str(), "queued" | "running"))
        .count() as u32;
    (
        StatusCode::OK,
        Json(json!({
            "ok": true,
            "rootConversationId": root_id,
            "usedSubagents": used,
            "maxSubagents": settings.max_subagents,
            "remainingSubagents": settings.max_subagents.saturating_sub(used),
            "runningSubagents": running,
            "maxConcurrentTotal": settings.max_concurrent_total,
            "maxDepth": settings.max_depth,
            "tasks": tasks,
        })),
    )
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
    let root_id = if let Some(t) = store::delegated_task_by_child(parent_id) {
        t.root_conversation_id
    } else {
        crate::chat::thread::root_of(parent_id)
    };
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
