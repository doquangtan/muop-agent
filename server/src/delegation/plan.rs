//! Quản lý khung phân rã công việc của PM Mode (`PmPlanDto`):
//! - Kiểm tra schema chặt chẽ: ID duy nhất, `dependsOn` hợp lệ, không có chu trình DAG,
//!   nằm trong hạn mức `maxSubagents` còn lại của cây.
//! - Tính tầng thực thi (`wave`) theo thứ tự topological của `dependsOn`.
//! - Tự gán model dự kiến theo bảng Priority (hiển thị ngay trên UI map để người dùng duyệt/đổi).
//! - Hỗ trợ duyệt thủ công (`approve_plan`), từ chối (`reject_plan`), đổi model từng task
//!   (`override_task_model`), và tự duyệt (`auto_approve_plan`).
//! - Tự chạy theo từng wave song song tôn trọng `max_concurrent_total` và khi toàn bộ task xong
//!   thì tự gửi lượt yêu cầu PM kiểm chứng & tổng hợp kết quả.

use super::{
    current_quota_pct_map, get_settings, row_to_dto, running_by_model_map, selector, start_task,
};
use crate::chat::{self, AppState};
use crate::infra::store;
use crate::models::{
    ChatSendRequest, DelegationSettings, DelegationStartRequest, PmPlanDto, PmPlanSubmitRequest,
    PmPlanTaskDto,
};
use chrono::Utc;
use serde_json::json;
use std::collections::{HashMap, HashSet};
use uuid::Uuid;

fn priority_rank_of(settings: &DelegationSettings, model: &str) -> Option<u32> {
    settings
        .models
        .iter()
        .position(|r| r.model == model)
        .map(|i| (i + 1) as u32)
}

/// Kiểm tra DAG và tính tầng thực thi `wave` (0 = không phụ thuộc, chạy ngay đợt đầu).
pub fn compute_waves(tasks: &[PmPlanTaskDto]) -> Result<Vec<usize>, String> {
    let id_to_idx: HashMap<&str, usize> = tasks
        .iter()
        .enumerate()
        .map(|(i, t)| (t.id.as_str(), i))
        .collect();
    if id_to_idx.len() != tasks.len() {
        return Err("Danh sách task có ID bị trùng lặp.".to_string());
    }
    for t in tasks {
        for dep in &t.depends_on {
            if !id_to_idx.contains_key(dep.as_str()) {
                return Err(format!(
                    "Task '{}' phụ thuộc vào '{}' không tồn tại trong kế hoạch.",
                    t.id, dep
                ));
            }
            if dep == &t.id {
                return Err(format!(
                    "Task '{}' không thể tự phụ thuộc vào chính nó.",
                    t.id
                ));
            }
        }
    }

    // 0 = chưa thăm, 1 = đang thăm (cycle), 2 = đã xong
    let mut state = vec![0u8; tasks.len()];
    let mut wave = vec![0usize; tasks.len()];

    fn dfs(
        u: usize,
        tasks: &[PmPlanTaskDto],
        id_to_idx: &HashMap<&str, usize>,
        state: &mut [u8],
        wave: &mut [usize],
    ) -> Result<usize, String> {
        if state[u] == 1 {
            return Err(format!(
                "Phát hiện vòng phụ thuộc (cycle) tại task '{}'.",
                tasks[u].id
            ));
        }
        if state[u] == 2 {
            return Ok(wave[u]);
        }
        state[u] = 1;
        let mut max_dep = None;
        for dep in &tasks[u].depends_on {
            let v = id_to_idx[dep.as_str()];
            let dv = dfs(v, tasks, id_to_idx, state, wave)?;
            max_dep = Some(max_dep.map_or(dv, |m: usize| m.max(dv)));
        }
        let w = max_dep.map_or(0, |m| m + 1);
        wave[u] = w;
        state[u] = 2;
        Ok(w)
    }

    for i in 0..tasks.len() {
        dfs(i, tasks, &id_to_idx, &mut state, &mut wave)?;
    }
    Ok(wave)
}

pub fn emit_plan_update(state: &AppState, plan: &PmPlanDto) {
    let _ = state.io.emit(
        "pm:plan:update",
        &json!({
            "rootConversationId": plan.root_conversation_id,
            "plan": plan,
        }),
    );
}

fn build_task_prompt(plan: &PmPlanDto, task: &PmPlanTaskDto) -> String {
    let files = if task.scope_files.is_empty() {
        "- (không giới hạn cụ thể)".to_string()
    } else {
        task.scope_files
            .iter()
            .map(|f| format!("- `{f}`"))
            .collect::<Vec<_>>()
            .join("\n")
    };
    let criteria = if task.acceptance_criteria.is_empty() {
        "- Hoàn thành đúng yêu cầu và không gây lỗi.".to_string()
    } else {
        task.acceptance_criteria
            .iter()
            .map(|c| format!("- {c}"))
            .collect::<Vec<_>>()
            .join("\n")
    };
    format!(
        "## Mục tiêu chung\n{}\n\n\
## Task {} — {} (role: {})\n{}\n\n\
## Phạm vi file được phép sửa\n{files}\n\n\
## Tiêu chí nghiệm thu\n{criteria}\n\n\
Chỉ sửa trong phạm vi file trên. Khi xong báo cáo ngắn gọn file đã tạo/sửa và kết quả kiểm tra.",
        plan.goal, task.id, task.title, task.role, task.prompt
    )
}

pub fn submit_plan(state: &AppState, req: PmPlanSubmitRequest) -> Result<PmPlanDto, (u16, String)> {
    let settings = get_settings();
    if !settings.enabled {
        return Err((400, selector::SelectionError::Disabled.message()));
    }
    let raw_parent = req.parent_conversation_id.trim();
    if super::is_placeholder_conv_id(raw_parent) {
        return Err((
            400,
            format!("parentConversationId không hợp lệ ('{raw_parent}'). Hãy dùng ID cuộc hội thoại thật."),
        ));
    }
    let goal = req.goal.trim().to_string();
    if goal.is_empty() {
        return Err((400, "Thiếu mục tiêu chung (goal)".to_string()));
    }
    if req.tasks.is_empty() {
        return Err((400, "Kế hoạch phải có ít nhất 1 task con.".to_string()));
    }

    let root_id = if let Some(t) = store::delegated_task_by_child(raw_parent) {
        t.root_conversation_id
    } else {
        chat::thread::root_of(raw_parent)
    };
    let used = store::count_delegated_by_root(&root_id);
    let remaining = settings.max_subagents.saturating_sub(used);
    if (req.tasks.len() as u32) > remaining {
        return Err((
            409,
            format!(
                "Kế hoạch yêu cầu {} task nhưng chỉ còn {remaining} slot sub-agent (đã dùng {used}/{}). Hãy gộp task nhỏ lại hoặc tăng maxSubagents trong Cài đặt.",
                req.tasks.len(),
                settings.max_subagents
            ),
        ));
    }

    let project_path = if !req.project_path.trim().is_empty() {
        req.project_path.trim().to_string()
    } else {
        crate::scanner::get_single_session_raw_no_redirect(raw_parent, &HashMap::new())
            .map(|s| s.project_path)
            .unwrap_or_default()
    };

    let running_map = running_by_model_map(&settings);
    let quota_map = current_quota_pct_map();
    let mut tasks = Vec::with_capacity(req.tasks.len());
    for (idx, t) in req.tasks.into_iter().enumerate() {
        let id = if t.id.trim().is_empty() {
            format!("T{}", idx + 1)
        } else {
            t.id.trim().to_string()
        };
        let title = t.title.trim().to_string();
        let prompt = t.prompt.trim().to_string();
        if title.is_empty() || prompt.is_empty() {
            return Err((
                400,
                format!("Task '{id}' thiếu title hoặc prompt chi tiết."),
            ));
        }
        let role = if t.role.trim().is_empty() {
            "worker".to_string()
        } else {
            t.role.trim().to_string()
        };
        let hint = if !t.preferred_role_hint.trim().is_empty() {
            t.preferred_role_hint.trim().to_string()
        } else {
            role.clone()
        };
        let sel_ctx = selector::SelectionContext {
            running_by_model: running_map.clone(),
            quota_pct_by_model: quota_map.clone(),
            attempted: HashSet::new(),
            requested_model: t.model.trim().to_string(),
            preferred_role_hint: hint.clone(),
        };
        let assigned = selector::select_next_model(&settings, &sel_ctx)
            .map_err(|e| (409, format!("Task '{id}': {}", e.message())))?;
        let rank = priority_rank_of(&settings, &assigned);
        let complexity = match t.estimated_complexity.trim().to_ascii_lowercase().as_str() {
            "small" | "medium" | "large" => t.estimated_complexity.trim().to_ascii_lowercase(),
            _ => "medium".to_string(),
        };
        tasks.push(PmPlanTaskDto {
            id,
            title,
            role,
            preferred_role_hint: hint,
            requested_model: t.model.trim().to_string(),
            assigned_model: assigned,
            priority_rank: rank,
            wave: 0,
            scope_files: t
                .scope_files
                .into_iter()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect(),
            depends_on: t
                .depends_on
                .into_iter()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect(),
            prompt,
            acceptance_criteria: t
                .acceptance_criteria
                .into_iter()
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect(),
            estimated_complexity: complexity,
            status: "planned".to_string(),
            task_id: String::new(),
            child_conversation_id: String::new(),
            summary: String::new(),
            error: String::new(),
            fallback_attempts: 0,
            files_modified: Vec::new(),
        });
    }

    let waves = compute_waves(&tasks).map_err(|e| (400, e))?;
    for (t, w) in tasks.iter_mut().zip(waves) {
        t.wave = w;
    }

    let now = Utc::now().to_rfc3339();
    let auto_approved = settings.auto_approve_plan;
    let plan = PmPlanDto {
        plan_id: format!("plan-{}", Uuid::new_v4().simple()),
        root_conversation_id: root_id.clone(),
        parent_conversation_id: raw_parent.to_string(),
        project_path,
        goal,
        assumptions: req
            .assumptions
            .into_iter()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect(),
        verification_steps: req
            .verification_steps
            .into_iter()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .collect(),
        status: if auto_approved {
            "approved".to_string()
        } else {
            "pending_approval".to_string()
        },
        auto_approved,
        reject_reason: String::new(),
        tasks,
        created_at: now.clone(),
        updated_at: now,
    };

    if !store::upsert_pm_plan(&plan) {
        return Err((500, "Không lưu được kế hoạch PM vào SQLite.".to_string()));
    }
    emit_plan_update(state, &plan);

    if auto_approved {
        let st = state.clone();
        let pid = plan.plan_id.clone();
        tokio::spawn(async move {
            dispatch_ready_tasks(st, &pid).await;
        });
    }
    Ok(plan)
}

pub fn override_task_model(
    state: &AppState,
    plan_id: &str,
    plan_task_id: &str,
    model: &str,
) -> Result<PmPlanDto, (u16, String)> {
    let mut plan = store::pm_plan_by_id(plan_id.trim())
        .ok_or_else(|| (404, format!("Không tìm thấy kế hoạch {plan_id}")))?;
    if !matches!(plan.status.as_str(), "pending_approval" | "approved") {
        return Err((
            409,
            "Chỉ đổi được model khi kế hoạch đang chờ duyệt.".to_string(),
        ));
    }
    let clean_model = model.trim();
    if clean_model.is_empty() {
        return Err((400, "Thiếu tên model".to_string()));
    }
    let settings = get_settings();
    let Some(task) = plan.tasks.iter_mut().find(|t| t.id == plan_task_id.trim()) else {
        return Err((404, format!("Không tìm thấy task {plan_task_id}")));
    };
    if !matches!(task.status.as_str(), "planned" | "queued") {
        return Err((
            409,
            "Task này đã bắt đầu chạy, không thể đổi model.".to_string(),
        ));
    }
    task.requested_model = clean_model.to_string();
    task.assigned_model = clean_model.to_string();
    task.priority_rank = priority_rank_of(&settings, clean_model);
    plan.updated_at = Utc::now().to_rfc3339();
    store::upsert_pm_plan(&plan);
    emit_plan_update(state, &plan);
    Ok(plan)
}

pub async fn approve_plan(
    state: AppState,
    plan_id: &str,
    enable_auto_approve: Option<bool>,
) -> Result<PmPlanDto, (u16, String)> {
    if let Some(flag) = enable_auto_approve {
        let mut settings = get_settings();
        settings.auto_approve_plan = flag;
        let _ = super::save_settings(settings);
    }
    let mut plan = store::pm_plan_by_id(plan_id.trim())
        .ok_or_else(|| (404, format!("Không tìm thấy kế hoạch {plan_id}")))?;
    if plan.status != "pending_approval" && plan.status != "approved" {
        return Err((
            409,
            format!(
                "Kế hoạch đang ở trạng thái '{}', không thể duyệt lại.",
                plan.status
            ),
        ));
    }
    plan.status = "executing".to_string();
    plan.updated_at = Utc::now().to_rfc3339();
    store::upsert_pm_plan(&plan);
    emit_plan_update(&state, &plan);

    let st = state.clone();
    let pid = plan.plan_id.clone();
    tokio::spawn(async move {
        dispatch_ready_tasks(st, &pid).await;
    });
    Ok(plan)
}

pub fn reject_plan(
    state: &AppState,
    plan_id: &str,
    reason: &str,
) -> Result<PmPlanDto, (u16, String)> {
    let mut plan = store::pm_plan_by_id(plan_id.trim())
        .ok_or_else(|| (404, format!("Không tìm thấy kế hoạch {plan_id}")))?;
    if !matches!(plan.status.as_str(), "pending_approval" | "approved") {
        return Err((409, "Chỉ từ chối được kế hoạch đang chờ duyệt.".to_string()));
    }
    plan.status = "rejected".to_string();
    plan.reject_reason = reason.trim().to_string();
    for t in &mut plan.tasks {
        if t.status == "planned" {
            t.status = "cancelled".to_string();
        }
    }
    plan.updated_at = Utc::now().to_rfc3339();
    store::upsert_pm_plan(&plan);
    emit_plan_update(state, &plan);
    Ok(plan)
}

/// Khởi chạy mọi task đã đủ điều kiện (`dependsOn` đã `completed`), tôn trọng `max_concurrent_total`.
pub async fn dispatch_ready_tasks(state: AppState, plan_id: &str) {
    let settings = get_settings();
    let Some(mut plan) = store::pm_plan_by_id(plan_id) else {
        return;
    };
    if !matches!(plan.status.as_str(), "approved" | "executing") {
        return;
    }

    let status_by_id: HashMap<String, String> = plan
        .tasks
        .iter()
        .map(|t| (t.id.clone(), t.status.clone()))
        .collect();
    let mut running_count = plan.tasks.iter().filter(|t| t.status == "running").count() as u32;
    let max_c = settings.max_concurrent_total.max(1);

    let mut to_launch = Vec::new();
    for i in 0..plan.tasks.len() {
        if running_count >= max_c {
            break;
        }
        let t = &plan.tasks[i];
        if !matches!(t.status.as_str(), "planned" | "queued") {
            continue;
        }
        let deps_done = t
            .depends_on
            .iter()
            .all(|d| status_by_id.get(d).map(String::as_str) == Some("completed"));
        if deps_done {
            to_launch.push(i);
            running_count += 1;
        } else if t.depends_on.iter().any(|d| {
            matches!(
                status_by_id.get(d).map(String::as_str),
                Some("failed" | "cancelled")
            )
        }) {
            plan.tasks[i].status = "cancelled".to_string();
            plan.tasks[i].error = "Task phụ thuộc trước đó thất bại hoặc bị hủy.".to_string();
        }
    }

    if !to_launch.is_empty() {
        plan.status = "executing".to_string();
        for &idx in &to_launch {
            plan.tasks[idx].status = "running".to_string();
        }
        plan.updated_at = Utc::now().to_rfc3339();
        store::upsert_pm_plan(&plan);
        emit_plan_update(&state, &plan);
    }

    for idx in to_launch {
        let t = plan.tasks[idx].clone();
        let prompt = build_task_prompt(&plan, &t);
        let req = DelegationStartRequest {
            parent_conversation_id: plan.parent_conversation_id.clone(),
            project_path: plan.project_path.clone(),
            title: format!("{} · {}", t.id, t.title),
            prompt,
            role: t.role.clone(),
            model: t.requested_model.clone(),
            preferred_role_hint: t.preferred_role_hint.clone(),
            parent_step_index: 0,
        };
        let res = start_task(state.clone(), req).await;
        if let Some(mut fresh) = store::pm_plan_by_id(plan_id) {
            if let Some(slot) = fresh.tasks.get_mut(idx) {
                match res {
                    Ok((dto, _)) => {
                        slot.status = "running".to_string();
                        slot.task_id = dto.task_id;
                        slot.child_conversation_id = dto.child_conversation_id;
                        slot.assigned_model = dto.assigned_model;
                        slot.error.clear();
                    }
                    Err((_, err)) => {
                        slot.status = "failed".to_string();
                        slot.error = err;
                    }
                }
            }
            fresh.updated_at = Utc::now().to_rfc3339();
            store::upsert_pm_plan(&fresh);
            emit_plan_update(&state, &fresh);
            check_plan_completion(state.clone(), &fresh.plan_id).await;
        }
    }
}

/// Đồng bộ kết quả 1 `delegated_task` vào `pm_plans` và tự kích hoạt wave kế tiếp hoặc bước kiểm chứng PM.
pub fn sync_from_delegated_task(state: &AppState, task_id: &str) {
    let Some(row) = store::delegated_task_by_id(task_id) else {
        return;
    };
    let dto = row_to_dto(row);
    for mut plan in store::active_pm_plans() {
        let mut touched = false;
        for t in &mut plan.tasks {
            if t.task_id == task_id {
                t.status = dto.status.clone();
                t.assigned_model = dto.assigned_model.clone();
                t.child_conversation_id = dto.child_conversation_id.clone();
                t.summary = dto.summary.clone();
                t.error = dto.error.clone();
                t.fallback_attempts = dto.fallback_attempts;
                t.files_modified = dto.files_modified.clone();
                touched = true;
            }
        }
        if touched {
            plan.updated_at = Utc::now().to_rfc3339();
            store::upsert_pm_plan(&plan);
            emit_plan_update(state, &plan);
            let st = state.clone();
            let pid = plan.plan_id.clone();
            tokio::spawn(async move {
                check_plan_completion(st.clone(), &pid).await;
                dispatch_ready_tasks(st, &pid).await;
            });
        }
    }
}

async fn check_plan_completion(state: AppState, plan_id: &str) {
    let Some(mut plan) = store::pm_plan_by_id(plan_id) else {
        return;
    };
    if !matches!(plan.status.as_str(), "executing" | "approved") {
        return;
    }
    let all_terminal = plan.tasks.iter().all(|t| {
        matches!(
            t.status.as_str(),
            "completed" | "failed" | "cancelled" | "interrupted"
        )
    });
    if !all_terminal {
        return;
    }
    let any_failed = plan
        .tasks
        .iter()
        .any(|t| matches!(t.status.as_str(), "failed" | "interrupted"));
    plan.status = if any_failed {
        "failed".to_string()
    } else {
        "completed".to_string()
    };
    plan.updated_at = Utc::now().to_rfc3339();
    store::upsert_pm_plan(&plan);
    emit_plan_update(&state, &plan);

    // Gửi lượt kiểm chứng & tổng hợp về cho conversation PM cha (nếu không phải auto-mode bị chặn)
    let parent_model = store::conversation_model(&plan.parent_conversation_id)
        .or_else(|| store::conversation_model(&plan.root_conversation_id))
        .unwrap_or_default();
    if parent_model.is_empty() || plan.project_path.is_empty() {
        return;
    }
    let summary_lines: Vec<String> = plan
        .tasks
        .iter()
        .map(|t| {
            let short = if !t.summary.is_empty() {
                t.summary.chars().take(240).collect::<String>()
            } else if !t.error.is_empty() {
                t.error.clone()
            } else {
                String::new()
            };
            format!(
                "- {} `{}` ({}) — `{}`: {}",
                t.id, t.title, t.assigned_model, t.status, short
            )
        })
        .collect();
    let verify_lines = if plan.verification_steps.is_empty() {
        "- Chạy kiểm tra phù hợp và review `git diff`.".to_string()
    } else {
        plan.verification_steps
            .iter()
            .map(|v| format!("- {v}"))
            .collect::<Vec<_>>()
            .join("\n")
    };
    let followup_prompt = format!(
        "Kế hoạch PM `{}` ({}) đã chạy xong tất cả task:\n{}\n\n\
Hãy thực hiện các bước kiểm chứng sau:\n{verify_lines}\n\n\
Nếu còn lỗi, bạn có thể gọi `delegate_reply` vào đúng `taskId` để sửa tiếp; nếu đạt, hãy báo cáo tổng hợp ngắn gọn cho người dùng.",
        plan.goal,
        plan.status,
        summary_lines.join("\n")
    );
    let _ = chat::handoff::send_routed(
        state,
        ChatSendRequest {
            prompt: followup_prompt,
            project_path: plan.project_path,
            conversation_id: plan.parent_conversation_id,
            agent_name: String::new(),
            model: parent_model,
            images: Vec::new(),
            remote_project: None,
            client_message_id: None,
            pm_mode: false,
        },
    )
    .await;
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mk_task(id: &str, deps: &[&str]) -> PmPlanTaskDto {
        PmPlanTaskDto {
            id: id.to_string(),
            title: id.to_string(),
            role: "worker".to_string(),
            preferred_role_hint: String::new(),
            requested_model: String::new(),
            assigned_model: "claude-cli:sonnet".to_string(),
            priority_rank: Some(1),
            wave: 0,
            scope_files: vec![],
            depends_on: deps.iter().map(|s| s.to_string()).collect(),
            prompt: "do work".to_string(),
            acceptance_criteria: vec![],
            estimated_complexity: "small".to_string(),
            status: "planned".to_string(),
            task_id: String::new(),
            child_conversation_id: String::new(),
            summary: String::new(),
            error: String::new(),
            fallback_attempts: 0,
            files_modified: vec![],
        }
    }

    #[test]
    fn computes_topological_waves_correctly() {
        let tasks = vec![
            mk_task("T1", &[]),
            mk_task("T2", &[]),
            mk_task("T3", &["T1", "T2"]),
            mk_task("T4", &["T3"]),
        ];
        assert_eq!(compute_waves(&tasks).unwrap(), vec![0, 0, 1, 2]);
    }

    #[test]
    fn rejects_cycle_and_unknown_dependency() {
        let cyc = vec![mk_task("T1", &["T2"]), mk_task("T2", &["T1"])];
        assert!(compute_waves(&cyc).is_err());

        let missing = vec![mk_task("T1", &["T99"])];
        assert!(compute_waves(&missing).is_err());
    }

    #[test]
    fn rejects_duplicate_task_ids() {
        let dup = vec![mk_task("T1", &[]), mk_task("T1", &[])];
        assert!(compute_waves(&dup).is_err());
    }
}
