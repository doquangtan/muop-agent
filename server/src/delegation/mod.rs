//! Module điều phối đa model (PM Mode & Delegation):
//! - Model chính bật PM Mode sẽ được tiêm ngữ cảnh delta (`context.rs`) chứa bảng model priority,
//!   giới hạn `maxDepth` / `maxSubagents` và hướng dẫn gọi MCP tool `delegate_*`.
//! - Giao việc thông qua `chat::start_chat_turn_attempt` nên hỗ trợ cả Claude (`claude-cli:*`) và agy (`agy:*`).
//! - Conversation con được lưu trong `delegated_tasks` (không ghi vào `hidden_conversations`),
//!   ẩn khỏi sidebar và gắn thành `SubagentLane` trong Agent map.

pub mod context;
pub mod lanes;
pub mod plan;
pub mod selector;

use crate::chat::{self, AppState};
use crate::infra::store::{self, DelegatedTaskRow};
use crate::models::{
    ChatSendRequest, DelegatedTaskDto, DelegationCancelRequest, DelegationReplyRequest,
    DelegationSettings, DelegationStartRequest, PmModeStatusDto,
};
use chrono::Utc;
use serde_json::json;
use std::collections::{HashMap, HashSet};
use std::sync::{Mutex, OnceLock};
use uuid::Uuid;

/// Mã tạm đặt vào ngữ cảnh PM của lượt đầu conversation mới (chưa có ID thật).
/// Lượt agy thay bằng cascade id ngay trước khi gửi (`agy_cascade::start`); lượt Claude đã cấp UUID
/// trước (`--session-id`) nên không dùng tới mã này.
pub const PENDING_NEW_CONV_ID: &str = "__MUOP_NEW_CONV__";

/// Conversation chưa có ID thật: rỗng, `new`, `sim-*` hoặc mã tạm `PENDING_NEW_CONV_ID`.
pub fn is_placeholder_conv_id(id: &str) -> bool {
    let t = id.trim();
    t.is_empty() || t == "new" || t.starts_with("sim-") || t == PENDING_NEW_CONV_ID
}

/// Bộ nhớ đệm `child_conversation_id -> root_conversation_id` để chặn rò rỉ `session:update` /
/// `chat:stream` ngay cả TRƯỚC khi dòng `delegated_tasks` kịp ghi xong xuống SQLite.
fn pending_child_roots() -> &'static Mutex<HashMap<String, String>> {
    static MAP: OnceLock<Mutex<HashMap<String, String>>> = OnceLock::new();
    MAP.get_or_init(|| Mutex::new(HashMap::new()))
}

pub fn register_child_mapping(child_id: &str, root_id: &str) {
    let cid = child_id.trim();
    let rid = root_id.trim();
    if cid.is_empty() || rid.is_empty() || cid == rid {
        return;
    }
    if let Ok(mut map) = pending_child_roots().lock() {
        map.insert(cid.to_string(), rid.to_string());
    }
}

/// Trả về `root_conversation_id` nếu `id` là sub-agent được giao việc (tra cả bộ nhớ đệm lẫn SQLite).
pub fn root_for_delegated_child(id: &str) -> Option<String> {
    let clean = id.trim();
    if clean.is_empty() {
        return None;
    }
    if let Ok(map) = pending_child_roots().lock() {
        if let Some(root) = map.get(clean) {
            return Some(root.clone());
        }
    }
    store::delegated_task_by_child(clean).map(|t| t.root_conversation_id)
}

pub fn is_delegated_child(id: &str) -> bool {
    root_for_delegated_child(id).is_some()
}

pub use context::strip_pm_context;
pub use lanes::build_delegated_lanes;

/// Đọc và kẹp các giới hạn an toàn cho cấu hình điều phối.
pub fn sanitize_settings(mut s: DelegationSettings) -> DelegationSettings {
    s.max_depth = s.max_depth.clamp(1, 4);
    s.max_subagents = s.max_subagents.clamp(1, 100);
    s.max_concurrent_total = s.max_concurrent_total.clamp(1, 20);
    s.default_timeout_secs = s.default_timeout_secs.clamp(30, 3600);
    let mut seen = HashSet::new();
    s.models.retain_mut(|r| {
        r.model = r.model.trim().to_string();
        r.role_hint = r.role_hint.trim().to_string();
        r.max_concurrent = r.max_concurrent.clamp(1, 10);
        r.skip_when_quota_below_pct = r.skip_when_quota_below_pct.map(|v| v.clamp(1, 100));
        !r.model.is_empty() && seen.insert(r.model.clone())
    });
    s
}

pub fn get_settings() -> DelegationSettings {
    sanitize_settings(store::delegation_settings())
}

pub fn save_settings(settings: DelegationSettings) -> Result<DelegationSettings, String> {
    let clean = sanitize_settings(settings);
    if !store::set_delegation_settings(&clean) {
        return Err("Không lưu được cấu hình điều phối vào SQLite".to_string());
    }
    Ok(clean)
}

/// Bản đồ quota còn lại (0..=100) theo bucket/model id lấy từ cache quota hiện có (không chặn mạng).
pub fn current_quota_pct_map() -> HashMap<String, u8> {
    let mut out = HashMap::new();
    let snap = crate::scanner::quota_snapshot(false);
    for report in [snap.agy, snap.claude] {
        for g in report.groups {
            for b in g.buckets {
                if !b.bucket_id.is_empty() {
                    let pct = b.remaining_percent.clamp(0.0, 100.0).round() as u8;
                    out.insert(b.bucket_id.clone(), pct);
                }
            }
        }
    }
    out
}

pub fn running_by_model_map(settings: &DelegationSettings) -> HashMap<String, u32> {
    let mut out = HashMap::new();
    for r in &settings.models {
        let c = store::count_delegated_running_by_model(&r.model);
        if c > 0 {
            out.insert(r.model.clone(), c);
        }
    }
    out
}

fn resolve_root_and_depth(conversation_id: &str) -> (String, u8) {
    if let Some(task) = store::delegated_task_by_child(conversation_id) {
        return (task.root_conversation_id, task.depth);
    }
    let root = chat::thread::root_of(conversation_id);
    (root, 0)
}

pub fn pm_mode_status(conversation_id: &str) -> PmModeStatusDto {
    let settings = get_settings();
    let cid = conversation_id.trim();
    let (root_id, depth) = if cid.is_empty() {
        (String::new(), 0)
    } else {
        resolve_root_and_depth(cid)
    };
    let enabled = if cid.is_empty() {
        false
    } else {
        store::pm_state(&root_id)
            .or_else(|| store::pm_state(cid))
            .is_some_and(|s| s.enabled)
    };
    let used = if root_id.is_empty() {
        0
    } else {
        store::count_delegated_by_root(&root_id)
    };
    let running = if root_id.is_empty() {
        0
    } else {
        store::count_delegated_running_by_root(&root_id)
    };
    PmModeStatusDto {
        conversation_id: cid.to_string(),
        root_conversation_id: root_id,
        enabled,
        feature_enabled: settings.enabled,
        configured_model_count: settings.models.iter().filter(|m| m.enabled).count(),
        depth,
        max_depth: settings.max_depth,
        used_subagents: used,
        max_subagents: settings.max_subagents,
        remaining_subagents: settings.max_subagents.saturating_sub(used),
        running_subagents: running,
        max_concurrent_total: settings.max_concurrent_total,
    }
}

/// Chuẩn bị văn bản prompt có tiêm `<muop-pm-context>` nếu PM Mode bật hoặc conversation là worker
/// còn quyền giao việc (`depth < maxDepth`). Trả về `(prompt_to_send, Option<(conv_id, hash, snap_json, provider)>)`.
pub fn maybe_inject_pm_context(
    conv_id: &str,
    project_path: &str,
    user_text: &str,
    request_pm_mode: bool,
    provider_source: &str,
) -> (String, Option<(String, String, String, String)>) {
    let settings = get_settings();
    if !settings.enabled {
        return (user_text.to_string(), None);
    }
    let clean_cid = conv_id.trim();
    if let Some(child_task) = (!clean_cid.is_empty())
        .then(|| store::delegated_task_by_child(clean_cid))
        .flatten()
    {
        // Worker con: nếu depth < max_depth thì cấp ngữ cảnh PM thu gọn; nếu đạt trần thì báo leaf.
        let used = store::count_delegated_by_root(&child_task.root_conversation_id);
        let running = store::count_delegated_running_by_root(&child_task.root_conversation_id);
        let running_map = running_by_model_map(&settings);
        let quota_map = current_quota_pct_map();
        let snap = context::PmSnapshot::build(
            &settings,
            &child_task.root_conversation_id,
            clean_cid,
            project_path,
            child_task.depth,
            used,
            running,
            &running_map,
            &quota_map,
        );
        let prev = store::pm_state(clean_cid);
        let (block, hash, snap_json) = context::render_pm_context(
            &snap,
            prev.as_ref().map(|p| p.last_snapshot_json.as_str()),
            prev.as_ref()
                .map(|p| p.last_provider.as_str())
                .unwrap_or(""),
            provider_source,
        );
        return (
            format!("{block}{user_text}"),
            Some((
                clean_cid.to_string(),
                hash,
                snap_json,
                provider_source.to_string(),
            )),
        );
    }

    let is_placeholder = is_placeholder_conv_id(clean_cid);
    let root_id = if is_placeholder {
        String::new()
    } else {
        chat::thread::root_of(clean_cid)
    };
    let persisted = if root_id.is_empty() {
        None
    } else {
        store::pm_state(&root_id)
    };
    let enabled = request_pm_mode || persisted.as_ref().is_some_and(|s| s.enabled);
    if !enabled {
        return (user_text.to_string(), None);
    }

    let used = if root_id.is_empty() {
        0
    } else {
        store::count_delegated_by_root(&root_id)
    };
    let running = if root_id.is_empty() {
        0
    } else {
        store::count_delegated_running_by_root(&root_id)
    };
    let running_map = running_by_model_map(&settings);
    let quota_map = current_quota_pct_map();
    let effective_id = if is_placeholder {
        PENDING_NEW_CONV_ID
    } else {
        clean_cid
    };
    let snap = context::PmSnapshot::build(
        &settings,
        if root_id.is_empty() {
            effective_id
        } else {
            &root_id
        },
        effective_id,
        project_path,
        0,
        used,
        running,
        &running_map,
        &quota_map,
    );
    let (block, hash, snap_json) = context::render_pm_context(
        &snap,
        persisted.as_ref().map(|p| p.last_snapshot_json.as_str()),
        persisted
            .as_ref()
            .map(|p| p.last_provider.as_str())
            .unwrap_or(""),
        provider_source,
    );
    let target_key = if root_id.is_empty() {
        if is_placeholder {
            String::new()
        } else {
            clean_cid.to_string()
        }
    } else {
        root_id
    };
    (
        format!("{block}{user_text}"),
        Some((target_key, hash, snap_json, provider_source.to_string())),
    )
}

pub fn commit_pm_context(commit: (String, String, String, String), resolved_cid: &str) {
    let (key, hash, snap_json, provider) = commit;
    let target = if is_placeholder_conv_id(&key) {
        resolved_cid.trim()
    } else {
        key.as_str()
    };
    if !is_placeholder_conv_id(target) {
        let patched_json = snap_json.replace(PENDING_NEW_CONV_ID, target);
        store::save_pm_context_snapshot(target, &hash, &patched_json, &provider);
    }
}

pub fn row_to_dto(row: DelegatedTaskRow) -> DelegatedTaskDto {
    let fallback_history: Vec<String> =
        serde_json::from_str(&row.fallback_history_json).unwrap_or_default();
    let files_modified = crate::scanner::get_single_session_raw_no_redirect(
        &row.child_conversation_id,
        &HashMap::new(),
    )
    .map(|s| {
        s.files_touched
            .into_iter()
            .map(|f| f.path)
            .collect::<std::collections::BTreeSet<_>>()
            .into_iter()
            .collect()
    })
    .unwrap_or_default();
    DelegatedTaskDto {
        task_id: row.task_id,
        root_conversation_id: row.root_conversation_id,
        parent_conversation_id: row.parent_conversation_id,
        parent_member_source: row.parent_member_source,
        parent_step_index: row.parent_step_index,
        depth: row.depth,
        child_conversation_id: row.child_conversation_id,
        child_provider: row.child_provider,
        requested_model: row.requested_model,
        assigned_model: row.assigned_model,
        title: row.title,
        role: row.role,
        prompt_brief: row.prompt_brief,
        project_path: row.project_path,
        status: row.status,
        summary: row.summary,
        error: row.error,
        fallback_attempts: row.fallback_attempts,
        fallback_history,
        spawned_at: row.spawned_at,
        finished_at: row.finished_at,
        updated_at: row.updated_at,
        files_modified,
    }
}

fn emit_parent_update(state: &AppState, root_id: &str, task_id: &str, status: &str) {
    let _ = state.io.emit(
        "delegation:updated",
        &json!({
            "rootConversationId": root_id,
            "taskId": task_id,
            "status": status,
        }),
    );
    plan::sync_from_delegated_task(state, task_id);
    let st2 = state.clone();
    let rid2 = root_id.to_string();
    tokio::task::spawn_blocking(move || {
        st2.broadcast_session_update(&rid2);
    });
}

fn provider_source_of_model(model: &str) -> &'static str {
    let (provider, _) = chat::provider::resolve_model(model);
    match provider {
        chat::provider::Provider::ClaudeCli => "claude-cli",
        chat::provider::Provider::Agy => "agy",
    }
}

fn detect_parent_member_source(parent_id: &str) -> String {
    if let Some(t) = store::delegated_task_by_child(parent_id) {
        return t.child_provider;
    }
    crate::scanner::get_single_session_raw_no_redirect(parent_id, &HashMap::new())
        .map(|s| s.source)
        .unwrap_or_default()
}

pub async fn start_task(
    state: AppState,
    req: DelegationStartRequest,
) -> Result<(DelegatedTaskDto, u32), (u16, String)> {
    let settings = get_settings();
    if !settings.enabled {
        return Err((400, selector::SelectionError::Disabled.message()));
    }
    let raw_parent = req.parent_conversation_id.trim();
    if raw_parent.is_empty() {
        return Err((400, "Thiếu parentConversationId".to_string()));
    }
    let prompt = req.prompt.trim().to_string();
    if prompt.is_empty() {
        return Err((400, "Thiếu nội dung prompt giao cho sub-agent".to_string()));
    }

    let (parent_id, root_id, depth) =
        if let Some(parent_task) = store::delegated_task_by_child(raw_parent) {
            (
                raw_parent.to_string(),
                parent_task.root_conversation_id,
                parent_task.depth.saturating_add(1),
            )
        } else {
            let root = chat::thread::root_of(raw_parent);
            (raw_parent.to_string(), root, 1)
        };

    if depth > settings.max_depth {
        return Err((
            400,
            format!(
                "Vượt độ sâu cho phép (depth={depth} > maxDepth={}). Hãy tự hoàn thành công việc này.",
                settings.max_depth
            ),
        ));
    }

    if let Some(pending) =
        store::latest_pm_plan_for_root(&root_id).filter(|p| p.status == "pending_approval")
    {
        return Err((
            409,
            format!(
                "Kế hoạch PM '{}' đang chờ người dùng duyệt trên giao diện. Hãy dừng lại và chờ người dùng bấm Duyệt & Chạy.",
                pending.goal
            ),
        ));
    }

    let used = store::count_delegated_by_root(&root_id);
    if used >= settings.max_subagents {
        return Err((
            409,
            format!(
                "Đã chạm giới hạn số lượng sub-agent tối đa ({used}/{}). Hãy tự hoàn thành phần còn lại hoặc tăng maxSubagents trong Cài đặt.",
                settings.max_subagents
            ),
        ));
    }

    let running = store::count_delegated_running_by_root(&root_id);
    if running >= settings.max_concurrent_total {
        return Err((
            409,
            format!(
                "Đã đạt số sub-agent chạy đồng thời tối đa ({running}/{}). Chờ một task hoàn tất rồi giao tiếp.",
                settings.max_concurrent_total
            ),
        ));
    }

    let project_path = if !req.project_path.trim().is_empty() {
        req.project_path.trim().to_string()
    } else {
        crate::scanner::get_single_session_raw_no_redirect(&parent_id, &HashMap::new())
            .map(|s| s.project_path)
            .unwrap_or_default()
    };
    if project_path.is_empty() {
        return Err((400, "Thiếu projectPath hợp lệ".to_string()));
    }

    let sel_ctx = selector::SelectionContext {
        running_by_model: running_by_model_map(&settings),
        quota_pct_by_model: current_quota_pct_map(),
        attempted: HashSet::new(),
        requested_model: req.model.trim().to_string(),
        preferred_role_hint: if !req.preferred_role_hint.trim().is_empty() {
            req.preferred_role_hint.trim().to_string()
        } else {
            req.role.trim().to_string()
        },
    };
    let chosen_model =
        selector::select_next_model(&settings, &sel_ctx).map_err(|e| (409, e.message()))?;

    let send_req = ChatSendRequest {
        prompt: prompt.clone(),
        project_path: project_path.clone(),
        conversation_id: String::new(),
        agent_name: String::new(),
        model: chosen_model.clone(),
        images: Vec::new(),
        remote_project: None,
        client_message_id: None,
        pm_mode: false,
    };
    // Chốt thời điểm gọi sub-agent TRƯỚC khi chờ CLI/hub khởi tạo (1–2s),
    // tránh `spawned_at` bị trễ sang khe giữa hai lượt và làm mất chip `Agent map · N`.
    let spawned_at = Utc::now().to_rfc3339();
    let resp = chat::start_chat_turn_delegated(state.clone(), send_req, root_id.clone()).await;
    if !resp.ok || resp.conversation_id.trim().is_empty() {
        let err = if resp.error.is_empty() {
            "Không nhận được conversationId từ worker mới".to_string()
        } else {
            resp.error
        };
        return Err((500, err));
    }

    let now = Utc::now().to_rfc3339();
    let task_id = format!("dt-{}", Uuid::new_v4().simple());
    let title = if req.title.trim().is_empty() {
        format!("Task · {}", lanes::short_model_label(&chosen_model))
    } else {
        req.title.trim().to_string()
    };
    let row = DelegatedTaskRow {
        task_id: task_id.clone(),
        root_conversation_id: root_id.clone(),
        parent_conversation_id: parent_id.clone(),
        parent_member_source: detect_parent_member_source(&parent_id),
        parent_step_index: req.parent_step_index,
        depth,
        child_conversation_id: resp.conversation_id.clone(),
        child_provider: provider_source_of_model(&chosen_model).to_string(),
        requested_model: req.model.trim().to_string(),
        assigned_model: chosen_model,
        title,
        role: if req.role.trim().is_empty() {
            "worker".to_string()
        } else {
            req.role.trim().to_string()
        },
        prompt_brief: prompt,
        project_path,
        status: "running".to_string(),
        summary: String::new(),
        error: String::new(),
        fallback_attempts: 0,
        fallback_history_json: "[]".to_string(),
        spawned_at,
        finished_at: None,
        updated_at: now,
    };
    store::insert_delegated_task(&row);
    emit_parent_update(&state, &root_id, &task_id, "running");

    let remaining = settings.max_subagents.saturating_sub(used + 1);
    Ok((row_to_dto(row), remaining))
}

pub async fn reply_task(
    state: AppState,
    req: DelegationReplyRequest,
) -> Result<DelegatedTaskDto, (u16, String)> {
    let task_id = req.task_id.trim();
    let prompt = req.prompt.trim();
    if task_id.is_empty() || prompt.is_empty() {
        return Err((400, "Thiếu taskId hoặc prompt".to_string()));
    }
    let Some(row) = store::delegated_task_by_id(task_id) else {
        return Err((404, format!("Không tìm thấy task {task_id}")));
    };
    let send_req = ChatSendRequest {
        prompt: prompt.to_string(),
        project_path: row.project_path.clone(),
        conversation_id: row.child_conversation_id.clone(),
        agent_name: String::new(),
        model: row.assigned_model.clone(),
        images: Vec::new(),
        remote_project: None,
        client_message_id: None,
        pm_mode: false,
    };
    let resp =
        chat::start_chat_turn_delegated(state.clone(), send_req, row.root_conversation_id.clone())
            .await;
    if !resp.ok {
        return Err((500, resp.error));
    }
    store::update_delegated_task_status(task_id, "running", &row.summary, "", None);
    emit_parent_update(&state, &row.root_conversation_id, task_id, "running");
    let updated = store::delegated_task_by_id(task_id).unwrap_or(row);
    Ok(row_to_dto(updated))
}

pub fn cancel_task(
    state: &AppState,
    req: DelegationCancelRequest,
) -> Result<DelegatedTaskDto, (u16, String)> {
    let task_id = req.task_id.trim();
    if task_id.is_empty() {
        return Err((400, "Thiếu taskId".to_string()));
    }
    let Some(row) = store::delegated_task_by_id(task_id) else {
        return Err((404, format!("Không tìm thấy task {task_id}")));
    };
    let _ = chat::stop_chat_turn(state, &row.child_conversation_id);
    let now = Utc::now().to_rfc3339();
    store::update_delegated_task_status(
        task_id,
        "cancelled",
        &row.summary,
        "Đã hủy theo yêu cầu",
        Some(&now),
    );
    emit_parent_update(state, &row.root_conversation_id, task_id, "cancelled");
    let updated = store::delegated_task_by_id(task_id).unwrap_or(row);
    Ok(row_to_dto(updated))
}

/// Gọi từ `chat::finish::finish_turn`: cập nhật kết quả worker và tự fallback sang model priority tiếp theo nếu cần.
pub fn on_child_turn_finished(
    state: &AppState,
    child_id: &str,
    is_ok: bool,
    stopped: bool,
    waiting: bool,
    streaming_text: &str,
    error: &str,
) {
    if waiting {
        return;
    }
    let Some(row) = store::delegated_task_by_child(child_id) else {
        return;
    };
    if row.status == "cancelled" {
        return;
    }
    let summary = streaming_text.trim().chars().take(4000).collect::<String>();
    if is_ok {
        let now = Utc::now().to_rfc3339();
        store::update_delegated_task_status(&row.task_id, "completed", &summary, "", Some(&now));
        emit_parent_update(state, &row.root_conversation_id, &row.task_id, "completed");
        return;
    }
    if stopped {
        let now = Utc::now().to_rfc3339();
        store::update_delegated_task_status(
            &row.task_id,
            "cancelled",
            &summary,
            "Lượt đã dừng",
            Some(&now),
        );
        emit_parent_update(state, &row.root_conversation_id, &row.task_id, "cancelled");
        return;
    }

    // Kiểm tra fallback tự động sang model ưu tiên tiếp theo
    let settings = get_settings();
    if settings.auto_fallback_on_error && selector::is_fallback_error(error) {
        let mut history: Vec<String> =
            serde_json::from_str(&row.fallback_history_json).unwrap_or_default();
        let mut attempted: HashSet<String> = history
            .iter()
            .filter_map(|h| h.split(" -> ").next().map(str::to_string))
            .collect();
        attempted.insert(row.assigned_model.clone());
        let sel_ctx = selector::SelectionContext {
            running_by_model: running_by_model_map(&settings),
            quota_pct_by_model: current_quota_pct_map(),
            attempted,
            requested_model: String::new(),
            preferred_role_hint: row.role.clone(),
        };
        if let Ok(next_model) = selector::select_next_model(&settings, &sel_ctx) {
            let st = state.clone();
            let row_clone = row.clone();
            let err_short: String = error.chars().take(120).collect();
            history.push(format!(
                "{} -> {} ({err_short})",
                row.assigned_model, next_model
            ));
            let history_json = serde_json::to_string(&history).unwrap_or_else(|_| "[]".to_string());
            let next_attempts = row.fallback_attempts + 1;
            tokio::spawn(async move {
                let send_req = ChatSendRequest {
                    prompt: row_clone.prompt_brief.clone(),
                    project_path: row_clone.project_path.clone(),
                    conversation_id: String::new(),
                    agent_name: String::new(),
                    model: next_model.clone(),
                    images: Vec::new(),
                    remote_project: None,
                    client_message_id: None,
                    pm_mode: false,
                };
                let resp = chat::start_chat_turn_delegated(
                    st.clone(),
                    send_req,
                    row_clone.root_conversation_id.clone(),
                )
                .await;
                if resp.ok && !resp.conversation_id.trim().is_empty() {
                    let prov = provider_source_of_model(&next_model);
                    store::update_delegated_task_fallback(
                        &row_clone.task_id,
                        &resp.conversation_id,
                        prov,
                        &next_model,
                        next_attempts,
                        &history_json,
                    );
                    emit_parent_update(
                        &st,
                        &row_clone.root_conversation_id,
                        &row_clone.task_id,
                        "running",
                    );
                } else {
                    let now = Utc::now().to_rfc3339();
                    let final_err = if resp.error.is_empty() {
                        format!("Fallback sang {next_model} thất bại")
                    } else {
                        resp.error
                    };
                    store::update_delegated_task_status(
                        &row_clone.task_id,
                        "failed",
                        &summary,
                        &final_err,
                        Some(&now),
                    );
                    emit_parent_update(
                        &st,
                        &row_clone.root_conversation_id,
                        &row_clone.task_id,
                        "failed",
                    );
                }
            });
            return;
        }
    }

    let now = Utc::now().to_rfc3339();
    store::update_delegated_task_status(&row.task_id, "failed", &summary, error, Some(&now));
    emit_parent_update(state, &row.root_conversation_id, &row.task_id, "failed");
}

/// Dừng toàn bộ task con đang chạy và (tùy chọn) dọn metadata khi xóa conversation cha.
pub fn on_parent_deleted(state: &AppState, root_id: &str, permanent: bool) {
    for cid in store::running_delegated_child_ids_for_root(root_id) {
        let _ = chat::stop_chat_turn(state, &cid);
    }
    if permanent {
        store::delete_delegated_tasks_for_root(root_id);
    }
}

/// Khi khởi động server: đánh dấu các task còn kẹt `running` thành `interrupted`.
pub fn reconcile_on_startup() {
    let n = store::mark_running_delegated_tasks_interrupted();
    if n > 0 {
        eprintln!(
            "[DELEGATION] Đã đánh dấu {n} sub-agent đang chạy trước khi restart sang 'interrupted'"
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn child_mapping_redirects_to_root() {
        register_child_mapping("test-deleg-child-1", "test-deleg-root-1");
        assert!(is_delegated_child("test-deleg-child-1"));
        assert_eq!(
            root_for_delegated_child("test-deleg-child-1").as_deref(),
            Some("test-deleg-root-1")
        );
        assert!(!is_delegated_child("test-deleg-root-1"));
    }
}
