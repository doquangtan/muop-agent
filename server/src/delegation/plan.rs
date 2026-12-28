//! Quản lý khung phân rã công việc của PM Mode (`PmPlanDto`):
//! - Kiểm tra schema chặt chẽ: ID duy nhất, `dependsOn` hợp lệ, không có chu trình DAG,
//!   nằm trong hạn mức `maxSubagents` còn lại của cây.
//! - Tính tầng thực thi (`wave`) theo thứ tự topological của `dependsOn`.
//! - Tự gán model dự kiến theo bảng Priority (hiển thị ngay trên UI map để người dùng duyệt/đổi).
//! - Hỗ trợ duyệt thủ công (`approve_plan`), từ chối (`reject_plan`), đổi model từng task
//!   (`override_task_model`), và tự duyệt (`auto_approve_plan`).
//! - Tự chạy theo từng wave song song tôn trọng `max_concurrent_total` và khi toàn bộ task xong
//!   thì phát sự kiện để PM quyết định hoặc kiểm chứng kết quả.

use super::{
    current_quota_pct_map, events, get_settings, knobs, row_to_dto, running_by_model_map, selector,
};
use crate::chat::{self, AppState};
use crate::infra::store;
use crate::models::{
    DelegatedTaskDto, DelegationSettings, DelegationStartRequest, PmPlanDto, PmPlanEditRequest,
    PmPlanSubmitRequest, PmPlanSubmitTask, PmPlanTaskDto,
};
use chrono::{DateTime, Utc};
use serde_json::{json, Value};
use std::collections::{BTreeSet, HashMap};
use std::sync::{Mutex, MutexGuard};
use uuid::Uuid;

// Tuần tự hóa các lần đọc–sửa–ghi kế hoạch. Không giữ khóa trong lúc gửi lượt cho worker.
fn lock_plans() -> MutexGuard<'static, ()> {
    static PLANS: Mutex<()> = Mutex::new(());
    PLANS.lock().unwrap_or_else(|err| err.into_inner())
}

type PlanResult<T> = Result<T, (u16, String)>;

fn load_plan(plan_id: &str) -> PlanResult<PmPlanDto> {
    store::pm_plan_by_id(plan_id.trim())
        .ok_or_else(|| (404, format!("Không tìm thấy kế hoạch {plan_id}")))
}

type PlanEvent = (&'static str, String, Value);

fn publish(state: Option<&AppState>, plan: &PmPlanDto, (kind, task_id, payload): PlanEvent) {
    if let Some(state) = state {
        super::publish_event(
            state,
            &plan.parent_conversation_id,
            &plan.plan_id,
            kind,
            &task_id,
            payload,
        );
    } else {
        events::persist(
            &plan.parent_conversation_id,
            &plan.plan_id,
            kind,
            &task_id,
            payload,
        );
    }
}

fn save_plan(
    state: Option<&AppState>,
    plan: &mut PmPlanDto,
    events: Vec<PlanEvent>,
) -> PlanResult<()> {
    save_plan_with_worker(state, plan, events, None)
}

fn save_plan_with_worker(
    state: Option<&AppState>,
    plan: &mut PmPlanDto,
    events: Vec<PlanEvent>,
    new_worker: Option<&store::DelegatedTaskRow>,
) -> PlanResult<()> {
    let resolved_workers: Vec<_> = events
        .iter()
        .filter(|(kind, id, _)| {
            !id.is_empty() && matches!(*kind, "task_cancelled" | "task_superseded" | "task_skipped")
        })
        .map(|(_, id, _)| id.as_str())
        .collect();
    plan.updated_at = Utc::now().to_rfc3339();
    if !store::upsert_pm_plan(plan, new_worker, &resolved_workers) {
        return Err((500, "Không lưu được kế hoạch PM vào SQLite.".to_string()));
    }
    for event in events {
        publish(state, plan, event);
    }
    if let Some(state) = state {
        emit_plan_update(state, plan);
    }
    Ok(())
}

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
    state.emit_to_conversation(
        &plan.root_conversation_id,
        "pm:plan:update",
        json!({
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
    let tester_rules = if super::report::is_tester_role(&task.role, &task.preferred_role_hint) {
        "\n\n## Quy tắc bắt buộc cho worker tester\n\
         - Bạn KHÔNG sửa mã nguồn sản xuất; chỉ được tạo/sửa file test và tài liệu trong phạm vi file được phép.\n\
         - Khi một bước kiểm tra thất bại hoặc phát hiện lỗi: dừng ngay, KHÔNG tự vá; báo `status: \"failed\"`, ghi từng lỗi cụ thể trong `issues` (lệnh đã chạy, đầu ra rút gọn, `file:dòng` nếu có) và ghi khuyến nghị giải quyết trong `recommendations` (file/hàm cần sửa, hướng sửa, loại worker nên giao, lệnh chạy lại kiểm tra).\n\
         - Nếu mọi kiểm tra đạt: báo `status: \"done\"` với `checks` ghi kết quả kiểm tra thật."
    } else {
        ""
    };
    super::report::worker_prompt(&format!(
        "## Mục tiêu chung\n{}\n\n\
## Task {} — {} (role: {})\n{}\n\n\
## Phạm vi file được phép sửa\n{files}\n\n\
## Tiêu chí nghiệm thu\n{criteria}{tester_rules}\n\n\
Chỉ sửa trong phạm vi file trên. Khi xong báo cáo ngắn gọn file đã tạo/sửa và kết quả kiểm tra.\n\
Nếu không thể tiếp tục, hãy báo status=blocked và ghi lý do trong issues.",
        plan.goal, task.id, task.title, task.role, task.prompt
    ))
}

fn normalize_complexity(raw: &str) -> String {
    match raw.trim().to_ascii_lowercase().as_str() {
        c @ ("small" | "medium" | "large") => c.to_string(),
        _ => "medium".to_string(),
    }
}

fn prepare_task(
    settings: &DelegationSettings,
    ctx: &selector::SelectionContext,
    t: PmPlanSubmitTask,
    id: String,
) -> PlanResult<PmPlanTaskDto> {
    let title = t.title.trim().to_string();
    let prompt = t.prompt.trim().to_string();
    if title.is_empty() || prompt.is_empty() {
        return Err((
            400,
            format!("Task '{id}' thiếu title hoặc prompt chi tiết."),
        ));
    }
    // Điều phối viên phải tự chọn model cho từng task (theo bảng Priority + `delegate_quota`);
    // server không tự điền hộ khi thiếu.
    if t.model.trim().is_empty() {
        return Err((
            400,
            format!(
                "Task '{id}' thiếu `model`. Điều phối viên phải tự chọn model cho từng task \
                 (theo bảng Priority và `delegate_quota`), không để trống cho server tự chọn."
            ),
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
    let complexity = normalize_complexity(&t.estimated_complexity);
    // Model chỉ định rõ mà ngưỡng quota 5h còn lại tối thiểu của điều phối viên đang chặn: từ chối, không tạo task.
    if let Some(error) = selector::explicit_block(ctx, &t.model) {
        return Err((409, format!("Task '{id}': {error}")));
    }
    let sel_ctx = selector::SelectionContext {
        requested_model: t.model.trim().to_string(),
        preferred_role_hint: hint.clone(),
        complexity: complexity.clone(),
        ..ctx.clone()
    };
    let assigned = selector::select_next_model(settings, &sel_ctx)
        .map_err(|e| (409, format!("Task '{id}': {}", e.message())))?;
    let rank = priority_rank_of(settings, &assigned);
    Ok(PmPlanTaskDto {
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
        retries_used: 0,
        failure_kind: String::new(),
        files_modified: Vec::new(),
        user_note: String::new(),
        note_status: String::new(),
        coordinator_reply: String::new(),
    })
}

fn selection_context(settings: &DelegationSettings, root: &str) -> selector::SelectionContext {
    let mut ctx = selector::SelectionContext {
        running_by_model: running_by_model_map(settings),
        quota_pct_by_model: current_quota_pct_map(),
        ..Default::default()
    };
    super::quota_guard::apply_to_context(&mut ctx, settings, root);
    ctx
}

fn set_waves(tasks: &mut [PmPlanTaskDto]) -> PlanResult<()> {
    let waves = compute_waves(tasks).map_err(|err| (400, err))?;
    for (task, wave) in tasks.iter_mut().zip(waves) {
        task.wave = wave;
    }
    Ok(())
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
    if req.tasks.len() > super::MAX_PLAN_TASKS {
        return Err((
            409,
            format!(
                "Kế hoạch có {} task, vượt giới hạn {} task mỗi kế hoạch. Hãy gộp task nhỏ lại (số task được phép nhiều hơn số slot: server chạy theo dependsOn và trả slot khi task xong).",
                req.tasks.len(),
                super::MAX_PLAN_TASKS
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

    let ctx = selection_context(&settings, &root_id);
    let mut tasks = Vec::with_capacity(req.tasks.len());
    for (idx, t) in req.tasks.into_iter().enumerate() {
        let id = if t.id.trim().is_empty() {
            format!("T{}", idx + 1)
        } else {
            t.id.trim().to_string()
        };
        tasks.push(prepare_task(&settings, &ctx, t, id)?);
    }
    set_waves(&mut tasks)?;

    let now = Utc::now().to_rfc3339();
    let auto_approved = settings.auto_approve_plan;
    let mut plan = PmPlanDto {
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
            "executing".to_string()
        } else {
            "pending_approval".to_string()
        },
        auto_approved,
        reject_reason: String::new(),
        tasks,
        verify_round: 0,
        revision: 0,
        revision_requested: false,
        decision_deadline_at: None,
        created_at: now.clone(),
        updated_at: now,
    };

    let _guard = lock_plans();
    let events = if auto_approved {
        vec![(
            "plan_approved",
            String::new(),
            json!({ "autoApproved": true }),
        )]
    } else {
        Vec::new()
    };
    save_plan(Some(state), &mut plan, events)?;
    if auto_approved {
        schedule_dispatch(state, &plan.plan_id);
    }
    Ok(plan)
}

pub fn override_task_model(
    state: &AppState,
    plan_id: &str,
    plan_task_id: &str,
    model: &str,
) -> Result<PmPlanDto, (u16, String)> {
    let _guard = lock_plans();
    let mut plan = load_plan(plan_id)?;
    // Kế hoạch đang chạy cũng đổi được model của task CHƯA khởi chạy (`planned`): `reserve_task`
    // đặt `running` dưới cùng khóa `lock_plans`, nên không đua với việc giao việc.
    if !matches!(
        plan.status.as_str(),
        "pending_approval" | "approved" | "executing" | "needs_fix"
    ) {
        return Err((
            409,
            "Chỉ đổi được model khi kế hoạch đang chờ duyệt hoặc đang chạy.".to_string(),
        ));
    }
    let clean_model = model.trim();
    if clean_model.is_empty() {
        return Err((400, "Thiếu tên model".to_string()));
    }
    let settings = get_settings();
    let ctx = selection_context(&settings, &plan.root_conversation_id);
    if let Some(error) = selector::explicit_block(&ctx, clean_model) {
        return Err((409, format!("Task '{}': {error}", plan_task_id.trim())));
    }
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
    save_plan(Some(state), &mut plan, Vec::new())?;
    Ok(plan)
}

pub async fn approve_plan(
    state: AppState,
    plan_id: &str,
    enable_auto_approve: Option<bool>,
) -> Result<PmPlanDto, (u16, String)> {
    let _guard = lock_plans();
    let mut plan = load_plan(plan_id)?;
    if plan.status != "pending_approval" && plan.status != "approved" {
        return Err((
            409,
            format!(
                "Kế hoạch đang ở trạng thái '{}', không thể duyệt lại.",
                plan.status
            ),
        ));
    }
    if let Some(flag) = enable_auto_approve {
        let mut settings = get_settings();
        settings.auto_approve_plan = flag;
        let _ = super::save_settings(settings);
    }
    plan.status = "executing".to_string();
    plan.revision_requested = false;
    save_plan(
        Some(&state),
        &mut plan,
        vec![(
            "plan_approved",
            String::new(),
            json!({ "autoApproved": false }),
        )],
    )?;
    schedule_dispatch(&state, &plan.plan_id);
    Ok(plan)
}

pub fn reject_plan(
    state: &AppState,
    plan_id: &str,
    reason: &str,
) -> Result<PmPlanDto, (u16, String)> {
    let _guard = lock_plans();
    let mut plan = load_plan(plan_id)?;
    if !matches!(plan.status.as_str(), "pending_approval" | "approved") {
        return Err((409, "Chỉ từ chối được kế hoạch đang chờ duyệt.".to_string()));
    }
    plan.reject_reason = reason.trim().to_string();
    plan.revision_requested = false;
    let mut events = vec![(
        "plan_rejected",
        String::new(),
        json!({ "reason": plan.reject_reason }),
    )];
    cancel_waiting_tasks(&mut plan, &mut events, reason, |task| is_waiting(task));
    close_plan(&mut plan, &mut events, "rejected", reason, Vec::new());
    save_plan(Some(state), &mut plan, events)?;
    Ok(plan)
}

const MAX_NOTE_CHARS: usize = 2000;

fn clip_note(raw: &str) -> String {
    raw.trim().chars().take(MAX_NOTE_CHARS).collect()
}

fn require_pending(plan: &PmPlanDto) -> PlanResult<()> {
    if plan.status == "pending_approval" {
        Ok(())
    } else {
        Err((
            409,
            format!(
                "Chỉ sửa được kế hoạch đang chờ duyệt (hiện là '{}').",
                plan.status
            ),
        ))
    }
}

fn clean_list(items: &[String]) -> Vec<String> {
    items
        .iter()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect()
}

/// Đặt hoặc xóa (note rỗng) ghi chú của người dùng cho một task của kế hoạch chờ duyệt.
fn apply_note(plan: &mut PmPlanDto, plan_task_id: &str, note: &str) -> PlanResult<()> {
    require_pending(plan)?;
    let idx = task_index(plan, plan_task_id)?;
    let task = &mut plan.tasks[idx];
    let note = clip_note(note);
    task.note_status = if note.is_empty() {
        String::new()
    } else {
        "open".to_string()
    };
    task.user_note = note;
    task.coordinator_reply.clear();
    Ok(())
}

pub fn set_task_note(
    state: &AppState,
    plan_id: &str,
    plan_task_id: &str,
    note: &str,
) -> PlanResult<PmPlanDto> {
    let _guard = lock_plans();
    let mut plan = load_plan(plan_id)?;
    apply_note(&mut plan, plan_task_id, note)?;
    save_plan(Some(state), &mut plan, Vec::new())?;
    Ok(plan)
}

/// Dựng sự kiện `plan_revision_requested` từ các ghi chú đang mở và ghi chú chung.
fn revision_event(plan: &mut PmPlanDto, general_note: &str) -> PlanResult<PlanEvent> {
    require_pending(plan)?;
    let general = clip_note(general_note);
    let notes: Vec<Value> = plan
        .tasks
        .iter()
        .filter(|t| t.note_status == "open" && !t.user_note.is_empty())
        .map(|t| json!({ "planTaskId": t.id, "title": t.title, "note": t.user_note }))
        .collect();
    if notes.is_empty() && general.is_empty() {
        return Err((
            400,
            "Chưa có ghi chú nào để gửi. Hãy ghi chú ít nhất một bước hoặc nhập yêu cầu chung."
                .to_string(),
        ));
    }
    plan.revision_requested = true;
    Ok((
        "plan_revision_requested",
        String::new(),
        json!({
            "planId": plan.plan_id,
            "revision": plan.revision,
            "notes": notes,
            "generalNote": general,
        }),
    ))
}

/// Gửi yêu cầu sửa kế hoạch (các ghi chú đang mở + ghi chú chung) cho điều phối viên.
pub fn request_revision(
    state: &AppState,
    plan_id: &str,
    general_note: &str,
) -> PlanResult<PmPlanDto> {
    let _guard = lock_plans();
    let mut plan = load_plan(plan_id)?;
    let event = revision_event(&mut plan, general_note)?;
    save_plan(Some(state), &mut plan, vec![event])?;
    Ok(plan)
}

fn text_field(value: &str, label: &str, id: &str) -> PlanResult<String> {
    let value = value.trim();
    if value.is_empty() {
        Err((400, format!("Task '{id}': {label} không được để trống.")))
    } else {
        Ok(value.to_string())
    }
}

fn apply_task_edit(
    task: &mut PmPlanTaskDto,
    edit: &crate::models::PmPlanTaskEdit,
    settings: &DelegationSettings,
    ctx: &selector::SelectionContext,
) -> PlanResult<()> {
    let id = task.id.clone();
    if !matches!(task.status.as_str(), "planned" | "queued") {
        return Err((409, format!("Task '{id}' đã bắt đầu chạy, không thể sửa.")));
    }
    if let Some(title) = &edit.title {
        task.title = text_field(title, "title", &id)?;
    }
    if let Some(prompt) = &edit.prompt {
        task.prompt = text_field(prompt, "prompt", &id)?;
    }
    if let Some(role) = &edit.role {
        let role = role.trim();
        task.role = if role.is_empty() { "worker" } else { role }.to_string();
        task.preferred_role_hint = task.role.clone();
    }
    if let Some(files) = &edit.scope_files {
        task.scope_files = clean_list(files);
    }
    if let Some(deps) = &edit.depends_on {
        task.depends_on = clean_list(deps);
    }
    if let Some(criteria) = &edit.acceptance_criteria {
        task.acceptance_criteria = clean_list(criteria);
    }
    if let Some(complexity) = &edit.estimated_complexity {
        task.estimated_complexity = normalize_complexity(complexity);
    }
    if let Some(model) = &edit.model {
        let model = model.trim();
        if let Some(error) = selector::explicit_block(ctx, model) {
            return Err((409, format!("Task '{id}': {error}")));
        }
        if model.is_empty() {
            return Err((
                400,
                format!(
                    "Task '{id}': `model` không được để trống; điều phối viên phải chọn model cụ thể."
                ),
            ));
        }
        let assigned = model.to_string();
        task.requested_model = model.to_string();
        task.priority_rank = priority_rank_of(settings, &assigned);
        task.assigned_model = assigned;
    }
    Ok(())
}

/// Áp dụng một yêu cầu sửa lên bản sao của kế hoạch. Validate toàn bộ; lỗi thì không trả bản sao nào.
fn apply_edit(
    plan: &PmPlanDto,
    req: &PmPlanEditRequest,
    settings: &DelegationSettings,
    ctx: &selector::SelectionContext,
) -> PlanResult<(PmPlanDto, Vec<String>)> {
    require_pending(plan)?;
    if req.goal.is_none()
        && req.assumptions.is_none()
        && req.verification_steps.is_none()
        && req.tasks.is_empty()
        && req.remove_task_ids.is_empty()
        && req.replies.is_empty()
    {
        return Err((400, "Yêu cầu sửa không có thay đổi nào.".to_string()));
    }
    let mut work = plan.clone();
    let mut changed: Vec<String> = Vec::new();

    if let Some(goal) = &req.goal {
        let goal = goal.trim();
        if goal.is_empty() {
            return Err((
                400,
                "Mục tiêu chung (goal) không được để trống.".to_string(),
            ));
        }
        if goal != work.goal {
            work.goal = goal.to_string();
            changed.push("goal".to_string());
        }
    }
    if let Some(items) = &req.assumptions {
        let items = clean_list(items);
        if items != work.assumptions {
            work.assumptions = items;
            changed.push("assumptions".to_string());
        }
    }
    if let Some(items) = &req.verification_steps {
        let items = clean_list(items);
        if items != work.verification_steps {
            work.verification_steps = items;
            changed.push("verificationSteps".to_string());
        }
    }

    let removed: BTreeSet<String> = req
        .remove_task_ids
        .iter()
        .map(|id| id.trim().to_string())
        .filter(|id| !id.is_empty())
        .collect();
    for id in &removed {
        let idx = task_index(&work, id)?;
        if !matches!(work.tasks[idx].status.as_str(), "planned" | "queued") {
            return Err((409, format!("Task '{id}' đã bắt đầu chạy, không thể xóa.")));
        }
    }

    let mut seen = BTreeSet::new();
    for edit in &req.tasks {
        let id = edit.id.trim().to_string();
        if id.is_empty() {
            return Err((400, "Task trong yêu cầu sửa thiếu id.".to_string()));
        }
        if !seen.insert(id.clone()) {
            return Err((
                400,
                format!("Task '{id}' xuất hiện nhiều lần trong yêu cầu sửa."),
            ));
        }
        if removed.contains(&id) {
            return Err((400, format!("Task '{id}' vừa bị xóa vừa được sửa.")));
        }
        if let Some(idx) = work.tasks.iter().position(|t| t.id == id) {
            let before = serde_json::to_value(&work.tasks[idx]).unwrap_or(Value::Null);
            apply_task_edit(&mut work.tasks[idx], edit, settings, ctx)?;
            if serde_json::to_value(&work.tasks[idx]).unwrap_or(Value::Null) != before {
                changed.push(format!("task:{id}"));
            }
        } else {
            let input = PmPlanSubmitTask {
                id: id.clone(),
                title: edit.title.clone().unwrap_or_default(),
                role: edit.role.clone().unwrap_or_default(),
                preferred_role_hint: String::new(),
                model: edit.model.clone().unwrap_or_default(),
                scope_files: edit.scope_files.clone().unwrap_or_default(),
                depends_on: edit.depends_on.clone().unwrap_or_default(),
                prompt: edit.prompt.clone().unwrap_or_default(),
                acceptance_criteria: edit.acceptance_criteria.clone().unwrap_or_default(),
                estimated_complexity: edit.estimated_complexity.clone().unwrap_or_default(),
            };
            work.tasks
                .push(prepare_task(settings, ctx, input, id.clone())?);
            changed.push(format!("task+:{id}"));
        }
    }
    for id in &removed {
        changed.push(format!("task-:{id}"));
    }
    work.tasks.retain(|t| !removed.contains(&t.id));

    for task in &work.tasks {
        if let Some(dep) = task.depends_on.iter().find(|dep| removed.contains(*dep)) {
            return Err((
                400,
                format!(
                    "Task '{}' còn phụ thuộc vào task '{dep}' đang bị xóa. Hãy sửa dependsOn của nó trong cùng yêu cầu.",
                    task.id
                ),
            ));
        }
    }
    if work.tasks.is_empty() {
        return Err((400, "Kế hoạch phải còn ít nhất 1 task.".to_string()));
    }
    if work.tasks.len() > super::MAX_PLAN_TASKS {
        return Err((
            409,
            format!(
                "Kế hoạch sau khi sửa có {} task, vượt giới hạn {} task mỗi kế hoạch.",
                work.tasks.len(),
                super::MAX_PLAN_TASKS
            ),
        ));
    }
    set_waves(&mut work.tasks)?;

    for reply in &req.replies {
        let id = reply.plan_task_id.trim();
        let text = clip_note(&reply.reply);
        if text.is_empty() {
            return Err((400, format!("Phản hồi cho task '{id}' đang trống.")));
        }
        let idx = task_index(&work, id)?;
        let task = &mut work.tasks[idx];
        task.coordinator_reply = text;
        if !task.user_note.is_empty() {
            task.note_status = "addressed".to_string();
        }
        changed.push(format!("reply:{id}"));
    }

    work.revision += 1;
    work.revision_requested = false;
    Ok((work, changed))
}

/// Điều phối viên sửa kế hoạch đang chờ duyệt (nguyên tử: lỗi thì không ghi gì).
pub fn edit_plan(state: &AppState, req: PmPlanEditRequest) -> PlanResult<PmPlanDto> {
    let settings = get_settings();
    let root = load_plan(&req.plan_id)?.root_conversation_id;
    let ctx = selection_context(&settings, &root);
    let _guard = lock_plans();
    let plan = load_plan(&req.plan_id)?;
    let (mut next, changed) = apply_edit(&plan, &req, &settings, &ctx)?;
    let event = (
        "plan_revised",
        String::new(),
        json!({ "planId": next.plan_id, "revision": next.revision, "changed": changed }),
    );
    save_plan(Some(state), &mut next, vec![event])?;
    Ok(next)
}

fn is_waiting(task: &PmPlanTaskDto) -> bool {
    matches!(task.status.as_str(), "planned" | "queued")
        || (task.status == "blocked" && task.failure_kind.is_empty())
}

fn needs_decision(task: &PmPlanTaskDto) -> bool {
    matches!(task.status.as_str(), "failed" | "interrupted")
        || (task.status == "cancelled" && task.failure_kind != "dependency_cancelled")
        || (task.status == "blocked" && !task.failure_kind.is_empty())
}

fn task_event(kind: &'static str, task: &PmPlanTaskDto, mut payload: Value) -> PlanEvent {
    payload["planTaskId"] = json!(task.id);
    (kind, task.task_id.clone(), payload)
}

fn cancel_waiting_tasks(
    plan: &mut PmPlanDto,
    events: &mut Vec<PlanEvent>,
    reason: &str,
    mut should_cancel: impl FnMut(&PmPlanTaskDto) -> bool,
) {
    for task in &mut plan.tasks {
        if should_cancel(task) {
            task.status = "cancelled".to_string();
            task.failure_kind = "dependency_cancelled".to_string();
            task.error = reason.to_string();
            events.push(task_event(
                "task_cancelled",
                task,
                json!({ "error": reason }),
            ));
        }
    }
}

fn failed_tasks(plan: &PmPlanDto) -> Vec<String> {
    plan.tasks
        .iter()
        .filter(|task| needs_decision(task) || task.status == "cancelled")
        .map(|task| task.id.clone())
        .collect()
}

fn close_plan(
    plan: &mut PmPlanDto,
    events: &mut Vec<PlanEvent>,
    verdict: &str,
    notes: &str,
    failed: Vec<String>,
) {
    plan.status = if verdict == "pass" {
        "completed"
    } else {
        verdict
    }
    .to_string();
    plan.decision_deadline_at = None;
    events.push((
        "plan_closed",
        String::new(),
        json!({ "verdict": verdict, "notes": notes, "failedTasks": failed }),
    ));
}

/// Truyền trạng thái blocked theo thứ tự DAG, kể cả khi đã kín slot chạy.
fn ready_tasks(plan: &mut PmPlanDto, events: &mut Vec<PlanEvent>) -> Vec<usize> {
    let mut order: Vec<_> = (0..plan.tasks.len()).collect();
    order.sort_by_key(|&idx| plan.tasks[idx].wave);
    let indexes: HashMap<_, _> = plan
        .tasks
        .iter()
        .enumerate()
        .map(|(idx, task)| (task.id.clone(), idx))
        .collect();
    let mut ready = Vec::new();
    for idx in order {
        if !is_waiting(&plan.tasks[idx]) {
            continue;
        }
        let deps = plan.tasks[idx]
            .depends_on
            .iter()
            .filter_map(|id| indexes.get(id));
        let failed: Vec<_> = deps
            .clone()
            .filter_map(|&dep| {
                let task = &plan.tasks[dep];
                (needs_decision(task) || task.status == "blocked").then_some(task.id.clone())
            })
            .collect();
        if !failed.is_empty() && plan.tasks[idx].status != "blocked" {
            let task = &mut plan.tasks[idx];
            task.status = "blocked".to_string();
            task.error = format!("Đang chờ xử lý task phụ thuộc: {}.", failed.join(", "));
            events.push(task_event(
                "task_blocked",
                task,
                json!({
                    "dependsOn": failed, "error": task.error
                }),
            ));
        } else if deps.clone().count() == plan.tasks[idx].depends_on.len()
            && deps
                .clone()
                .all(|&dep| matches!(plan.tasks[dep].status.as_str(), "completed" | "skipped"))
        {
            ready.push(idx);
        }
    }
    ready
}

fn check_plan_completion(
    plan: &mut PmPlanDto,
    settings: &DelegationSettings,
    now: DateTime<Utc>,
    events: &mut Vec<PlanEvent>,
) {
    check_plan_completion_with_knobs(plan, settings, now, events, knobs::get());
}

fn check_plan_completion_with_knobs(
    plan: &mut PmPlanDto,
    settings: &DelegationSettings,
    now: DateTime<Utc>,
    events: &mut Vec<PlanEvent>,
    timing: &knobs::PmKnobs,
) {
    if plan.status == "needs_fix" {
        expire_needs_fix(plan, settings, now, events, timing);
        return;
    }
    if plan
        .tasks
        .iter()
        .any(|task| matches!(task.status.as_str(), "running" | "planned" | "queued"))
    {
        return;
    }
    let pending: Vec<_> = plan.tasks.iter().filter(|task| needs_decision(task)).map(|task| {
        let kind = if task.failure_kind.is_empty() {
            super::failure_kind(&task.error, matches!(task.status.as_str(), "interrupted" | "cancelled"), None)
        } else {
            &task.failure_kind
        };
        json!({
            "planTaskId": task.id, "taskId": task.task_id, "failureKind": kind, "error": task.error,
        })
    }).collect();
    if !pending.is_empty() {
        match plan.decision_deadline_at {
            Some(deadline) if deadline <= now => {
                let failed = failed_tasks(plan);
                let reason = "Đã hết thời gian chờ quyết định xử lý task.";
                cancel_waiting_tasks(plan, events, reason, |task| task.status == "blocked");
                close_plan(plan, events, "unresolved", reason, failed);
            }
            Some(_) => {}
            None => {
                let deadline = now
                    + chrono::Duration::seconds(
                        timing.decision_timeout_secs(settings.decision_timeout_mins),
                    );
                plan.status = "executing".to_string();
                plan.decision_deadline_at = Some(deadline);
                events.push((
                    "decision_required",
                    String::new(),
                    json!({
                        "pending": pending, "deadlineAt": deadline,
                    }),
                ));
            }
        }
        return;
    }
    plan.decision_deadline_at = None;
    plan.status = "verifying".to_string();
    plan.verify_round += 1;
    let files: BTreeSet<_> = plan
        .tasks
        .iter()
        .flat_map(|task| &task.files_modified)
        .collect();
    let tasks: Vec<_> = plan
        .tasks
        .iter()
        .map(|task| {
            json!({
                "planTaskId": task.id, "title": task.title, "status": task.status,
                "summary": task.summary, "filesModified": task.files_modified,
            })
        })
        .collect();
    events.push((
        "verify_requested",
        String::new(),
        json!({
            "round": plan.verify_round, "maxVerifyRounds": settings.max_verify_rounds,
            "tasks": tasks, "filesModified": files, "verificationSteps": plan.verification_steps,
            "failedTasks": failed_tasks(plan),
        }),
    ));
}

/// `needs_fix` chỉ thoát khi điều phối viên thêm/tiếp tục task. Nếu họ kết thúc lượt mà không làm gì
/// (ví dụ báo `fail` không kèm task lỗi) thì kế hoạch kẹt mãi và khóa khung chat, nên cũng có hạn
/// quyết định: kế hoạch cũ chưa có hạn thì đặt hạn ngay, quá hạn thì đóng `unresolved`.
fn expire_needs_fix(
    plan: &mut PmPlanDto,
    settings: &DelegationSettings,
    now: DateTime<Utc>,
    events: &mut Vec<PlanEvent>,
    timing: &knobs::PmKnobs,
) {
    match plan.decision_deadline_at {
        Some(deadline) if deadline <= now => {
            let failed = failed_tasks(plan);
            let reason = "Đã hết thời gian chờ điều phối viên sửa lỗi sau kiểm chứng.";
            cancel_waiting_tasks(plan, events, reason, |task| task.status == "blocked");
            close_plan(plan, events, "unresolved", reason, failed);
        }
        Some(_) => {}
        None => {
            plan.decision_deadline_at = Some(
                now + chrono::Duration::seconds(
                    timing.decision_timeout_secs(settings.decision_timeout_mins),
                ),
            );
        }
    }
}

fn schedule_decision(state: Option<&AppState>, plan: &PmPlanDto, deadline: DateTime<Utc>) {
    let state = state.cloned();
    let plan_id = plan.plan_id.clone();
    tokio::spawn(async move {
        let delay = (deadline - Utc::now()).to_std().unwrap_or_default();
        tokio::time::sleep(delay).await;
        let _guard = lock_plans();
        let Ok(mut plan) = load_plan(&plan_id) else {
            return;
        };
        if !matches!(plan.status.as_str(), "executing" | "needs_fix")
            || plan.decision_deadline_at != Some(deadline)
        {
            return;
        }
        let now = Utc::now();
        if now < deadline {
            schedule_decision(state.as_ref(), &plan, deadline);
            return;
        }
        let mut events = Vec::new();
        check_plan_completion(&mut plan, &get_settings(), now, &mut events);
        if !events.is_empty() {
            let _ = save_plan(state.as_ref(), &mut plan, events);
        }
    });
}

fn schedule_dispatch(state: &AppState, plan_id: &str) {
    let state = state.clone();
    let plan_id = plan_id.to_string();
    tokio::spawn(async move { dispatch_ready_tasks(state, &plan_id).await });
}

fn reserve_task(state: &AppState, plan_id: &str) -> PlanResult<Option<(PmPlanDto, usize)>> {
    let _guard = lock_plans();
    let mut plan = load_plan(plan_id)?;
    if !matches!(plan.status.as_str(), "approved" | "executing") {
        return Ok(None);
    }
    let settings = get_settings();
    let mut events = Vec::new();
    let ready = ready_tasks(&mut plan, &mut events);
    let mut launch = None;
    let previous_deadline = plan.decision_deadline_at;
    if let Some(&idx) = ready.first() {
        let running = store::count_delegated_running_by_root(&plan.root_conversation_id);
        let launching = store::active_pm_plans()
            .iter()
            .filter(|other| other.root_conversation_id == plan.root_conversation_id)
            .any(|other| {
                other
                    .tasks
                    .iter()
                    .any(|task| task.status == "running" && task.task_id.is_empty())
            });
        if running < super::max_active_subagents(&settings) && !launching {
            launch = Some(idx);
            plan.status = "executing".to_string();
            plan.decision_deadline_at = None;
            plan.tasks[idx].status = "running".to_string();
            plan.tasks[idx].error.clear();
        }
    } else {
        check_plan_completion(&mut plan, &settings, Utc::now(), &mut events);
    }
    if launch.is_some() || !events.is_empty() {
        save_plan(Some(state), &mut plan, events)?;
        if let Some(deadline) = plan
            .decision_deadline_at
            .filter(|d| Some(*d) != previous_deadline)
        {
            schedule_decision(Some(state), &plan, deadline);
        }
    }
    Ok(launch.map(|idx| (plan, idx)))
}

/// Task đã được giữ chỗ (`running`, chưa có worker) nhưng khởi chạy lỗi (kể cả bị trần quota 5h chặn): đánh dấu
/// `failed` kèm lý do và trả sự kiện `task_failed` cho điều phối viên. `None` nếu task không còn ở trạng thái đó.
fn record_launch_failure(
    slot: &mut PmPlanTaskDto,
    error: String,
    settings: &DelegationSettings,
    root: &str,
) -> Option<PlanEvent> {
    if slot.status != "running" || !slot.task_id.is_empty() {
        return None;
    }
    slot.status = "failed".to_string();
    slot.failure_kind = super::failure_kind(&error, false, None).to_string();
    slot.error = error;
    let payload = super::failure_payload(
        &slot.title,
        &slot.assigned_model,
        &slot.failure_kind,
        &slot.error,
        &slot.summary,
        &slot.files_modified,
        Vec::new(),
        slot.retries_used,
        false,
        &[],
        settings,
        root,
    );
    Some(task_event("task_failed", slot, payload))
}

pub async fn dispatch_ready_tasks(state: AppState, plan_id: &str) {
    loop {
        let (plan, idx) = match reserve_task(&state, plan_id) {
            Ok(Some(reservation)) => reservation,
            Ok(None) => return,
            Err((_, error)) => {
                tracing::warn!(plan_id, %error, "Không điều phối được kế hoạch PM");
                return;
            }
        };
        let task = &plan.tasks[idx];
        let req = DelegationStartRequest {
            parent_conversation_id: plan.parent_conversation_id.clone(),
            project_path: plan.project_path.clone(),
            title: format!("{} · {}", task.id, task.title),
            prompt: build_task_prompt(&plan, task),
            role: task.role.clone(),
            model: task.assigned_model.clone(),
            preferred_role_hint: task.preferred_role_hint.clone(),
            parent_step_index: 0,
        };
        if let Err((_, error)) = super::start_plan_task(state.clone(), req, plan_id, &task.id).await
        {
            let _guard = lock_plans();
            let Ok(mut current) = load_plan(plan_id) else {
                return;
            };
            let root = current.root_conversation_id.clone();
            let settings = get_settings();
            if let Some(event) =
                record_launch_failure(&mut current.tasks[idx], error, &settings, &root)
            {
                if save_plan(Some(&state), &mut current, vec![event]).is_err() {
                    return;
                }
            }
        }
        // Nếu worker kết thúc ngay lúc khởi tạo, kết quả đã được đồng bộ trước khi đến đây.
        wake_other_plans(&state, &plan.root_conversation_id, plan_id);
    }
}

pub(super) fn bind_plan_worker(
    state: &AppState,
    plan_id: &str,
    plan_task_id: &str,
    row: &store::DelegatedTaskRow,
) -> bool {
    let _guard = lock_plans();
    let Ok(mut plan) = load_plan(plan_id) else {
        return false;
    };
    let Some(task) = plan.tasks.iter_mut().find(|task| task.id == plan_task_id) else {
        return false;
    };
    if plan.status != "executing" || task.status != "running" || !task.task_id.is_empty() {
        return false;
    }
    task.task_id.clone_from(&row.task_id);
    task.child_conversation_id
        .clone_from(&row.child_conversation_id);
    task.assigned_model.clone_from(&row.assigned_model);
    let event = task_event(
        "task_started",
        task,
        json!({ "title": task.title, "model": task.assigned_model }),
    );
    save_plan_with_worker(Some(state), &mut plan, vec![event], Some(row)).is_ok()
}

fn wake_other_plans(state: &AppState, root: &str, exclude: &str) {
    for plan in store::list_pm_plans_for_root(root) {
        if plan.plan_id != exclude && matches!(plan.status.as_str(), "executing" | "approved") {
            schedule_dispatch(state, &plan.plan_id);
        }
    }
}

fn copy_worker_state(
    task: &mut PmPlanTaskDto,
    dto: DelegatedTaskDto,
    retries_used: u32,
    kind: Option<&str>,
    files: &[String],
) {
    if let Some(kind) = kind {
        task.failure_kind = kind.to_string();
    } else if task.status != dto.status {
        task.failure_kind.clear();
    }
    task.status = dto.status;
    task.assigned_model = dto.assigned_model;
    task.child_conversation_id = dto.child_conversation_id;
    task.summary = dto.summary;
    task.error = dto.error;
    task.fallback_attempts = dto.fallback_attempts;
    task.retries_used = retries_used;
    if task.status == "blocked" && task.failure_kind.is_empty() {
        task.failure_kind = "worker_blocked".to_string();
    }
    task.files_modified.extend(dto.files_modified);
    task.files_modified.extend_from_slice(files);
    task.files_modified.sort();
    task.files_modified.dedup();
}

pub fn sync_from_delegated_task(state: &AppState, task_id: &str) {
    sync_worker_result(state, task_id, None, &[]);
}

pub(super) fn sync_worker_result(
    state: &AppState,
    task_id: &str,
    kind: Option<&str>,
    files: &[String],
) {
    let Some(row) = store::delegated_task_by_id(task_id) else {
        return;
    };
    let dto = row_to_dto(row.clone());
    let _guard = lock_plans();
    if !store::delegated_task_by_id(task_id).is_some_and(|fresh| fresh.updated_at == row.updated_at)
    {
        return;
    }
    for mut plan in store::list_pm_plans_for_root(&row.root_conversation_id) {
        if !matches!(plan.status.as_str(), "executing" | "needs_fix") {
            continue;
        }
        let Some(task) = plan.tasks.iter_mut().find(|task| task.task_id == task_id) else {
            continue;
        };
        if matches!(task.status.as_str(), "skipped" | "superseded")
            || task.failure_kind == "dependency_cancelled"
        {
            continue;
        }
        copy_worker_state(task, dto.clone(), row.retries_used, kind, files);
        let _ = save_plan(Some(state), &mut plan, Vec::new());
    }
    wake_other_plans(state, &row.root_conversation_id, "");
}

fn check_retry_limit(retries_used: u32, settings: &DelegationSettings) -> PlanResult<()> {
    if retries_used >= settings.max_task_retries {
        return Err((
            409,
            "Đã hết lượt thử lại, phải thay thế hoặc bỏ qua task.".to_string(),
        ));
    }
    Ok(())
}

pub(super) fn begin_reply(
    state: &AppState,
    row: &store::DelegatedTaskRow,
    model: &str,
) -> PlanResult<store::DelegatedTaskRow> {
    let _guard = lock_plans();
    let settings = get_settings();
    let mut linked = store::list_pm_plans_for_root(&row.root_conversation_id)
        .into_iter()
        .find_map(|plan| {
            let idx = plan
                .tasks
                .iter()
                .position(|task| task.task_id == row.task_id)?;
            Some((plan, idx))
        });
    if let Some((plan, idx)) = &linked {
        check_editable(plan)?;
        if !needs_decision(&plan.tasks[*idx]) {
            return Err((409, "Task không ở trạng thái cần tiếp tục.".to_string()));
        }
    }
    if !matches!(
        row.status.as_str(),
        "failed" | "interrupted" | "blocked" | "cancelled" | "completed"
    ) {
        return Err((409, "Task đang chạy hoặc không thể tiếp tục.".to_string()));
    }
    check_retry_limit(row.retries_used, &settings)?;
    if store::count_delegated_running_by_root(&row.root_conversation_id)
        >= super::max_active_subagents(&settings)
    {
        return Err((
            409,
            "Đã đạt giới hạn task chạy đồng thời. Hãy chờ một task hoàn tất.".to_string(),
        ));
    }
    if !store::resume_delegated_task(row, model) {
        return Err((
            409,
            "Task đã đổi trạng thái trong lúc tiếp tục.".to_string(),
        ));
    }
    if let Some((plan, idx)) = &mut linked {
        let task = &mut plan.tasks[*idx];
        task.status = "running".to_string();
        task.retries_used = row.retries_used + 1;
        task.assigned_model = model.to_string();
        task.priority_rank = priority_rank_of(&settings, model);
        task.error.clear();
        task.failure_kind.clear();
        plan.status = "executing".to_string();
        plan.decision_deadline_at = None;
        if let Err(err) = save_plan(Some(state), plan, Vec::new()) {
            store::rollback_delegated_reply(row);
            return Err(err);
        }
    }
    store::delegated_task_by_id(&row.task_id)
        .ok_or_else(|| (500, "Không đọc lại được task đang tiếp tục.".to_string()))
}

fn task_index(plan: &PmPlanDto, id: &str) -> PlanResult<usize> {
    plan.tasks
        .iter()
        .position(|task| task.id == id.trim())
        .ok_or_else(|| (404, format!("Không tìm thấy task {id}")))
}

fn check_editable(plan: &PmPlanDto) -> PlanResult<()> {
    if plan
        .decision_deadline_at
        .is_some_and(|deadline| deadline <= Utc::now())
    {
        return Err((
            409,
            "Đã hết thời gian chờ quyết định xử lý task.".to_string(),
        ));
    }
    if matches!(plan.status.as_str(), "executing" | "needs_fix") {
        Ok(())
    } else {
        Err((
            409,
            "Kế hoạch không ở trạng thái thực thi hoặc chờ sửa.".to_string(),
        ))
    }
}

fn insert_task(
    plan: &mut PmPlanDto,
    task: PmPlanTaskDto,
    replaces: Option<&str>,
) -> PlanResult<Vec<PlanEvent>> {
    if task.id.is_empty() || plan.tasks.iter().any(|existing| existing.id == task.id) {
        return Err((400, "ID task mới bị trống hoặc trùng lặp.".to_string()));
    }
    let mut tasks = plan.tasks.clone();
    let mut events = Vec::new();
    if let Some(id) = replaces.map(str::trim).filter(|id| !id.is_empty()) {
        let idx = task_index(plan, id)?;
        if !needs_decision(&tasks[idx]) && tasks[idx].status != "blocked" {
            return Err((
                409,
                "Chỉ thay thế được task gặp lỗi hoặc đang bị chặn.".to_string(),
            ));
        }
        let replaced = &mut tasks[idx];
        replaced.status = "superseded".to_string();
        replaced.failure_kind.clear();
        events.push(task_event(
            "task_superseded",
            replaced,
            json!({ "replacementPlanTaskId": task.id }),
        ));
        for existing in &mut tasks {
            for dep in &mut existing.depends_on {
                if dep == id {
                    dep.clone_from(&task.id);
                }
            }
        }
    }
    if tasks.len() >= super::MAX_PLAN_TASKS {
        return Err((
            409,
            format!(
                "Kế hoạch đã có {} task, đạt giới hạn mỗi kế hoạch. Hãy hủy hoặc bỏ qua bớt task trước khi thêm.",
                super::MAX_PLAN_TASKS
            ),
        ));
    }
    if task.depends_on.iter().any(|dep| {
        tasks.iter().any(|t| {
            t.id == *dep && (t.status == "superseded" || t.failure_kind == "dependency_cancelled")
        })
    }) {
        return Err((
            400,
            "Task mới phụ thuộc vào task đã bị hủy hoặc thay thế.".to_string(),
        ));
    }
    tasks.push(task);
    set_waves(&mut tasks)?;
    plan.tasks = tasks;
    Ok(events)
}

pub async fn add_task(
    state: &AppState,
    plan_id: &str,
    task: PmPlanSubmitTask,
    replaces: Option<&str>,
) -> PlanResult<PmPlanDto> {
    let settings = get_settings();
    let id = task.id.trim().to_string();
    let replaces = replaces.map(str::trim).filter(|old| !old.is_empty());
    if replaces.is_some_and(|old| task.depends_on.iter().any(|dep| dep.trim() == old)) {
        return Err((
            400,
            "Task thay thế không thể phụ thuộc vào task bị thay thế.".to_string(),
        ));
    }
    let root = load_plan(plan_id)?.root_conversation_id;
    let task = prepare_task(&settings, &selection_context(&settings, &root), task, id)?;
    {
        let _guard = lock_plans();
        let mut plan = load_plan(plan_id)?;
        check_editable(&plan)?;
        let events = insert_task(&mut plan, task, replaces)?;
        plan.status = "executing".to_string();
        plan.decision_deadline_at = None;
        save_plan(Some(state), &mut plan, events)?;
    }
    dispatch_ready_tasks(state.clone(), plan_id.trim()).await;
    load_plan(plan_id)
}

/// Điều phối viên sửa MỘT task chưa khởi chạy (`planned`) của kế hoạch đang chạy: title, prompt, role,
/// model, scopeFiles, dependsOn, acceptanceCriteria, estimatedComplexity (trường không gửi thì giữ nguyên).
/// Nguyên tử: lỗi (task đã chạy, model bị chặn, `dependsOn` sai/vòng lặp) thì không ghi gì. `reserve_task`
/// đặt `running` dưới cùng khóa `lock_plans` nên không đua với việc giao việc.
pub async fn edit_task(
    state: &AppState,
    plan_id: &str,
    edit: crate::models::PmPlanTaskEdit,
) -> PlanResult<PmPlanDto> {
    let settings = get_settings();
    let root = load_plan(plan_id)?.root_conversation_id;
    let ctx = selection_context(&settings, &root);
    {
        let _guard = lock_plans();
        let mut plan = load_plan(plan_id)?;
        check_editable(&plan)?;
        let id = edit.id.trim().to_string();
        let idx = task_index(&plan, &id)?;
        let before = serde_json::to_value(&plan.tasks[idx]).unwrap_or(Value::Null);
        apply_task_edit(&mut plan.tasks[idx], &edit, &settings, &ctx)?;
        if serde_json::to_value(&plan.tasks[idx]).unwrap_or(Value::Null) == before {
            return Err((400, "Yêu cầu sửa không có thay đổi nào.".to_string()));
        }
        set_waves(&mut plan.tasks)?;
        save_plan(Some(state), &mut plan, Vec::new())?;
    }
    dispatch_ready_tasks(state.clone(), plan_id.trim()).await;
    load_plan(plan_id)
}

fn apply_skip(
    plan: &mut PmPlanDto,
    id: &str,
    reason: &str,
    unblock: bool,
) -> PlanResult<Vec<PlanEvent>> {
    let idx = task_index(plan, id)?;
    let task = &mut plan.tasks[idx];
    if !needs_decision(task) && task.status != "blocked" {
        return Err((
            409,
            "Chỉ bỏ qua được task gặp lỗi hoặc đang bị chặn.".to_string(),
        ));
    }
    task.status = "skipped".to_string();
    task.error = reason.to_string();
    task.failure_kind.clear();
    let mut events = vec![task_event(
        "task_skipped",
        task,
        json!({
            "reason": reason, "unblockDependents": unblock,
        }),
    )];
    if !unblock {
        let mut descendants = BTreeSet::from([task.id.clone()]);
        let mut ordered: Vec<_> = plan.tasks.iter().collect();
        ordered.sort_by_key(|task| task.wave);
        for task in ordered {
            if task.depends_on.iter().any(|dep| descendants.contains(dep)) {
                descendants.insert(task.id.clone());
            }
        }
        cancel_waiting_tasks(
            plan,
            &mut events,
            "Task phụ thuộc vào task đã bị bỏ qua.",
            |task| (is_waiting(task) || task.status == "blocked") && descendants.contains(&task.id),
        );
    }
    Ok(events)
}

pub async fn skip_task(
    state: &AppState,
    plan_id: &str,
    plan_task_id: &str,
    reason: &str,
    unblock_dependents: bool,
) -> PlanResult<PmPlanDto> {
    {
        let _guard = lock_plans();
        let mut plan = load_plan(plan_id)?;
        check_editable(&plan)?;
        let events = apply_skip(&mut plan, plan_task_id, reason.trim(), unblock_dependents)?;
        plan.status = "executing".to_string();
        plan.decision_deadline_at = None;
        save_plan(Some(state), &mut plan, events)?;
    }
    dispatch_ready_tasks(state.clone(), plan_id.trim()).await;
    load_plan(plan_id)
}

fn apply_verification(
    plan: &mut PmPlanDto,
    settings: &DelegationSettings,
    verdict: &str,
    notes: &str,
    failed: &[String],
) -> PlanResult<Vec<PlanEvent>> {
    if plan.status != "verifying" {
        return Err((409, "Kế hoạch không chờ kết quả kiểm chứng.".to_string()));
    }
    let mut events = Vec::new();
    let failed: BTreeSet<_> = failed.iter().map(|id| id.trim()).collect();
    let mut indexes = Vec::new();
    for id in failed {
        let idx = plan
            .tasks
            .iter()
            .position(|task| task.id == id || (!id.is_empty() && task.task_id == id))
            .ok_or_else(|| (400, format!("Task kiểm chứng '{id}' không thuộc kế hoạch.")))?;
        if matches!(plan.tasks[idx].status.as_str(), "skipped" | "superseded") {
            return Err((409, format!("Task '{id}' đã được bỏ qua hoặc thay thế.")));
        }
        indexes.push(idx);
    }
    match verdict {
        "pass" if indexes.is_empty() => close_plan(plan, &mut events, "pass", notes, Vec::new()),
        "pass" => {
            return Err((
                400,
                "Kết quả đạt không thể kèm task kiểm chứng thất bại.".to_string(),
            ))
        }
        "fail" if plan.verify_round >= settings.max_verify_rounds => {
            let failed = indexes
                .into_iter()
                .map(|idx| plan.tasks[idx].id.clone())
                .collect();
            close_plan(plan, &mut events, "unresolved", notes, failed);
        }
        "fail" => {
            plan.status = "needs_fix".to_string();
            plan.decision_deadline_at = Some(
                Utc::now()
                    + chrono::Duration::seconds(
                        knobs::get().decision_timeout_secs(settings.decision_timeout_mins),
                    ),
            );
            for idx in indexes {
                let task = &mut plan.tasks[idx];
                task.status = "failed".to_string();
                task.failure_kind = "verification_failed".to_string();
                task.error = notes.to_string();
            }
        }
        _ => {
            return Err((
                400,
                "Kết quả kiểm chứng phải là pass hoặc fail.".to_string(),
            ))
        }
    }
    Ok(events)
}

pub fn report_verification(
    state: &AppState,
    plan_id: &str,
    verdict: &str,
    notes: &str,
    failed_tasks: &[String],
) -> PlanResult<PmPlanDto> {
    let _guard = lock_plans();
    let mut plan = load_plan(plan_id)?;
    let events = apply_verification(
        &mut plan,
        &get_settings(),
        verdict.trim(),
        notes.trim(),
        failed_tasks,
    )?;
    save_plan(Some(state), &mut plan, events)?;
    if let Some(deadline) = plan.decision_deadline_at {
        schedule_decision(Some(state), &plan, deadline);
    }
    Ok(plan)
}

pub fn cancel_plan(state: &AppState, plan_id: &str, reason: &str) -> PlanResult<PmPlanDto> {
    let (plan, children) = {
        let _guard = lock_plans();
        let mut plan = load_plan(plan_id)?;
        if !matches!(
            plan.status.as_str(),
            "pending_approval" | "approved" | "executing" | "verifying" | "needs_fix"
        ) {
            return Err((409, "Kế hoạch đã kết thúc.".to_string()));
        }
        let failed = failed_tasks(&plan);
        let mut events = Vec::new();
        cancel_waiting_tasks(&mut plan, &mut events, reason, |task| {
            is_waiting(task) || matches!(task.status.as_str(), "running" | "blocked")
        });
        let children: Vec<_> = plan
            .tasks
            .iter()
            .filter(|task| task.status == "cancelled" && !task.child_conversation_id.is_empty())
            .map(|task| (task.task_id.clone(), task.child_conversation_id.clone()))
            .collect();
        close_plan(&mut plan, &mut events, "cancelled", reason, failed);
        save_plan(Some(state), &mut plan, events)?;
        (plan, children)
    };
    // Ngắt từng worker đang chạy: dừng lượt chat VÀ đánh dấu dòng `delegated_tasks` là đã hủy
    for (task_id, child) in children {
        if task_id.is_empty()
            || super::cancel_task(state, crate::models::DelegationCancelRequest { task_id })
                .is_err()
        {
            let _ = chat::stop_chat_turn(state, &child);
        }
    }
    Ok(plan)
}

pub fn reconcile_on_startup() {
    let _guard = lock_plans();
    let settings = get_settings();
    for mut plan in store::active_pm_plans() {
        if plan.status == "needs_fix" {
            let mut events = Vec::new();
            check_plan_completion(&mut plan, &settings, Utc::now(), &mut events);
            if save_plan(None, &mut plan, events).is_ok() {
                if let Some(deadline) = plan.decision_deadline_at {
                    schedule_decision(None, &plan, deadline);
                }
            }
            continue;
        }
        if !matches!(plan.status.as_str(), "executing" | "approved") {
            continue;
        }
        let mut changed = false;
        for task in &mut plan.tasks {
            if task.status != "running" {
                continue;
            }
            if let Some(row) = store::delegated_task_by_id(&task.task_id) {
                let retries = row.retries_used;
                copy_worker_state(task, row_to_dto(row), retries, None, &[]);
            } else {
                task.status = "interrupted".to_string();
                task.error = store::DELEGATED_TASK_RESTART_ERROR.to_string();
            }
            changed = true;
        }
        let mut events = Vec::new();
        if ready_tasks(&mut plan, &mut events).is_empty() {
            check_plan_completion(&mut plan, &settings, Utc::now(), &mut events);
        }
        if (changed || !events.is_empty()) && save_plan(None, &mut plan, events).is_err() {
            continue;
        }
        if let Some(deadline) = plan.decision_deadline_at {
            schedule_decision(None, &plan, deadline);
        }
    }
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
            retries_used: 0,
            failure_kind: String::new(),
            files_modified: vec![],
            user_note: String::new(),
            note_status: String::new(),
            coordinator_reply: String::new(),
        }
    }

    #[test]
    fn legacy_task_json_defaults_the_retry_count() {
        let task: PmPlanTaskDto = serde_json::from_value(json!({
            "id": "a", "title": "Kiểm thử", "role": "worker",
            "prompt": "Chạy kiểm tra", "status": "failed",
        }))
        .unwrap();
        assert_eq!(task.retries_used, 0);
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

    fn mk_plan(tasks: Vec<PmPlanTaskDto>) -> PmPlanDto {
        let mut plan = serde_json::from_value::<PmPlanDto>(json!({
            "planId": "plan-test", "rootConversationId": "root", "parentConversationId": "parent",
            "projectPath": "", "goal": "Chạy kiểm tra", "status": "executing",
            "verificationSteps": ["Kiểm tra kết quả"], "tasks": tasks,
            "createdAt": "", "updatedAt": "",
        }))
        .unwrap();
        set_waves(&mut plan.tasks).unwrap();
        assert_eq!(plan.verify_round, 0);
        plan
    }

    fn failed_plan() -> PmPlanDto {
        let mut failed = mk_task("a", &[]);
        failed.status = "failed".to_string();
        failed.task_id = "worker-a".to_string();
        failed.error = "Hết quota".to_string();
        mk_plan(vec![failed, mk_task("b", &["a"]), mk_task("c", &["b"])])
    }

    #[test]
    fn blocks_dependents_and_runs_independent_tasks_before_requesting_decision() {
        let mut plan = failed_plan();
        plan.tasks.push(mk_task("independent", &[]));
        let mut events = Vec::new();
        assert_eq!(ready_tasks(&mut plan, &mut events), [3]);
        assert_eq!(plan.tasks[1].status, "blocked");
        assert_eq!(plan.tasks[2].status, "blocked");
        assert_eq!(
            events.iter().map(|event| event.0).collect::<Vec<_>>(),
            ["task_blocked", "task_blocked"]
        );
        let now = Utc::now();
        let settings = DelegationSettings::default();
        check_plan_completion(&mut plan, &settings, now, &mut events);
        assert!(plan.decision_deadline_at.is_none());

        plan.tasks[3].status = "completed".to_string();
        events.clear();
        check_plan_completion(&mut plan, &settings, now, &mut events);
        assert_eq!(plan.status, "executing");
        assert_eq!(events[0].0, "decision_required");
        assert_eq!(
            events[0].2["pending"],
            json!([{
                "planTaskId": "a", "taskId": "worker-a", "failureKind": "rate_limit", "error": "Hết quota",
            }])
        );
        let deadline = plan.decision_deadline_at.unwrap();
        assert_eq!(deadline - now, chrono::Duration::minutes(15));
        let mut restored: PmPlanDto =
            serde_json::from_value(serde_json::to_value(plan).unwrap()).unwrap();
        events.clear();
        check_plan_completion(
            &mut restored,
            &settings,
            deadline - chrono::Duration::seconds(1),
            &mut events,
        );
        assert!(events.is_empty());
        check_plan_completion(&mut restored, &settings, deadline, &mut events);
        assert_eq!(restored.status, "unresolved");
        assert_eq!(restored.tasks[1].status, "cancelled");
        assert_eq!(restored.tasks[2].status, "cancelled");
        let closed = events.last().unwrap();
        assert_eq!(closed.0, "plan_closed");
        assert_eq!(closed.2["verdict"], "unresolved");
        assert_eq!(closed.2["failedTasks"], json!(["a"]));
    }

    #[test]
    fn isolated_decision_deadline_uses_seconds_and_survives_reload() {
        let timing = knobs::PmKnobs::read(|name| match name {
            "MUOP_ISOLATED" => Some("1".to_owned()),
            "MUOP_PM_DECISION_TIMEOUT_SECS" => Some("2".to_owned()),
            _ => None,
        });
        let mut plan = failed_plan();
        let mut events = Vec::new();
        assert!(ready_tasks(&mut plan, &mut events).is_empty());
        events.clear();
        let now = Utc::now();
        let settings = DelegationSettings::default();
        check_plan_completion_with_knobs(&mut plan, &settings, now, &mut events, &timing);

        let deadline = now + chrono::Duration::seconds(2);
        assert_eq!(plan.decision_deadline_at, Some(deadline));
        assert_eq!(events[0].0, "decision_required");
        assert_eq!(events[0].2["deadlineAt"], json!(deadline));

        let mut restored = serde_json::from_value(serde_json::to_value(plan).unwrap()).unwrap();
        events.clear();
        check_plan_completion(
            &mut restored,
            &settings,
            now + chrono::Duration::seconds(1),
            &mut events,
        );
        assert_eq!(restored.decision_deadline_at, Some(deadline));
        assert!(events.is_empty());
        check_plan_completion(&mut restored, &settings, deadline, &mut events);
        assert_eq!(restored.status, "unresolved");
        assert_eq!(events.last().unwrap().0, "plan_closed");
    }

    #[test]
    fn keeps_dependents_blocked_while_a_resume_is_running() {
        let mut plan = failed_plan();
        let mut events = Vec::new();
        ready_tasks(&mut plan, &mut events);
        plan.tasks[0].status = "running".to_string();
        assert!(ready_tasks(&mut plan, &mut events).is_empty());
        assert_eq!(plan.tasks[1].status, "blocked");
        plan.tasks[0].status = "completed".to_string();
        assert_eq!(ready_tasks(&mut plan, &mut events), [1]);
    }

    #[test]
    fn adds_tasks_and_reconnects_replaced_dependencies() {
        let mut plan = failed_plan();
        let mut events = Vec::new();
        ready_tasks(&mut plan, &mut events);
        assert!(insert_task(&mut plan, mk_task("d", &[]), None)
            .unwrap()
            .is_empty());
        let events = insert_task(&mut plan, mk_task("replacement", &["d"]), Some("a")).unwrap();
        assert_eq!(events[0].0, "task_superseded");
        assert_eq!(events[0].2["replacementPlanTaskId"], "replacement");
        assert_eq!(plan.tasks[0].status, "superseded");
        assert_eq!(plan.tasks[1].depends_on, ["replacement"]);
        assert_eq!(plan.tasks[1].wave, 2);
        assert_eq!(plan.tasks[2].wave, 3);
    }

    #[test]
    fn add_rejects_duplicate_cycle_and_slots_without_mutation() {
        let mut plan = failed_plan();
        assert_eq!(
            insert_task(&mut plan, mk_task("a", &[]), None)
                .unwrap_err()
                .0,
            400
        );
        assert_eq!(
            insert_task(&mut plan, mk_task("r", &["c"]), Some("a"))
                .unwrap_err()
                .0,
            400
        );
        let before = plan.tasks.len();
        let mut full = plan.clone();
        while full.tasks.len() < crate::delegation::MAX_PLAN_TASKS {
            let id = format!("pad{}", full.tasks.len());
            full.tasks.push(mk_task(&id, &[]));
        }
        assert_eq!(
            insert_task(&mut full, mk_task("extra", &[]), None)
                .unwrap_err()
                .0,
            409
        );
        assert_eq!(full.tasks.len(), crate::delegation::MAX_PLAN_TASKS);
        assert_eq!(plan.tasks.len(), before);
        assert_eq!(plan.tasks[0].status, "failed");
        assert_eq!(plan.tasks[1].depends_on, ["a"]);
    }

    #[test]
    fn skip_can_unblock_or_cancel_the_dependent_branch() {
        for unblock in [true, false] {
            let mut plan = failed_plan();
            let mut events = Vec::new();
            ready_tasks(&mut plan, &mut events);
            let mut events = apply_skip(&mut plan, "a", "Bỏ qua phần tùy chọn", unblock).unwrap();
            assert_eq!(events[0].0, "task_skipped");
            assert_eq!(plan.tasks[0].status, "skipped");
            let ready = ready_tasks(&mut plan, &mut events);
            if unblock {
                assert_eq!(ready, [1]);
                assert_eq!(events.len(), 1);
            } else {
                assert!(ready.is_empty());
                assert_eq!(events.len(), 3);
                assert!(plan.tasks[1..]
                    .iter()
                    .all(|task| task.status == "cancelled"));
                check_plan_completion(
                    &mut plan,
                    &DelegationSettings::default(),
                    Utc::now(),
                    &mut events,
                );
                assert_eq!(plan.status, "verifying");
                assert_eq!(events.last().unwrap().0, "verify_requested");
            }
        }
    }

    #[test]
    fn needs_fix_without_action_gets_deadline_then_closes_unresolved() {
        let mut a = mk_task("a", &[]);
        a.status = "skipped".to_string();
        let mut plan = mk_plan(vec![a]);
        plan.status = "verifying".to_string();
        let settings = get_settings();
        // PM báo fail nhưng không nêu task lỗi nào: vẫn phải có hạn, không kẹt vĩnh viễn
        apply_verification(&mut plan, &settings, "fail", "Không chạy được", &[]).unwrap();
        assert_eq!(plan.status, "needs_fix");
        let deadline = plan.decision_deadline_at.expect("needs_fix có hạn");

        let mut events = Vec::new();
        check_plan_completion(
            &mut plan,
            &settings,
            deadline - chrono::Duration::seconds(1),
            &mut events,
        );
        assert_eq!(plan.status, "needs_fix");
        assert!(events.is_empty());

        check_plan_completion(&mut plan, &settings, deadline, &mut events);
        assert_eq!(plan.status, "unresolved");
        assert_eq!(events[0].0, "plan_closed");

        // Kế hoạch cũ đã kẹt (chưa có hạn) được đặt hạn khi đối soát
        let mut stuck = mk_plan(vec![]);
        stuck.status = "needs_fix".to_string();
        stuck.decision_deadline_at = None;
        let mut events = Vec::new();
        check_plan_completion(&mut stuck, &settings, Utc::now(), &mut events);
        assert_eq!(stuck.status, "needs_fix");
        assert!(stuck.decision_deadline_at.is_some());
    }

    #[test]
    fn verification_requests_aggregate_files_and_close_on_pass_or_round_limit() {
        let mut a = mk_task("a", &[]);
        a.status = "completed".to_string();
        a.summary = "Đã cập nhật".to_string();
        a.files_modified = vec!["b.rs".to_string(), "b.rs".to_string()];
        let mut b = mk_task("b", &[]);
        b.status = "completed".to_string();
        b.files_modified = vec!["a.rs".to_string()];
        let mut plan = mk_plan(vec![a, b]);
        let settings = DelegationSettings {
            max_verify_rounds: 2,
            ..Default::default()
        };
        let mut events = Vec::new();
        check_plan_completion(&mut plan, &settings, Utc::now(), &mut events);
        assert_eq!(plan.status, "verifying");
        assert_eq!(events[0].0, "verify_requested");
        assert_eq!(events[0].2["round"], 1);
        assert_eq!(events[0].2["maxVerifyRounds"], 2);
        assert_eq!(events[0].2["filesModified"], json!(["a.rs", "b.rs"]));
        assert_eq!(
            events[0].2["verificationSteps"],
            json!(["Kiểm tra kết quả"])
        );
        assert_eq!(events[0].2["tasks"][0]["summary"], "Đã cập nhật");

        let mut passing = plan.clone();
        let closed =
            apply_verification(&mut passing, &settings, "pass", "Đã kiểm tra", &[]).unwrap();
        assert_eq!(passing.status, "completed");
        assert_eq!(closed[0].2["verdict"], "pass");

        let failed = ["a".to_string()];
        assert!(
            apply_verification(&mut plan, &settings, "fail", "Cần sửa", &failed)
                .unwrap()
                .is_empty()
        );
        assert_eq!(plan.status, "needs_fix");
        assert!(needs_decision(&plan.tasks[0]));
        assert_eq!(plan.tasks[0].failure_kind, "verification_failed");
        plan.tasks[0].status = "completed".to_string();
        plan.tasks[0].failure_kind.clear();
        plan.status = "executing".to_string();
        check_plan_completion(&mut plan, &settings, Utc::now(), &mut events);
        assert_eq!(plan.verify_round, 2);
        let closed = apply_verification(&mut plan, &settings, "fail", "Vẫn lỗi", &failed).unwrap();
        assert_eq!(plan.status, "unresolved");
        assert_eq!(closed[0].2["failedTasks"], json!(["a"]));
        assert_eq!(closed[0].2["verdict"], "unresolved");
    }

    #[test]
    fn rejects_resume_at_the_retry_cap() {
        let settings = DelegationSettings::default();
        assert!(check_retry_limit(1, &settings).is_ok());
        assert_eq!(check_retry_limit(2, &settings).unwrap_err().0, 409);
        let settings = DelegationSettings {
            max_task_retries: 0,
            ..settings
        };
        assert_eq!(check_retry_limit(0, &settings).unwrap_err().0, 409);
    }

    fn ceiling_rule(model: &str) -> crate::models::DelegationModelRule {
        crate::models::DelegationModelRule {
            model: model.into(),
            enabled: true,
            role_hint: String::new(),
            max_concurrent: 2,
            skip_when_quota_below_pct: None,
            complexities: Vec::new(),
        }
    }

    #[test]
    fn launch_blocked_by_quota_ceiling_fails_task_blocks_dependents_and_requests_decision() {
        use super::super::quota_guard::{CeilingState, CEILING_ERROR_MARK};
        let settings = DelegationSettings {
            enabled: true,
            models: vec![
                ceiling_rule("claude-cli:claude-haiku-5-5-low"),
                ceiling_rule("claude-cli:claude-sonnet-5-5-low"),
                ceiling_rule("codex:gpt-6-sol-low"),
            ],
            ..Default::default()
        };
        let ctx = selector::SelectionContext {
            coordinator_model: "claude-cli:claude-opus-5-5-high".into(),
            requested_model: "claude-cli:claude-haiku-5-5-low".into(),
            ceiling: CeilingState {
                ceiling_pct: 20,
                remaining_pct: Some(15),
            },
            ..Default::default()
        };
        // Bước khởi chạy: model đã gán bị chặn -> 409, không chọn lại model.
        let (code, error) = super::super::reject_blocked_requested_model(&ctx).unwrap_err();
        assert_eq!(code, 409);
        assert!(error.contains(CEILING_ERROR_MARK), "{error}");

        // Task đã được giữ chỗ (running, chưa có worker) rồi khởi chạy lỗi.
        let mut a = mk_task("a", &[]);
        a.assigned_model = "claude-cli:claude-haiku-5-5-low".into();
        a.status = "running".into();
        let mut plan = mk_plan(vec![a, mk_task("b", &["a"]), mk_task("c", &["b"])]);
        plan.status = "executing".into();
        let event =
            record_launch_failure(&mut plan.tasks[0], error.clone(), &settings, "").unwrap();
        assert_eq!(event.0, "task_failed");
        assert!(
            event.1.is_empty(),
            "task chưa có worker nên không có taskId"
        );
        let payload = &event.2;
        assert_eq!(payload["failureKind"], "quota_ceiling");
        assert_eq!(payload["error"], json!(error));
        assert_eq!(payload["options"], json!(["replace", "skip", "cancel"]));
        assert!(payload["quotaHint"]
            .as_str()
            .unwrap()
            .contains("delegate_quota"));
        assert_eq!(payload["suggestedModels"], json!(["codex:gpt-6-sol-low"]));
        assert_eq!(plan.tasks[0].status, "failed");
        assert_eq!(plan.tasks[0].failure_kind, "quota_ceiling");
        assert!(plan.tasks[0].task_id.is_empty());
        // Gọi lần hai (task không còn running) thì bỏ qua, không phát thêm sự kiện.
        assert!(record_launch_failure(&mut plan.tasks[0], "x".into(), &settings, "").is_none());

        // Phụ thuộc chuyển blocked, rồi kế hoạch xin quyết định (không bị treo).
        let mut events = Vec::new();
        assert!(ready_tasks(&mut plan, &mut events).is_empty());
        assert_eq!(plan.tasks[1].status, "blocked");
        assert_eq!(plan.tasks[2].status, "blocked");
        assert_eq!(
            events.iter().map(|e| e.0).collect::<Vec<_>>(),
            ["task_blocked", "task_blocked"]
        );
        events.clear();
        check_plan_completion(&mut plan, &settings, Utc::now(), &mut events);
        assert_eq!(events[0].0, "decision_required");
        assert_eq!(
            events[0].2["pending"],
            json!([{
                "planTaskId": "a", "taskId": "", "failureKind": "quota_ceiling", "error": error,
            }])
        );
    }

    #[test]
    fn prepare_task_rejects_explicit_models_blocked_by_the_quota_ceiling() {
        use super::super::quota_guard::CeilingState;
        let settings = DelegationSettings {
            models: vec![
                crate::models::DelegationModelRule {
                    model: "claude-cli:claude-haiku-5-5-low".into(),
                    enabled: true,
                    role_hint: String::new(),
                    max_concurrent: 2,
                    skip_when_quota_below_pct: None,
                    complexities: Vec::new(),
                },
                crate::models::DelegationModelRule {
                    model: "codex:gpt-6-sol-low".into(),
                    enabled: true,
                    role_hint: String::new(),
                    max_concurrent: 2,
                    skip_when_quota_below_pct: None,
                    complexities: Vec::new(),
                },
            ],
            ..Default::default()
        };
        let ctx = selector::SelectionContext {
            coordinator_model: "claude-cli:claude-opus-5-5-high".into(),
            ceiling: CeilingState {
                ceiling_pct: 20,
                remaining_pct: Some(15),
            },
            ..Default::default()
        };
        let input = |model: &str| PmPlanSubmitTask {
            id: "T1".into(),
            title: "Việc".into(),
            role: String::new(),
            preferred_role_hint: String::new(),
            model: model.into(),
            scope_files: Vec::new(),
            depends_on: Vec::new(),
            prompt: "Làm".into(),
            acceptance_criteria: Vec::new(),
            estimated_complexity: String::new(),
        };
        let (code, error) = prepare_task(
            &settings,
            &ctx,
            input("claude-cli:claude-haiku-5-5-low"),
            "T1".into(),
        )
        .unwrap_err();
        assert_eq!(code, 409);
        assert!(
            error.contains("bị chặn") && error.contains("quota 5h còn lại 15% < mức tối thiểu 20%")
        );
        // Để trống: bị từ chối, điều phối viên phải tự chọn model
        let (code, error) = prepare_task(&settings, &ctx, input(""), "T1".into()).unwrap_err();
        assert_eq!(code, 400);
        assert!(error.contains("thiếu `model`"));
        // Model của CLI khác không bị chặn
        let task =
            prepare_task(&settings, &ctx, input("codex:gpt-6-sol-low"), "T1".into()).unwrap();
        assert_eq!(task.assigned_model, "codex:gpt-6-sol-low");
        // Còn 72% >= mức tối thiểu 20%: chỉ định rõ model cùng CLI không bị chặn
        let ctx_ok = selector::SelectionContext {
            ceiling: CeilingState {
                ceiling_pct: 20,
                remaining_pct: Some(72),
            },
            ..ctx
        };
        let task_ok = prepare_task(
            &settings,
            &ctx_ok,
            input("claude-cli:claude-haiku-5-5-low"),
            "T1".into(),
        )
        .unwrap();
        assert_eq!(task_ok.assigned_model, "claude-cli:claude-haiku-5-5-low");
    }

    fn pending_plan() -> PmPlanDto {
        let mut plan = mk_plan(vec![
            mk_task("T1", &[]),
            mk_task("T2", &["T1"]),
            mk_task("T3", &["T2"]),
        ]);
        plan.status = "pending_approval".to_string();
        plan
    }

    fn edit(json: Value) -> PmPlanEditRequest {
        let mut value = json;
        value["planId"] = json!("plan-test");
        serde_json::from_value(value).unwrap()
    }

    fn open_settings() -> DelegationSettings {
        DelegationSettings {
            enabled: true,
            ..Default::default()
        }
    }

    fn snapshot(plan: &PmPlanDto) -> Value {
        serde_json::to_value(plan).unwrap()
    }

    #[test]
    fn legacy_plan_json_defaults_the_revision_fields() {
        let plan = mk_plan(vec![mk_task("T1", &[])]);
        assert_eq!(plan.revision, 0);
        assert!(!plan.revision_requested);
        assert!(plan.tasks[0].user_note.is_empty());
        assert!(plan.tasks[0].note_status.is_empty());
        assert!(plan.tasks[0].coordinator_reply.is_empty());
    }

    #[test]
    fn notes_are_set_trimmed_clipped_and_cleared() {
        let mut plan = pending_plan();
        apply_note(&mut plan, "T2", "  Dùng sqlx  ").unwrap();
        assert_eq!(plan.tasks[1].user_note, "Dùng sqlx");
        assert_eq!(plan.tasks[1].note_status, "open");

        apply_note(&mut plan, "T2", &"ế".repeat(MAX_NOTE_CHARS + 50)).unwrap();
        assert_eq!(plan.tasks[1].user_note.chars().count(), MAX_NOTE_CHARS);

        plan.tasks[1].coordinator_reply = "Đã sửa".to_string();
        apply_note(&mut plan, "T2", "   ").unwrap();
        assert!(plan.tasks[1].user_note.is_empty());
        assert!(plan.tasks[1].note_status.is_empty());
        assert!(plan.tasks[1].coordinator_reply.is_empty());

        assert_eq!(apply_note(&mut plan, "nope", "x").unwrap_err().0, 404);
        plan.status = "executing".to_string();
        assert_eq!(apply_note(&mut plan, "T1", "x").unwrap_err().0, 409);
    }

    #[test]
    fn revision_request_needs_a_note_and_collects_open_notes() {
        let mut plan = pending_plan();
        let before = snapshot(&plan);
        assert_eq!(revision_event(&mut plan, "  ").unwrap_err().0, 400);
        assert_eq!(snapshot(&plan), before, "lỗi không được đổi dữ liệu");

        apply_note(&mut plan, "T3", "Thêm bước kiểm thử").unwrap();
        let (kind, task_id, payload) = revision_event(&mut plan, "Rút gọn").unwrap();
        assert_eq!(kind, "plan_revision_requested");
        assert!(task_id.is_empty());
        assert!(plan.revision_requested);
        assert_eq!(payload["revision"], 0);
        assert_eq!(payload["generalNote"], "Rút gọn");
        assert_eq!(payload["notes"][0]["planTaskId"], "T3");
        assert_eq!(payload["notes"][0]["note"], "Thêm bước kiểm thử");

        let mut only_general = pending_plan();
        assert!(revision_event(&mut only_general, "Làm gọn hơn").is_ok());
        let mut running = pending_plan();
        running.status = "executing".to_string();
        assert_eq!(revision_event(&mut running, "x").unwrap_err().0, 409);
    }

    #[test]
    fn valid_edit_updates_adds_removes_and_answers_notes() {
        let mut plan = pending_plan();
        apply_note(&mut plan, "T2", "Đừng đụng vào schema").unwrap();
        plan.revision_requested = true;
        let req = edit(json!({
            "goal": "Mục tiêu mới",
            "verificationSteps": ["cargo test"],
            "tasks": [
                {"id": "T2", "title": "Sửa T2", "dependsOn": [], "model": "codex:x-low"},
                {"id": "T4", "title": "Mới", "prompt": "Làm T4", "dependsOn": ["T2"], "model": "codex:x-low"},
                {"id": "T3", "dependsOn": ["T4"]},
            ],
            "removeTaskIds": ["T1"],
            "replies": [{"planTaskId": "T2", "reply": "Giữ nguyên schema"}],
        }));
        let (next, changed) =
            apply_edit(&plan, &req, &open_settings(), &Default::default()).unwrap();
        assert_eq!(next.revision, 1);
        assert!(!next.revision_requested);
        assert_eq!(next.goal, "Mục tiêu mới");
        let ids: Vec<_> = next.tasks.iter().map(|t| t.id.as_str()).collect();
        assert_eq!(ids, ["T2", "T3", "T4"]);
        let t2 = &next.tasks[0];
        assert_eq!(t2.title, "Sửa T2");
        assert_eq!(t2.assigned_model, "codex:x-low");
        assert_eq!(t2.note_status, "addressed");
        assert_eq!(t2.coordinator_reply, "Giữ nguyên schema");
        assert_eq!(t2.user_note, "Đừng đụng vào schema");
        assert_eq!(
            next.tasks.iter().map(|t| t.wave).collect::<Vec<_>>(),
            [0, 2, 1]
        );
        for expected in [
            "goal",
            "verificationSteps",
            "task:T2",
            "task+:T4",
            "task:T3",
            "task-:T1",
            "reply:T2",
        ] {
            assert!(
                changed.iter().any(|c| c == expected),
                "thiếu {expected}: {changed:?}"
            );
        }
        // Bản gốc không bị đổi.
        assert_eq!(plan.revision, 0);
        assert_eq!(plan.tasks.len(), 3);
    }

    #[test]
    fn invalid_edits_are_rejected_and_leave_the_plan_untouched() {
        let plan = pending_plan();
        let before = snapshot(&plan);
        let settings = open_settings();
        let ctx = Default::default();
        let cases = [
            (json!({}), 400),
            (json!({"goal": " "}), 400),
            // vòng phụ thuộc
            (json!({"tasks": [{"id": "T1", "dependsOn": ["T3"]}]}), 400),
            // phụ thuộc không tồn tại
            (json!({"tasks": [{"id": "T1", "dependsOn": ["T99"]}]}), 400),
            // task mới thiếu title/prompt
            (json!({"tasks": [{"id": "T9"}]}), 400),
            // trùng id trong yêu cầu
            (
                json!({"tasks": [{"id": "T1", "title": "a"}, {"id": "T1", "title": "b"}]}),
                400,
            ),
            // xóa task còn bị phụ thuộc
            (json!({"removeTaskIds": ["T2"]}), 400),
            // xóa task không tồn tại
            (json!({"removeTaskIds": ["T9"]}), 404),
            // vừa xóa vừa sửa
            (
                json!({"removeTaskIds": ["T3"], "tasks": [{"id": "T3", "title": "x"}]}),
                400,
            ),
            // xóa hết
            (json!({"removeTaskIds": ["T1", "T2", "T3"]}), 400),
            // phản hồi cho task không có / rỗng
            (
                json!({"replies": [{"planTaskId": "T9", "reply": "x"}]}),
                404,
            ),
            (
                json!({"replies": [{"planTaskId": "T1", "reply": " "}]}),
                400,
            ),
            // một thay đổi hợp lệ đi kèm một thay đổi lỗi: không được ghi nửa chừng
            (
                json!({"goal": "Mới", "tasks": [{"id": "T1", "dependsOn": ["T3"]}]}),
                400,
            ),
        ];
        for (body, code) in cases {
            let err = apply_edit(&plan, &edit(body.clone()), &settings, &ctx).unwrap_err();
            assert_eq!(err.0, code, "{body}: {}", err.1);
            assert_eq!(snapshot(&plan), before);
        }

        let mut running = pending_plan();
        running.status = "executing".to_string();
        let err = apply_edit(&running, &edit(json!({"goal": "x"})), &settings, &ctx).unwrap_err();
        assert_eq!(err.0, 409);

        let mut started = pending_plan();
        started.tasks[0].status = "running".to_string();
        let err = apply_edit(
            &started,
            &edit(json!({"tasks": [{"id": "T1", "title": "x"}]})),
            &settings,
            &ctx,
        )
        .unwrap_err();
        assert_eq!(err.0, 409);
    }

    #[test]
    fn edit_rejects_more_tasks_than_the_plan_limit() {
        let plan = pending_plan();
        let tasks: Vec<_> = (0..super::super::MAX_PLAN_TASKS)
            .map(|i| json!({"id": format!("N{i}"), "title": "n", "prompt": "p", "model": "codex:x-low"}))
            .collect();
        let err = apply_edit(
            &plan,
            &edit(json!({"tasks": tasks})),
            &open_settings(),
            &Default::default(),
        )
        .unwrap_err();
        assert_eq!(err.0, 409);
        assert!(err.1.contains("vượt giới hạn"));
    }

    #[test]
    fn edit_blocked_by_the_quota_floor_is_a_409_and_changes_nothing() {
        use super::super::quota_guard::CeilingState;
        let plan = pending_plan();
        let before = snapshot(&plan);
        let ctx = selector::SelectionContext {
            coordinator_model: "claude-cli:claude-haiku-5-5-low".to_string(),
            ceiling: CeilingState {
                ceiling_pct: 20,
                remaining_pct: Some(15),
            },
            ..Default::default()
        };
        let settings = open_settings();
        for body in [
            json!({"tasks": [{"id": "T1", "model": "claude-cli:claude-sonnet-5-5"}]}),
            json!({"tasks": [{"id": "T5", "title": "m", "prompt": "p", "model": "claude-cli:claude-sonnet-5-5"}]}),
        ] {
            let err = apply_edit(&plan, &edit(body), &settings, &ctx).unwrap_err();
            assert_eq!(err.0, 409);
            assert!(err.1.contains("bị chặn"), "{}", err.1);
        }
        assert_eq!(snapshot(&plan), before);
        // Model của CLI khác không bị chặn.
        let ok = edit(json!({"tasks": [{"id": "T1", "model": "codex:gpt-6-low"}]}));
        assert!(apply_edit(&plan, &ok, &settings, &ctx).is_ok());
    }

    #[test]
    fn revision_events_have_the_right_wake_semantics() {
        // Danh sách kind hợp lệ của nhật ký phải có hai loại mới; chỉ yêu cầu sửa mới đánh thức.
        let parent = format!("rev-parent-{}", Uuid::new_v4());
        let _cleanup = Cleanup(parent.clone());
        for kind in ["plan_revision_requested", "plan_revised"] {
            assert!(
                store::pm_event_append(&parent, "plan-x", kind, "", json!({})).is_some(),
                "{kind} bị nhật ký từ chối"
            );
        }
        let kinds: Vec<_> = store::pm_events_after(&parent, 0, 10)
            .into_iter()
            .map(|e| e.kind)
            .collect();
        assert_eq!(kinds, ["plan_revision_requested", "plan_revised"]);
    }

    struct Cleanup(String);
    impl Drop for Cleanup {
        fn drop(&mut self) {
            let _ = store::delete_pm_data_for_root(&self.0, &[]);
        }
    }

    #[test]
    fn tester_prompt_includes_tester_rules_and_coder_prompt_stays_standard() {
        let plan = mk_plan(vec![mk_task("T1", &[])]);
        for (role, hint) in [
            ("tester", ""),
            ("TEST", ""),
            ("qa", ""),
            ("Review", ""),
            ("worker", "api-tester"),
        ] {
            let mut task = mk_task("T-test", &[]);
            task.role = role.to_string();
            task.preferred_role_hint = hint.to_string();
            let prompt = build_task_prompt(&plan, &task);
            assert!(
                prompt.contains("KHÔNG sửa mã nguồn sản xuất"),
                "role={role}, hint={hint}: {prompt}"
            );
            assert!(prompt.contains("KHÔNG tự vá"), "{prompt}");
            assert!(prompt.contains("status: \"failed\""), "{prompt}");
            assert!(prompt.contains("recommendations"), "{prompt}");
            assert!(prompt.contains("checks"), "{prompt}");
            assert!(prompt.contains("\"recommendations\":[]"), "{prompt}");
        }

        for (role, hint) in [("coder", "coder"), ("backend", "backend")] {
            let mut task = mk_task("T-code", &[]);
            task.role = role.to_string();
            task.preferred_role_hint = hint.to_string();
            let prompt = build_task_prompt(&plan, &task);
            assert!(
                !prompt.contains("KHÔNG sửa mã nguồn sản xuất"),
                "role={role} không được có quy tắc tester: {prompt}"
            );
            assert!(!prompt.contains("KHÔNG tự vá"), "{prompt}");
            assert!(prompt.contains("Chỉ sửa trong phạm vi file trên."));
        }
    }

    #[test]
    fn fix_and_retest_replaces_failed_tester_in_dependency_order() {
        let mut tester = mk_task("T-test", &[]);
        tester.role = "tester".to_string();
        tester.status = "failed".to_string();
        tester.failure_kind = "test_failed".to_string();
        tester.task_id = "dt-tester-1".to_string();
        tester.error = "src/calc.rs:12 expected 4 got 5".to_string();
        let dep = mk_task("T-dep", &["T-test"]);
        let mut plan = mk_plan(vec![tester, dep]);

        let mut events = Vec::new();
        assert!(ready_tasks(&mut plan, &mut events).is_empty());
        assert_eq!(plan.tasks[1].status, "blocked");
        assert_eq!(events[0].0, "task_blocked");

        events.clear();
        let settings = DelegationSettings::default();
        check_plan_completion(&mut plan, &settings, Utc::now(), &mut events);
        assert_eq!(events[0].0, "decision_required");
        assert_eq!(events[0].2["pending"][0]["failureKind"], "test_failed");

        // Thêm task sửa lỗi trước, rồi thêm tester mới phụ thuộc task sửa lỗi và thay T-test.
        let mut fix = mk_task("T-fix", &[]);
        fix.role = "coder".to_string();
        assert!(insert_task(&mut plan, fix, None).unwrap().is_empty());

        // Tạo vòng lặp phụ thuộc (T-bad phụ thuộc T-dep, thay T-test): từ chối, không sửa plan.
        let before = snapshot(&plan);
        let cycle = mk_task("T-bad", &["T-dep"]);
        assert_eq!(
            insert_task(&mut plan, cycle, Some("T-test")).unwrap_err().0,
            400
        );
        assert_eq!(snapshot(&plan), before);

        let mut retest = mk_task("T-retest", &["T-fix"]);
        retest.role = "tester".to_string();
        let ev = insert_task(&mut plan, retest, Some("T-test")).unwrap();
        assert_eq!(ev[0].0, "task_superseded");
        assert_eq!(ev[0].2["replacementPlanTaskId"], "T-retest");
        assert_eq!(plan.tasks[0].status, "superseded");
        assert_eq!(plan.tasks[1].depends_on, ["T-retest"]);
        assert_eq!(
            plan.tasks
                .iter()
                .map(|t| (t.id.as_str(), t.wave))
                .collect::<Vec<_>>(),
            [("T-test", 0), ("T-dep", 2), ("T-fix", 0), ("T-retest", 1)]
        );

        // Chỉ T-fix sẵn sàng trước; T-retest chỉ chạy sau khi T-fix xong; T-dep chỉ chạy sau T-retest.
        events.clear();
        assert_eq!(ready_tasks(&mut plan, &mut events), [2]);
        plan.tasks[2].status = "running".to_string();
        assert!(ready_tasks(&mut plan, &mut events).is_empty());
        plan.tasks[2].status = "completed".to_string();
        assert_eq!(ready_tasks(&mut plan, &mut events), [3]);
        plan.tasks[3].status = "completed".to_string();
        assert_eq!(ready_tasks(&mut plan, &mut events), [1]);
        plan.tasks[1].status = "completed".to_string();

        events.clear();
        check_plan_completion(&mut plan, &settings, Utc::now(), &mut events);
        assert_eq!(plan.status, "verifying");
        assert_eq!(events[0].0, "verify_requested");
    }
}
