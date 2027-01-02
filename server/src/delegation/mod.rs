//! Module điều phối đa model (PM Mode & Delegation):
//! - Model chính bật PM Mode sẽ được tiêm ngữ cảnh delta (`context.rs`) chứa bảng model priority,
//!   giới hạn `maxDepth` / `maxSubagents` và hướng dẫn gọi MCP tool `delegate_*`.
//! - Giao việc thông qua `chat::start_chat_turn_attempt` nên hỗ trợ cả Claude (`claude-cli:*`) và agy (`agy:*`).
//! - Conversation con được lưu trong `delegated_tasks` (không ghi vào `hidden_conversations`),
//!   ẩn khỏi sidebar và gắn thành `SubagentLane` trong Agent map.

pub mod context;
pub mod coordinator;
pub mod events;
pub mod health;
pub(crate) mod knobs;
pub mod lanes;
pub mod lock;
pub mod plan;
pub mod quota_guard;
pub mod report;
pub mod selector;
pub mod wake;

#[cfg(test)]
mod recovery_tests;

use crate::chat::{self, AppState};
use crate::infra::store::{self, DelegatedTaskRow};
use crate::models::{
    ChatSendRequest, DelegatedTaskDto, DelegationCancelRequest, DelegationReplyRequest,
    DelegationSettings, DelegationStartRequest, PmModeStatusDto,
};
use chrono::Utc;
use serde_json::{json, Value};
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
#[derive(Default)]
struct ChildRegistration {
    root_id: String,
    bound: bool,
    early_finish: Option<WorkerFinish>,
}

struct WorkerFinish {
    is_ok: bool,
    stopped: bool,
    streaming_text: String,
    error: String,
}

fn pending_child_roots() -> &'static Mutex<HashMap<String, ChildRegistration>> {
    static MAP: OnceLock<Mutex<HashMap<String, ChildRegistration>>> = OnceLock::new();
    MAP.get_or_init(|| Mutex::new(HashMap::new()))
}

pub fn register_child_mapping(child_id: &str, root_id: &str) {
    let cid = child_id.trim();
    let rid = root_id.trim();
    if cid.is_empty() || rid.is_empty() || cid == rid {
        return;
    }
    if let Ok(mut map) = pending_child_roots().lock() {
        let child = map.entry(cid.to_string()).or_default();
        if child.root_id != rid {
            child.root_id = rid.to_string();
        }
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
            return Some(root.root_id.clone());
        }
    }
    store::delegated_task_by_child(clean).map(|t| t.root_conversation_id)
}

/// Ghi mapping và sự kiện mở đầu trước khi nhận kết quả từ worker mới.
fn bind_child(child_id: &str, save: impl FnOnce() -> bool) -> Result<Option<WorkerFinish>, ()> {
    let mut map = pending_child_roots()
        .lock()
        .unwrap_or_else(|err| err.into_inner());
    if !save() {
        return Err(());
    }
    Ok(map.get_mut(child_id).and_then(|registration| {
        registration.bound = true;
        registration.early_finish.take()
    }))
}

pub fn is_delegated_child(id: &str) -> bool {
    root_for_delegated_child(id).is_some()
}

#[allow(unused_imports)]
pub use context::{extract_pm_context, strip_pm_context, strip_pm_event};
pub use coordinator::strip_pm_takeover;
pub use lanes::build_delegated_lanes;

/// Số task tối đa trong một kế hoạch PM (chặn model tạo kế hoạch vô hạn). Khác với `maxSubagents`:
/// đó là số slot đang giữ cùng lúc, kế hoạch được phép nhiều task hơn số slot.
pub const MAX_PLAN_TASKS: usize = 100;

/// Số sub-agent được chạy cùng lúc trong một cây: `maxSubagents` (slot đang giữ, xong thì trả)
/// và `maxConcurrentTotal` cùng áp dụng, lấy giá trị nhỏ hơn.
pub fn max_active_subagents(settings: &DelegationSettings) -> u32 {
    settings
        .max_subagents
        .min(settings.max_concurrent_total)
        .max(1)
}

/// Đọc và kẹp các giới hạn an toàn cho cấu hình điều phối.
pub fn sanitize_settings(mut s: DelegationSettings) -> DelegationSettings {
    s.max_depth = s.max_depth.clamp(1, 4);
    s.max_subagents = s.max_subagents.clamp(1, 100);
    s.max_concurrent_total = s.max_concurrent_total.clamp(1, 20);
    s.default_timeout_secs = s.default_timeout_secs.clamp(30, 3600);
    s.max_task_retries = s.max_task_retries.min(10);
    s.decision_timeout_mins = s.decision_timeout_mins.clamp(1, 240);
    s.max_verify_rounds = s.max_verify_rounds.clamp(1, 10);
    s.coordinator_quota_ceiling_pct = s.coordinator_quota_ceiling_pct.min(100);
    let mut seen = HashSet::new();
    s.models.retain_mut(|r| {
        r.model = r.model.trim().to_string();
        r.role_hint = r.role_hint.trim().to_string();
        r.max_concurrent = r.max_concurrent.clamp(1, 10);
        r.skip_when_quota_below_pct = r.skip_when_quota_below_pct.map(|v| v.clamp(1, 100));
        let mut comp_seen = HashSet::new();
        r.complexities = r
            .complexities
            .iter()
            .map(|c| c.trim().to_ascii_lowercase())
            .filter(|c| {
                matches!(c.as_str(), "small" | "medium" | "large") && comp_seen.insert(c.clone())
            })
            .collect();
        !r.model.is_empty() && seen.insert(r.model.clone())
    });
    let mut clean_complexity = std::collections::BTreeMap::new();
    for (k, v) in s.complexity_models {
        let key = k.trim().to_ascii_lowercase();
        let val = v.trim().to_string();
        if matches!(key.as_str(), "small" | "medium" | "large") && !val.is_empty() {
            clean_complexity.insert(key, val);
        }
    }
    s.complexity_models = clean_complexity;
    s
}

pub fn get_settings() -> DelegationSettings {
    #[cfg(test)]
    if let Some(settings) = recovery_tests::settings().or_else(tests::local_worker_settings) {
        return settings;
    }
    sanitize_settings(store::delegation_settings())
}

pub fn save_settings(settings: DelegationSettings) -> Result<DelegationSettings, String> {
    let clean = sanitize_settings(settings);
    if !store::set_delegation_settings(&clean) {
        return Err("Không lưu được cấu hình điều phối vào SQLite".to_string());
    }
    Ok(clean)
}

/// Phần trăm quota còn lại theo model, lấy cửa sổ có ít quota nhất áp dụng cho model đó.
pub fn current_quota_pct_map() -> HashMap<String, u8> {
    #[cfg(test)]
    if recovery_tests::settings().is_some() || tests::local_worker_settings().is_some() {
        return HashMap::new();
    }
    use chat::provider::Provider;
    let snap = crate::scanner::quota_snapshot(false);
    let codex = crate::scanner::codex_quota_cached();
    let mut out = HashMap::new();
    for report in [&snap.agy, &snap.claude, &codex] {
        for bucket in report.groups.iter().flat_map(|group| &group.buckets) {
            if !bucket.bucket_id.is_empty() {
                out.insert(
                    bucket.bucket_id.clone(),
                    bucket.remaining_percent.clamp(0.0, 100.0).round() as u8,
                );
            }
        }
    }
    // Quota riêng của từng tài khoản sandbox (agy, Claude, Codex) có model trong bảng Priority (chỉ đọc
    // quota đã lưu): hạn mức độc lập với tài khoản chính nên không dùng lại báo cáo của Main.
    let mut sandbox_reports: HashMap<String, crate::models::QuotaReport> = HashMap::new();
    for rule in get_settings().models {
        if rule
            .model
            .trim()
            .starts_with(chat::provider::OPENCODE_PREFIX)
        {
            continue;
        }
        let (provider, model) = chat::provider::resolve_model(&rule.model);
        let account = chat::provider::split_account(&rule.model).1;
        let key = account.map(|a| format!("{}@{a}", provider_source_of_model(&rule.model)));
        if let (Some(account), Some(key)) = (account, &key) {
            sandbox_reports
                .entry(key.clone())
                .or_insert_with(|| match provider {
                    Provider::Agy => {
                        crate::scanner::agy_quota_report_for_account(Some(account), false)
                    }
                    Provider::ClaudeCli => crate::scanner::claude_quota_report_for(Some(account)),
                    Provider::Codex => crate::scanner::codex_quota_cached_for(Some(account)),
                });
        }
        let report = match &key {
            Some(key) => &sandbox_reports[key],
            None => match provider {
                Provider::Agy => &snap.agy,
                Provider::ClaudeCli => &snap.claude,
                Provider::Codex => &codex,
            },
        };
        let pct = report
            .groups
            .iter()
            .flat_map(|group| &group.buckets)
            .filter(|bucket| match provider {
                Provider::Agy => bucket.bucket_id == model || bucket.bucket_id == rule.model,
                Provider::ClaudeCli => match bucket.bucket_id.as_str() {
                    "five_hour" | "seven_day" => true,
                    "seven_day_sonnet" => model.contains("sonnet"),
                    "seven_day_opus" => model.contains("opus"),
                    name => name.strip_prefix("model:") == Some(model.as_str()),
                },
                Provider::Codex => true,
            })
            .map(|bucket| bucket.remaining_percent.clamp(0.0, 100.0).round() as u8)
            .min();
        if let Some(pct) = pct {
            out.insert(rule.model, pct);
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
        store::count_delegated_running_by_root(&root_id)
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
        lock: if cid.is_empty() {
            None
        } else {
            lock::pm_lock_for(cid)
        },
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
    inject_pm_context_with(
        get_settings(),
        conv_id,
        project_path,
        user_text,
        request_pm_mode,
        provider_source,
    )
}

fn inject_pm_context_with(
    settings: DelegationSettings,
    conv_id: &str,
    project_path: &str,
    user_text: &str,
    request_pm_mode: bool,
    provider_source: &str,
) -> (String, Option<(String, String, String, String)>) {
    if !settings.enabled || chat::is_cli_passthrough_command(user_text) {
        return (user_text.to_string(), None);
    }
    let clean_cid = conv_id.trim();
    if let Some(child_task) = (!clean_cid.is_empty())
        .then(|| store::delegated_task_by_child(clean_cid))
        .flatten()
    {
        // Worker con: nếu depth < max_depth thì cấp ngữ cảnh PM thu gọn; nếu đạt trần thì báo leaf.
        let used = store::count_delegated_running_by_root(&child_task.root_conversation_id);
        let running = store::count_delegated_running_by_root(&child_task.root_conversation_id);
        let running_map = running_by_model_map(&settings);
        let quota_map = current_quota_pct_map();
        let guard = quota_guard::view_for_root(&settings, &child_task.root_conversation_id);
        let snap = context::PmSnapshot::build_with_guard(
            &settings,
            &child_task.root_conversation_id,
            clean_cid,
            project_path,
            child_task.depth,
            used,
            running,
            &running_map,
            &quota_map,
            &guard,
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
        store::count_delegated_running_by_root(&root_id)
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
    // `parentConversationId` của khối PM là nơi nhật ký sự kiện của kế hoạch: parent của kế hoạch đang có của
    // root, không phải id conversation đang gửi (thành viên chuỗi khác provider có id khác root).
    let parent_id = if root_id.is_empty() {
        effective_id.to_string()
    } else {
        pm_parent_for_root(&root_id)
    };
    let guard = quota_guard::view_for_root(&settings, &root_id);
    let snap = context::PmSnapshot::build_with_guard(
        &settings,
        if root_id.is_empty() {
            effective_id
        } else {
            &root_id
        },
        &parent_id,
        project_path,
        0,
        used,
        running,
        &running_map,
        &quota_map,
        &guard,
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

/// Parent của kế hoạch đang hoạt động (mới nhất) của root; chưa có kế hoạch thì chính root
pub(crate) fn pm_parent_for_root(root_id: &str) -> String {
    store::list_pm_plans_for_root(root_id)
        .into_iter()
        .find(|plan| !plan.parent_conversation_id.trim().is_empty())
        .map(|plan| plan.parent_conversation_id)
        .unwrap_or_else(|| root_id.to_string())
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
    emit_parent_result(state, root_id, task_id, status, None, &[]);
}

fn emit_parent_result(
    state: &AppState,
    root_id: &str,
    task_id: &str,
    status: &str,
    kind: Option<&str>,
    files: &[String],
) {
    state.emit_to_conversation(
        root_id,
        "delegation:updated",
        json!({
            "rootConversationId": root_id,
            "taskId": task_id,
            "status": status,
        }),
    );
    if kind.is_none() && files.is_empty() {
        plan::sync_from_delegated_task(state, task_id);
    } else {
        plan::sync_worker_result(state, task_id, kind, files);
    }
    state.broadcast_session_update(root_id);
}

/// Số ký tự cuối của văn bản đang stream được gửi cho màn sơ đồ PM (đủ để xem tiến trình, payload nhẹ)
const CHILD_STREAM_TAIL_CHARS: usize = 1500;

/// Phát stream của lượt con PM qua `delegation:stream`. Không phát `chat:stream` nên conversation con
/// không hiện ở sidebar; client gắn sự kiện vào task qua `taskId` và lọc theo `rootConversationId`.
pub(crate) fn emit_child_stream(
    state: &AppState,
    root: &str,
    task_id: &str,
    stream: &crate::models::ChatTurnStreamState,
    seq: u64,
) {
    let mut payload = child_stream_payload(root, task_id, stream, CHILD_STREAM_TAIL_CHARS);
    payload["turnId"] = json!(stream.started_at);
    payload["streamSeq"] = json!(seq);
    if let Some(ns) = state.io.of("/") {
        let _ = ns
            .to(crate::socket::conversation_room(root))
            .emit("delegation:stream", payload);
    }
}

/// Ghi và đánh thức waiter như events::append, chỉ phát cho người xem root.
/// Giữ parentConversationId trực tiếp để các kế hoạch lồng nhau lọc đúng nhật ký.
fn publish_event(
    state: &AppState,
    parent: &str,
    plan_id: &str,
    kind: &str,
    task_id: &str,
    payload: Value,
) {
    if let Some(event) = events::persist(parent, plan_id, kind, task_id, payload) {
        state.emit_to_conversation(
            parent,
            "pm:event",
            json!({"parentConversationId":parent,"event":event}),
        );
    }
}

/// Cắt giữ tối đa `tail_chars` ký tự cuối (an toàn UTF-8).
pub(crate) fn tail_utf8(text: &str, tail_chars: usize) -> String {
    let total = text.chars().count();
    let skip = total.saturating_sub(tail_chars);
    text.chars().skip(skip).collect()
}

/// Payload `delegation:stream`: văn bản chỉ giữ `tail_chars` ký tự cuối (theo ký tự, không cắt giữa UTF-8)
pub(crate) fn child_stream_payload(
    root_conversation_id: &str,
    task_id: &str,
    stream: &crate::models::ChatTurnStreamState,
    tail_chars: usize,
) -> serde_json::Value {
    let tail = tail_utf8(&stream.streaming_text, tail_chars);
    let thinking_tail = tail_utf8(&stream.thinking_text, tail_chars);
    json!({
        "rootConversationId": root_conversation_id,
        "taskId": task_id,
        "conversationId": stream.conversation_id,
        "streamingText": tail,
        "thinkingText": thinking_tail,
        "thinkingTokens": stream.thinking_tokens,
        "activeStepType": stream.active_step_type,
        "isRunning": stream.is_running,
        "error": stream.error,
        "model": stream.model,
    })
}

fn provider_source_of_model(model: &str) -> &'static str {
    if model.trim().starts_with(chat::provider::OPENCODE_PREFIX) {
        return chat::OPENCODE_SOURCE;
    }
    let (provider, _) = chat::provider::resolve_model(model);
    match provider {
        chat::provider::Provider::ClaudeCli => "claude-cli",
        chat::provider::Provider::Agy => "agy",
        // Ngoài phạm vi T2: thêm để khớp enum Provider (provider Codex mới)
        chat::provider::Provider::Codex => chat::CODEX_SOURCE,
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

fn task_plan_ids(row: &DelegatedTaskRow) -> (String, String) {
    store::list_pm_plans_for_root(&row.root_conversation_id)
        .into_iter()
        .find_map(|plan| {
            let task = plan
                .tasks
                .into_iter()
                .find(|task| task.task_id == row.task_id)?;
            Some((plan.plan_id, task.id))
        })
        .unwrap_or_default()
}

fn emit_task_event(state: &AppState, row: &DelegatedTaskRow, kind: &str, mut payload: Value) {
    let (plan_id, plan_task_id) = task_plan_ids(row);
    if kind != "task_fallback" {
        payload["planTaskId"] = json!(plan_task_id);
    }
    publish_event(
        state,
        &row.parent_conversation_id,
        &plan_id,
        kind,
        &row.task_id,
        payload,
    );
    wake::kick(&row.parent_conversation_id);
}

pub async fn start_task(
    state: AppState,
    req: DelegationStartRequest,
) -> Result<(DelegatedTaskDto, u32), (u16, String)> {
    start_task_inner(state, req, None).await
}

async fn start_plan_task(
    state: AppState,
    req: DelegationStartRequest,
    plan_id: &str,
    plan_task_id: &str,
) -> Result<(DelegatedTaskDto, u32), (u16, String)> {
    start_task_inner(
        state,
        req,
        Some((plan_id.to_string(), plan_task_id.to_string())),
    )
    .await
}

#[cfg(not(test))]
use chat::start_chat_turn_delegated as launch_worker;

#[cfg(test)]
async fn launch_worker(
    state: AppState,
    request: ChatSendRequest,
    root: String,
) -> crate::models::ChatSendResponse {
    if let Some(response) = recovery_tests::launch(&root, &request)
        .or_else(|| tests::local_worker_launch(&root, &request))
    {
        return response;
    }
    chat::start_chat_turn_delegated(state, request, root).await
}

/// Model được chỉ định rõ bị trần quota 5h chặn thì 409 ngay (lỗi chứa `CEILING_ERROR_MARK`), không chọn lại model.
fn reject_blocked_requested_model(ctx: &selector::SelectionContext) -> Result<(), (u16, String)> {
    match selector::explicit_block(ctx, &ctx.requested_model) {
        Some(error) => Err((409, error)),
        None => Ok(()),
    }
}

async fn start_task_inner(
    state: AppState,
    req: DelegationStartRequest,
    plan_task: Option<(String, String)>,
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

    if let Some(pending) = store::latest_pm_plan_for_root(&root_id)
        .filter(|p| plan_task.is_none() && p.status == "pending_approval")
    {
        return Err((
            409,
            format!(
                "Kế hoạch PM '{}' đang chờ người dùng duyệt trên giao diện. Hãy dừng lại và chờ người dùng bấm Duyệt & Chạy.",
                pending.goal
            ),
        ));
    }

    let used = store::count_delegated_running_by_root(&root_id);
    if used >= settings.max_subagents {
        return Err((
            409,
            format!(
                "Đã dùng hết slot sub-agent ({used}/{} đang chạy). Slot được trả lại khi một task xong; hãy chờ rồi giao tiếp hoặc tăng maxSubagents trong Cài đặt.",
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

    let mut sel_ctx = selector::SelectionContext {
        running_by_model: running_by_model_map(&settings),
        quota_pct_by_model: current_quota_pct_map(),
        attempted: HashSet::new(),
        requested_model: req.model.trim().to_string(),
        preferred_role_hint: if !req.preferred_role_hint.trim().is_empty() {
            req.preferred_role_hint.trim().to_string()
        } else {
            req.role.trim().to_string()
        },
        complexity: plan_task
            .as_ref()
            .and_then(|(plan_id, plan_task_id)| {
                store::pm_plan_by_id(plan_id).and_then(|plan| {
                    plan.tasks
                        .into_iter()
                        .find(|t| t.id == *plan_task_id)
                        .map(|t| t.estimated_complexity)
                })
            })
            .unwrap_or_default(),
        ..selector::SelectionContext::default()
    };
    quota_guard::apply_to_context(&mut sel_ctx, &settings, &root_id);
    // Model được chỉ định rõ (tham số `model` của caller, hoặc model đã gán cho task của kế hoạch) bị ngưỡng quota 5h
    // còn lại tối thiểu chặn: trả lỗi `quota_ceiling` NGAY, không tạo worker và không tự đổi model. Với task của kế
    // hoạch, lỗi này thành `task_failed` để điều phối viên tự quyết định (đổi CLI, bỏ qua hoặc chờ quota).
    reject_blocked_requested_model(&sel_ctx)?;
    let chosen_model =
        selector::select_next_model(&settings, &sel_ctx).map_err(|e| (409, e.message()))?;

    let parent_member_source = {
        let parent_id = parent_id.clone();
        tokio::task::spawn_blocking(move || detect_parent_member_source(&parent_id))
            .await
            .unwrap_or_default()
    };
    let send_req = ChatSendRequest {
        prompt: if plan_task.is_some() {
            prompt.clone()
        } else {
            report::worker_prompt(&prompt)
        },
        project_path: project_path.clone(),
        conversation_id: String::new(),
        agent_name: String::new(),
        model: chosen_model.clone(),
        images: Vec::new(),
        client_message_id: None,
        pm_mode: false,
        agy_account_id: None,
    };
    // Chốt thời điểm gọi sub-agent TRƯỚC khi chờ CLI/hub khởi tạo (1–2s),
    // tránh `spawned_at` bị trễ sang khe giữa hai lượt và làm mất chip `Agent map · N`.
    let spawned_at = Utc::now().to_rfc3339();
    let resp = launch_worker(state.clone(), send_req, root_id.clone()).await;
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
        // Bỏ hậu tố tài khoản sandbox (`@<id>`) trước khi tách mức suy luận và lấy tên hiển thị
        let label = if let Some(slug) = chat::provider::split_account(&chosen_model)
            .0
            .strip_prefix("codex:")
        {
            let (base, _) = crate::chat::split_codex_effort(slug);
            crate::scanner::codex_display_name(&base, "")
        } else {
            lanes::short_model_label(&chosen_model)
        };
        format!("Task · {label}")
    } else {
        req.title.trim().to_string()
    };
    let row = DelegatedTaskRow {
        task_id: task_id.clone(),
        root_conversation_id: root_id.clone(),
        parent_conversation_id: parent_id.clone(),
        parent_member_source,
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
        retries_used: 0,
        spawned_at,
        finished_at: None,
        updated_at: now,
    };
    let remaining = settings.max_subagents.saturating_sub(used + 1);
    tokio::task::spawn_blocking(move || {
        let early_finish = bind_child(&row.child_conversation_id, || {
            if let Some((plan_id, plan_task_id)) = plan_task {
                return plan::bind_plan_worker(&state, &plan_id, &plan_task_id, &row);
            }
            if !store::insert_delegated_task(&row) {
                return false;
            }
            emit_task_event(
                &state,
                &row,
                "task_started",
                json!({ "title": row.title, "model": row.assigned_model }),
            );
            true
        });
        let Ok(early_finish) = early_finish else {
            let _ = chat::stop_chat_turn(&state, &row.child_conversation_id);
            return Err((
                409,
                "Không gắn được worker vào task đang chờ khởi chạy.".to_string(),
            ));
        };
        emit_parent_update(&state, &root_id, &task_id, "running");
        if let Some(finish) = early_finish {
            finish_worker(&state, &row, finish);
        }
        Ok((row_to_dto(row), remaining))
    })
    .await
    .map_err(|_| (500, "Không cập nhật được task đã giao".to_string()))?
}

/// Tài khoản sandbox của `model` khác tài khoản đang gắn với conversation của worker thì trả lỗi 409 (tiếng
/// Việt); `None` khi trùng. Thiếu hậu tố hoặc `main` = tài khoản chính. Áp dụng cho agy, Claude và Codex.
fn reply_account_mismatch(model: &str, child_conversation_id: &str) -> Option<String> {
    if model.trim().starts_with(chat::provider::OPENCODE_PREFIX) {
        return None;
    }
    use chat::provider::Provider;
    let (provider, _) = chat::provider::resolve_model(model);
    let want = chat::provider::split_account(model).1.unwrap_or_default();
    let (have, name) = match provider {
        Provider::Agy => (
            store::get_conversation_agy_account(child_conversation_id),
            "agy",
        ),
        Provider::ClaudeCli => (
            linked_cli_account(child_conversation_id, "claude-cli"),
            "Claude",
        ),
        Provider::Codex => (linked_cli_account(child_conversation_id, "codex"), "Codex"),
    };
    if want == have.as_deref().unwrap_or_default() {
        return None;
    }
    Some(format!(
        "Chưa thể tiếp tục task sang tài khoản {name} khác mà vẫn giữ theo dõi worker. Hãy tạo task thay thế với model đó."
    ))
}

/// Tài khoản Claude/Codex sandbox đang gắn với conversation (`conversation_cli_account`) của đúng provider.
fn linked_cli_account(conversation_id: &str, provider_key: &str) -> Option<String> {
    store::get_conversation_cli_account(conversation_id)
        .filter(|link| link.provider == provider_key)
        .map(|link| link.account_id)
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
    if let Some(new_model) = req
        .model
        .as_deref()
        .map(str::trim)
        .filter(|m| !m.is_empty())
    {
        if let Some(existing) = store::delegated_task_by_id(task_id) {
            if new_model != existing.assigned_model {
                if let Some(error) = quota_guard::explicit_model_error(
                    &get_settings(),
                    &existing.root_conversation_id,
                    new_model,
                ) {
                    return Err((409, error));
                }
            }
        }
    }
    let (row, original_child) = {
        let mut mapping = pending_child_roots()
            .lock()
            .unwrap_or_else(|err| err.into_inner());
        let row = store::delegated_task_by_id(task_id)
            .ok_or_else(|| (404, format!("Không tìm thấy task {task_id}")))?;
        if mapping
            .get(&row.child_conversation_id)
            .is_some_and(|child| !child.bound)
        {
            return Err((
                409,
                "Worker đang khởi chạy lượt trước. Hãy chờ trước khi thử lại.".to_string(),
            ));
        }
        let model = req
            .model
            .as_deref()
            .map(str::trim)
            .filter(|m| !m.is_empty())
            .unwrap_or(&row.assigned_model);
        if provider_source_of_model(model) != row.child_provider {
            return Err((409, "Chưa thể tiếp tục task qua provider khác mà vẫn giữ theo dõi worker. Hãy tạo task thay thế với model đó.".to_string()));
        }
        // Dữ liệu hội thoại nằm riêng theo tài khoản (agy, Claude, Codex): không đổi tài khoản của worker đang có
        if let Some(error) = reply_account_mismatch(model, &row.child_conversation_id) {
            return Err((409, error));
        }
        let running = plan::begin_reply(&state, &row, model)?;
        let registration = mapping
            .entry(row.child_conversation_id.clone())
            .or_default();
        registration.root_id.clone_from(&row.root_conversation_id);
        registration.bound = false;
        registration.early_finish = None;
        (running, row.child_conversation_id)
    };
    let send_req = ChatSendRequest {
        prompt: report::worker_prompt(prompt),
        project_path: row.project_path.clone(),
        conversation_id: original_child.clone(),
        agent_name: String::new(),
        model: row.assigned_model.clone(),
        images: Vec::new(),
        client_message_id: None,
        pm_mode: false,
        agy_account_id: None,
    };
    let resp = launch_worker(state.clone(), send_req, row.root_conversation_id.clone()).await;
    let error = if !resp.ok {
        Some(format!("Không thể tiếp tục task: {}", resp.error))
    } else if resp.conversation_id != original_child {
        Some("Lượt tiếp tục không trả về đúng conversation của task.".to_string())
    } else {
        None
    };
    let early_finish = bind_child(&original_child, || {
        if !store::delegated_task_by_id(task_id).is_some_and(|fresh| {
            fresh.status == "running" && fresh.retries_used == row.retries_used
        }) {
            return false;
        }
        if error.is_none() {
            emit_task_event(
                &state,
                &row,
                "task_started",
                json!({
                    "title": row.title, "model": row.assigned_model, "retriesUsed": row.retries_used,
                }),
            );
        }
        true
    });
    let Ok(early_finish) = early_finish else {
        if resp.ok {
            let _ = chat::stop_chat_turn(&state, &resp.conversation_id);
        }
        let _ = bind_child(&original_child, || true);
        return Err((
            409,
            "Task đã đổi trạng thái trong lúc tiếp tục.".to_string(),
        ));
    };
    if let Some(error) = error {
        if resp.ok {
            let _ = chat::stop_chat_turn(&state, &resp.conversation_id);
        }
        finish_failed_task(
            &state,
            &row,
            failure_kind(&error, false, None),
            &error,
            &row.summary,
            serde_json::from_str(&row.fallback_history_json).unwrap_or_default(),
            None,
        );
        return Err((500, error));
    }
    emit_parent_update(&state, &row.root_conversation_id, task_id, "running");
    if let Some(finish) = early_finish {
        let state = state.clone();
        let row = row.clone();
        tokio::task::spawn_blocking(move || finish_worker(&state, &row, finish));
    }
    Ok(row_to_dto(
        store::delegated_task_by_id(task_id).unwrap_or(row),
    ))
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
    let error = "Đã hủy theo yêu cầu";
    let now = Utc::now().to_rfc3339();
    if store::update_delegated_task_status(task_id, "cancelled", &row.summary, error, Some(&now)) {
        emit_task_cancelled(state, &row, &row.summary, error);
    }
    let updated = store::delegated_task_by_id(task_id).unwrap_or(row);
    Ok(row_to_dto(updated))
}

fn emit_task_cancelled(state: &AppState, row: &DelegatedTaskRow, summary: &str, error: &str) {
    emit_task_event(
        state,
        row,
        "task_cancelled",
        json!({
            "title": row.title,
            "model": row.assigned_model,
            "summary": summary,
            "error": error,
        }),
    );
    emit_parent_update(state, &row.root_conversation_id, &row.task_id, "cancelled");
}

const TEST_FAILED_FIX_HINT: &str = "Tester phát hiện lỗi. Tạo task sửa lỗi bằng pm_add_task (role coder, scopeFiles theo khuyến nghị), rồi giao lại việc kiểm tra: pm_add_task task tester mới có dependsOn là task sửa lỗi và replaces là task tester này (hoặc delegate_reply để tester cũ chạy lại).";

fn is_tester_task(row: &DelegatedTaskRow) -> bool {
    if report::is_tester_role(&row.role, "") {
        return true;
    }
    store::list_pm_plans_for_root(&row.root_conversation_id)
        .into_iter()
        .find_map(|plan| {
            plan.tasks
                .into_iter()
                .find(|task| task.task_id == row.task_id)
                .map(|task| report::is_tester_role(&task.role, &task.preferred_role_hint))
        })
        .unwrap_or(false)
}

fn is_tester_failure_report(report: Option<&report::TaskReport>) -> bool {
    let Some(report) = report else {
        return false;
    };
    match report.status.as_str() {
        "failed" => true,
        "blocked" => {
            report.issues.iter().any(|s| !s.trim().is_empty())
                && report.recommendations.iter().any(|s| !s.trim().is_empty())
        }
        _ => false,
    }
}

fn failure_kind_for_worker(
    error: &str,
    stopped: bool,
    report: Option<&report::TaskReport>,
    is_tester: bool,
) -> &'static str {
    if stopped || error == store::DELEGATED_TASK_RESTART_ERROR {
        "interrupted"
    } else if error == "fallback_exhausted" {
        "fallback_exhausted"
    } else if is_tester && is_tester_failure_report(report) {
        "test_failed"
    } else {
        failure_kind(error, stopped, report.map(|r| r.status.as_str()))
    }
}

fn failure_kind(error: &str, stopped: bool, report_status: Option<&str>) -> &'static str {
    if stopped || error == store::DELEGATED_TASK_RESTART_ERROR {
        "interrupted"
    } else if error == "fallback_exhausted" {
        "fallback_exhausted"
    } else if report_status == Some("blocked") {
        "worker_blocked"
    } else if error.contains(quota_guard::CEILING_ERROR_MARK) {
        "quota_ceiling"
    } else if chat::retry::is_rate_limit_error(error) {
        "rate_limit"
    } else {
        "cli_error"
    }
}

#[allow(clippy::too_many_arguments)]
fn failure_payload(
    title: &str,
    model: &str,
    kind: &str,
    error: &str,
    summary: &str,
    files: &[String],
    history: Vec<String>,
    retries_used: u32,
    can_resume: bool,
    recommendations: &[String],
    settings: &DelegationSettings,
    root: &str,
) -> Value {
    let mut excluded: HashSet<_> = history
        .iter()
        .filter_map(|entry| entry.split_once(" -> ").map(|(model, _)| model.to_string()))
        .collect();
    excluded.insert(model.to_string());
    if kind == "rate_limit" || kind == "quota_ceiling" {
        // Hết quota (hoặc chạm mức tối thiểu của điều phối viên) thì mọi model cùng nhóm quota (cùng CLI, agy cùng
        // họ) cũng bị ảnh hưởng: không gợi ý lại.
        let failed: Vec<String> = excluded.iter().cloned().collect();
        for rule in &settings.models {
            if failed
                .iter()
                .any(|f| quota_guard::shares_quota_with_coordinator(f, &rule.model))
            {
                excluded.insert(rule.model.clone());
            }
        }
    }
    let mut options = vec!["replace", "skip", "cancel"];
    // `quota_ceiling`: task chưa từng có worker (bị chặn lúc khởi chạy) nên không có gì để resume.
    if can_resume && kind != "quota_ceiling" && retries_used < settings.max_task_retries {
        options.insert(0, "resume");
    }
    let mut payload = json!({
        "title": title,
        "model": model,
        "failureKind": kind,
        "error": error,
        "reportParsed": false,
        "fallbackHistory": history,
        "partial": { "summary": summary, "filesModified": files },
        "retriesUsed": retries_used,
        "maxTaskRetries": settings.max_task_retries,
        "options": options,
        "suggestedModels": selector::suggest_models(settings, &excluded, root),
    });
    match kind {
        "rate_limit" => payload["quotaHint"] = json!(quota_hint(model)),
        "quota_ceiling" => payload["quotaHint"] = json!(ceiling_hint(model, settings, root)),
        "test_failed" => {
            payload["recommendations"] = json!(recommendations);
            payload["fixHint"] = json!(TEST_FAILED_FIX_HINT);
        }
        _ => {}
    }
    payload
}

/// Gợi ý trong `task_failed` khi lỗi `quota_ceiling`: task bị chặn lúc khởi chạy, chưa có worker.
fn ceiling_hint(model: &str, settings: &DelegationSettings, root: &str) -> String {
    let state = quota_guard::view_for_root(settings, root).state;
    let detail = match state.remaining_pct {
        Some(remaining) => format!(
            " (quota 5h còn lại {remaining}% < mức tối thiểu {}%)",
            state.ceiling_pct
        ),
        None => String::new(),
    };
    format!(
        "CLI của điều phối viên đã chạm mức quota 5h còn lại tối thiểu{detail} nên {model} chưa được khởi chạy. Gọi delegate_quota, đổi sang CLI KHÁC bằng pm_add_task (replaces), hoặc pm_skip_task, hoặc chờ quota reset / hạ mức tối thiểu rồi nộp lại."
    )
}

/// Gợi ý ngắn trong `task_failed` khi lỗi `rate_limit`.
fn quota_hint(model: &str) -> String {
    format!(
        "CLI của {model} vừa hết quota. Gọi delegate_quota để xem CLI còn dư, rồi đổi sang CLI KHÁC bằng pm_add_task (replaces); không resume cùng CLI và không chọn lại model cùng nhóm quota."
    )
}

fn task_failed_payload(
    row: &DelegatedTaskRow,
    kind: &str,
    error: &str,
    summary: &str,
    history: Vec<String>,
    report: Option<&report::TaskReport>,
) -> Value {
    let dto = row_to_dto(row.clone());
    let mut partial_files = dto.files_modified;
    if let Some(report) = report {
        partial_files.extend_from_slice(&report.files_changed);
    }
    partial_files.sort();
    partial_files.dedup();
    let recommendations = report.map_or(&[][..], |r| r.recommendations.as_slice());
    let mut payload = failure_payload(
        &row.title,
        &row.assigned_model,
        kind,
        error,
        summary,
        &partial_files,
        history,
        row.retries_used,
        !row.child_conversation_id.is_empty(),
        recommendations,
        &get_settings(),
        &row.root_conversation_id,
    );
    if let Some(report) = report {
        payload["reportParsed"] = json!(true);
        payload["report"] = json!(report);
    }
    payload
}

fn finish_failed_task(
    state: &AppState,
    row: &DelegatedTaskRow,
    kind: &str,
    error: &str,
    summary: &str,
    fallback_history: Vec<String>,
    report: Option<&report::TaskReport>,
) {
    let now = Utc::now().to_rfc3339();
    let status = if kind == "worker_blocked" {
        "blocked"
    } else {
        "failed"
    };
    if store::finish_active_delegated_task(row, status, summary, error, &now) {
        let payload = task_failed_payload(row, kind, error, summary, fallback_history, report);
        emit_task_event(state, row, "task_failed", payload);
        if status == "blocked" {
            emit_task_event(
                state,
                row,
                "task_blocked",
                json!({ "failureKind": kind, "error": error }),
            );
        }
        emit_parent_result(
            state,
            &row.root_conversation_id,
            &row.task_id,
            status,
            Some(kind),
            report.map_or(&[], |r| r.files_changed.as_slice()),
        );
    }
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
    let finish = || WorkerFinish {
        is_ok,
        stopped,
        streaming_text: streaming_text.to_string(),
        error: error.to_string(),
    };
    let row = {
        let mut map = pending_child_roots()
            .lock()
            .unwrap_or_else(|err| err.into_inner());
        if let Some(registration) = map.get_mut(child_id).filter(|child| !child.bound) {
            registration.early_finish = Some(finish());
            return;
        }
        let Some(row) = store::delegated_task_by_child(child_id) else {
            return;
        };
        row
    };
    if matches!(row.status.as_str(), "queued" | "running") {
        let state = state.clone();
        let finish = finish();
        tokio::task::spawn_blocking(move || finish_worker(&state, &row, finish));
    }
}

fn finish_worker(state: &AppState, row: &DelegatedTaskRow, finish: WorkerFinish) {
    let WorkerFinish {
        is_ok,
        stopped,
        ref streaming_text,
        ref error,
    } = finish;
    let error = error.as_str();
    let report = report::parse_report(streaming_text);
    let clean_text = report::strip_report(streaming_text);
    let summary_text = if clean_text.trim().is_empty() {
        report.as_ref().map_or("", |report| report.summary.as_str())
    } else {
        &clean_text
    };
    let summary = summary_text.trim().chars().take(4000).collect::<String>();
    if stopped {
        let error = "Lượt đã dừng";
        let now = Utc::now().to_rfc3339();
        if store::finish_active_delegated_task(row, "cancelled", &summary, error, &now) {
            emit_task_cancelled(state, row, &summary, error);
        }
        return;
    }

    let report_status = report.as_ref().map(|report| report.status.as_str());
    if is_ok && !matches!(report_status, Some("blocked" | "failed")) {
        let now = Utc::now();
        if store::finish_active_delegated_task(row, "completed", &summary, "", &now.to_rfc3339()) {
            let dto = row_to_dto(row.clone());
            let mut files = dto.files_modified.clone();
            if let Some(report) = &report {
                files.extend(report.files_changed.iter().cloned());
                files.sort();
                files.dedup();
            }
            let duration_secs = chrono::DateTime::parse_from_rfc3339(&row.spawned_at)
                .map(|start| (now - start.with_timezone(&Utc)).num_seconds().max(0))
                .unwrap_or(0);
            let report_parsed = report.is_some();
            let report = report.unwrap_or_else(|| {
                report::TaskReport::fallback_done(summary.clone(), dto.files_modified.clone())
            });
            emit_task_event(
                state,
                row,
                "task_completed",
                json!({
                    "title": row.title,
                    "model": row.assigned_model,
                    "summary": summary,
                    "filesModified": files,
                    "durationSecs": duration_secs,
                    "reportParsed": report_parsed,
                    "report": report,
                }),
            );
            emit_parent_result(
                state,
                &row.root_conversation_id,
                &row.task_id,
                "completed",
                None,
                &files,
            );
        }
        return;
    }

    let mut history: Vec<String> =
        serde_json::from_str(&row.fallback_history_json).unwrap_or_default();
    let is_tester = is_tester_task(row);
    let mut kind = failure_kind_for_worker(error, false, report.as_ref(), is_tester);
    let settings = get_settings();
    if kind != "worker_blocked"
        && kind != "test_failed"
        && settings.auto_fallback_on_error
        && selector::is_fallback_error(error)
        && task_plan_ids(row).0.is_empty()
    {
        let mut attempted: HashSet<String> = history
            .iter()
            .filter_map(|h| h.split(" -> ").next().map(str::to_string))
            .collect();
        attempted.insert(row.assigned_model.clone());
        let mut sel_ctx = selector::SelectionContext {
            running_by_model: running_by_model_map(&settings),
            quota_pct_by_model: current_quota_pct_map(),
            attempted,
            requested_model: String::new(),
            preferred_role_hint: row.role.clone(),
            complexity: String::new(),
            ..selector::SelectionContext::default()
        };
        quota_guard::apply_to_context(&mut sel_ctx, &settings, &row.root_conversation_id);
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
                    prompt: report::worker_prompt(&row_clone.prompt_brief),
                    project_path: row_clone.project_path.clone(),
                    conversation_id: String::new(),
                    agent_name: String::new(),
                    model: next_model.clone(),
                    images: Vec::new(),
                    client_message_id: None,
                    pm_mode: false,
                    agy_account_id: None,
                };
                let resp =
                    launch_worker(st.clone(), send_req, row_clone.root_conversation_id.clone())
                        .await;
                tokio::task::spawn_blocking(move || {
                    if !resp.ok || resp.conversation_id.trim().is_empty() {
                        let final_err = if resp.error.is_empty() {
                            format!("Fallback sang {next_model} thất bại")
                        } else {
                            resp.error
                        };
                        finish_failed_task(
                            &st,
                            &row_clone,
                            "fallback_exhausted",
                            &final_err,
                            &summary,
                            history,
                            report.as_ref(),
                        );
                        return;
                    }

                    let child_id = &resp.conversation_id;
                    let early_finish = bind_child(child_id, || {
                        if !store::update_delegated_task_fallback(
                            &row_clone,
                            child_id,
                            provider_source_of_model(&next_model),
                            &next_model,
                            next_attempts,
                            &history_json,
                        ) {
                            return false;
                        }
                        emit_task_event(
                            &st,
                            &row_clone,
                            "task_fallback",
                            json!({ "from": row_clone.assigned_model, "to": next_model, "reason": err_short }),
                        );
                        true
                    });
                    let Ok(early_finish) = early_finish else {
                        let _ = chat::stop_chat_turn(&st, child_id);
                        return;
                    };
                    emit_parent_update(
                        &st,
                        &row_clone.root_conversation_id,
                        &row_clone.task_id,
                        "running",
                    );
                    if let (Some(finish), Some(row)) =
                        (early_finish, store::delegated_task_by_child(child_id))
                    {
                        finish_worker(&st, &row, finish);
                    }
                });
            });
            return;
        }
        kind = failure_kind("fallback_exhausted", false, report_status);
    }

    let issues = report
        .as_ref()
        .map(|report| report.issues.join("; "))
        .unwrap_or_default();
    let error = if matches!(kind, "worker_blocked" | "test_failed") && !issues.trim().is_empty() {
        &issues
    } else if error.trim().is_empty() {
        report
            .as_ref()
            .map(|report| report.summary.trim())
            .filter(|summary| !summary.is_empty())
            .unwrap_or(match kind {
                "worker_blocked" => "Worker báo đang vướng",
                "test_failed" => "Tester phát hiện lỗi",
                _ => "Worker không hoàn thành task",
            })
    } else {
        error
    };
    finish_failed_task(state, row, kind, error, &summary, history, report.as_ref());
}

/// Dừng toàn bộ task con đang chạy và (tùy chọn) dọn metadata khi xóa conversation cha.
pub fn on_parent_deleted(state: &AppState, root_id: &str, permanent: bool) {
    let tasks = store::delegated_tasks_by_root(root_id);
    for task in &tasks {
        if matches!(task.status.as_str(), "queued" | "running") {
            let _ = chat::stop_chat_turn(state, &task.child_conversation_id);
        }
    }
    // cancel_plan xóa deadline dưới cùng khóa với schedule_decision. Khi thức
    // dậy, bộ hẹn giờ phải đọc lại plan và kiểm tra deadline trước khi ghi.
    let plans = store::list_pm_plans_for_root(root_id);
    for plan in &plans {
        let _ = plan::cancel_plan(state, &plan.plan_id, "Cuộc hội thoại cha đã bị xóa.");
    }
    if !permanent {
        return;
    }

    let mut parents: Vec<_> = tasks
        .into_iter()
        .flat_map(|task| [task.parent_conversation_id, task.child_conversation_id])
        .chain(plans.into_iter().map(|plan| plan.parent_conversation_id))
        .filter(|id| !id.is_empty() && id != root_id)
        .collect();
    parents.sort_unstable();
    parents.dedup();
    if !store::delete_pm_data_for_root(root_id, &parents) {
        tracing::error!(root_id, "Không xóa được dữ liệu PM");
        return;
    }
    pending_child_roots()
        .lock()
        .unwrap_or_else(|err| err.into_inner())
        .retain(|_, child| child.root_id != root_id);
    events::reset_idle(root_id);
    for parent in parents {
        events::reset_idle(&parent);
    }
}

/// Khi khởi động server: đánh dấu các task còn kẹt `running` thành `interrupted`.
pub fn reconcile_on_startup() {
    let rows = store::mark_running_delegated_tasks_interrupted();
    if !rows.is_empty() {
        eprintln!(
            "[DELEGATION] Đã đánh dấu {} sub-agent đang chạy trước khi restart sang 'interrupted'",
            rows.len()
        );
    }
    for row in rows {
        let error = store::DELEGATED_TASK_RESTART_ERROR;
        let (plan_id, plan_task_id) = task_plan_ids(&row);
        let mut payload = task_failed_payload(
            &row,
            failure_kind(error, true, None),
            error,
            &report::strip_report(&row.summary)
                .trim()
                .chars()
                .take(4000)
                .collect::<String>(),
            serde_json::from_str(&row.fallback_history_json).unwrap_or_default(),
            report::parse_report(&row.summary).as_ref(),
        );
        payload["planTaskId"] = json!(plan_task_id);
        events::persist(
            &row.parent_conversation_id,
            &plan_id,
            "task_failed",
            &row.task_id,
            payload,
        );
    }
    plan::reconcile_on_startup();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn chain_member_pm_context_names_the_plan_parent_not_the_member() {
        let root = format!("ctx-root-{}", Uuid::new_v4());
        let member = format!("ctx-member-{}", Uuid::new_v4());
        let now = Utc::now().to_rfc3339();
        for (cid, provider, active) in [(&root, "codex-cli", false), (&member, "agy", true)] {
            assert!(store::thread_upsert_member(&store::ThreadMemberRow {
                thread_id: root.clone(),
                conversation_id: cid.clone(),
                provider: provider.to_string(),
                is_active: active,
                created_at: now.clone(),
            }));
        }
        let plan: crate::models::PmPlanDto = serde_json::from_value(json!({
            "planId": format!("ctx-plan-{root}"), "rootConversationId": root,
            "parentConversationId": root, "projectPath": "", "goal": "g", "status": "executing",
            "tasks": [{"id": "T1", "title": "t", "role": "backend", "prompt": "p", "status": "running"}],
            "createdAt": now, "updatedAt": now
        }))
        .unwrap();
        assert!(store::upsert_pm_plan(&plan, None, &[]));
        let settings = DelegationSettings {
            enabled: true,
            ..get_settings()
        };
        let (prompt, commit) =
            inject_pm_context_with(settings, &member, "", "tiếp tục", true, "agy");
        assert!(
            prompt.contains(&format!("- `parentConversationId`: `{root}`")),
            "{prompt}"
        );
        assert!(!prompt.contains(&format!("- `parentConversationId`: `{member}`")));
        assert!(prompt.contains(&format!("- `rootConversationId`: `{root}`")));
        assert_eq!(commit.unwrap().0, root, "ngữ cảnh lưu theo root của chuỗi");
        assert_eq!(pm_parent_for_root(&root), root);
        assert_eq!(pm_parent_for_root("ctx-no-plan"), "ctx-no-plan");
        let _ = store::delete_pm_data_for_root(&root, &[]);
        let _ = store::thread_delete(&root);
    }

    #[test]
    fn old_settings_keep_their_values_and_default_new_fields() {
        let old: DelegationSettings = serde_json::from_value(json!({
            "enabled": false, "maxSubagents": 12, "autoApprovePlan": true,
        }))
        .unwrap();
        assert!(!old.enabled);
        assert_eq!(old.max_subagents, 12);
        assert!(old.auto_approve_plan);
        assert_eq!(
            (
                old.max_task_retries,
                old.decision_timeout_mins,
                old.max_verify_rounds
            ),
            (2, 15, 3)
        );
        let low = sanitize_settings(DelegationSettings {
            max_task_retries: 0,
            decision_timeout_mins: 0,
            max_verify_rounds: 0,
            ..old.clone()
        });
        let high = sanitize_settings(DelegationSettings {
            max_task_retries: 11,
            decision_timeout_mins: 241,
            max_verify_rounds: 11,
            ..old
        });
        assert_eq!(
            (
                low.max_task_retries,
                low.decision_timeout_mins,
                low.max_verify_rounds
            ),
            (0, 1, 1)
        );
        assert_eq!(
            (
                high.max_task_retries,
                high.decision_timeout_mins,
                high.max_verify_rounds
            ),
            (10, 240, 10)
        );
    }

    #[test]
    fn failure_payload_removes_resume_when_the_limit_is_reached() {
        let settings = DelegationSettings::default();
        let payload = |retries_used, can_resume| {
            failure_payload(
                "Task",
                "codex:model",
                "cli_error",
                "Worker đã dừng",
                "Báo cáo dở",
                &["a.rs".to_string()],
                Vec::new(),
                retries_used,
                can_resume,
                &[],
                &settings,
                "root",
            )
        };
        assert_eq!(
            payload(1, true)["options"],
            json!(["resume", "replace", "skip", "cancel"])
        );
        let exhausted = payload(2, true);
        assert_eq!(exhausted["retriesUsed"], 2);
        assert_eq!(exhausted["maxTaskRetries"], 2);
        assert_eq!(exhausted["options"], json!(["replace", "skip", "cancel"]));
        assert_eq!(exhausted["partial"]["filesModified"], json!(["a.rs"]));
        assert_eq!(
            payload(0, false)["options"],
            json!(["replace", "skip", "cancel"])
        );
    }

    #[test]
    fn classifies_worker_failures() {
        assert_eq!(
            failure_kind("API Error: 429 Too Many Requests", false, None),
            "rate_limit"
        );
        assert_eq!(failure_kind("Hết quota", false, None), "rate_limit");
        assert_eq!(
            failure_kind("fallback_exhausted", false, None),
            "fallback_exhausted"
        );
        assert_eq!(failure_kind("", false, Some("blocked")), "worker_blocked");
        assert_eq!(
            failure_kind(store::DELEGATED_TASK_RESTART_ERROR, true, None),
            "interrupted"
        );
        assert_eq!(
            failure_kind("CLI thoát với mã 1", false, Some("failed")),
            "cli_error"
        );
    }

    struct SlotRoot(String);
    impl Drop for SlotRoot {
        fn drop(&mut self) {
            store::delete_pm_data_for_root(&self.0, &[]);
        }
    }

    fn slot_row(root: &str, status: &str) -> DelegatedTaskRow {
        let id = Uuid::new_v4().simple().to_string();
        DelegatedTaskRow {
            task_id: format!("dt-{id}"),
            root_conversation_id: root.to_string(),
            parent_conversation_id: root.to_string(),
            parent_member_source: String::new(),
            parent_step_index: 0,
            depth: 1,
            child_conversation_id: format!("child-{id}"),
            child_provider: "claude-cli".to_string(),
            requested_model: String::new(),
            assigned_model: "claude-cli:test-slot".to_string(),
            title: "slot".to_string(),
            role: "worker".to_string(),
            prompt_brief: String::new(),
            project_path: "/tmp".to_string(),
            status: status.to_string(),
            summary: String::new(),
            error: String::new(),
            fallback_attempts: 0,
            fallback_history_json: "[]".to_string(),
            retries_used: 0,
            spawned_at: Utc::now().to_rfc3339(),
            finished_at: None,
            updated_at: Utc::now().to_rfc3339(),
        }
    }

    #[test]
    fn finished_subagents_return_their_slot() {
        let root = SlotRoot(format!("test-slot-root-{}", Uuid::new_v4()));
        let before = pm_mode_status(&root.0);
        assert_eq!((before.used_subagents, before.running_subagents), (0, 0));

        // Xong, lỗi, bị ngắt, hủy: đều đã trả slot. Chỉ task đang chạy giữ slot.
        for status in [
            "completed",
            "completed",
            "failed",
            "interrupted",
            "cancelled",
        ] {
            assert!(store::insert_delegated_task(&slot_row(&root.0, status)));
        }
        let finished = pm_mode_status(&root.0);
        assert_eq!(finished.used_subagents, 0);
        assert_eq!(finished.remaining_subagents, finished.max_subagents);

        assert!(store::insert_delegated_task(&slot_row(&root.0, "running")));
        let busy = pm_mode_status(&root.0);
        assert_eq!(busy.used_subagents, 1);
        assert_eq!(busy.running_subagents, 1);
        assert_eq!(busy.remaining_subagents, busy.max_subagents - 1);
    }

    #[test]
    fn active_limit_is_the_smaller_of_slots_and_concurrency() {
        let mut s = DelegationSettings {
            max_subagents: 3,
            max_concurrent_total: 6,
            ..Default::default()
        };
        assert_eq!(max_active_subagents(&s), 3);
        s.max_subagents = 8;
        s.max_concurrent_total = 2;
        assert_eq!(max_active_subagents(&s), 2);
        s.max_subagents = 0;
        assert_eq!(max_active_subagents(&s), 1);
    }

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

    fn child_stream(text: &str, running: bool) -> crate::models::ChatTurnStreamState {
        crate::models::ChatTurnStreamState {
            conversation_id: "test-deleg-child-stream".to_string(),
            project_path: String::new(),
            user_prompt: String::new(),
            streaming_text: text.to_string(),
            is_running: running,
            active_step_type: "text".to_string(),
            started_at: String::new(),
            error: String::new(),
            thinking_text: String::new(),
            thinking_tokens: 0,
            awaiting_answer: false,
            verification_url: String::new(),
            permission_request: None,
            background_tasks: Vec::new(),
            provider: "claude-cli".to_string(),
            model: String::new(),
        }
    }

    #[test]
    fn child_stream_payload_is_keyed_by_task_and_root() {
        let p = child_stream_payload("root-1", "task-9", &child_stream("xin chào", true), 1500);
        assert_eq!(p["rootConversationId"], "root-1");
        assert_eq!(p["taskId"], "task-9");
        assert_eq!(p["conversationId"], "test-deleg-child-stream");
        assert_eq!(p["streamingText"], "xin chào");
        assert_eq!(p["isRunning"], true);
        assert_eq!(p["activeStepType"], "text");
    }

    #[test]
    fn child_stream_payload_keeps_tail_by_chars_not_bytes() {
        // Tiếng Việt có ký tự nhiều byte: cắt theo ký tự, không được panic giữa UTF-8
        let text = "ắềộ".repeat(10); // 30 ký tự
        let p = child_stream_payload("r", "t", &child_stream(&text, true), 4);
        // 30 ký tự "ắềộ"×10: 4 ký tự cuối là "ộắềộ"
        assert_eq!(p["streamingText"], "ộắềộ");
    }

    #[test]
    fn child_stream_payload_final_state_clears_running() {
        let p = child_stream_payload("r", "t", &child_stream("xong", false), 1500);
        assert_eq!(p["isRunning"], false);
        assert_eq!(p["streamingText"], "xong");
    }

    #[test]
    fn rate_limit_failure_has_quota_hint_and_drops_same_quota_group_models() {
        let settings = DelegationSettings {
            enabled: true,
            models: ["claude-cli:a", "claude-cli:b", "codex:gpt-x"]
                .iter()
                .map(|m| crate::models::DelegationModelRule {
                    model: m.to_string(),
                    enabled: true,
                    role_hint: String::new(),
                    max_concurrent: 2,
                    skip_when_quota_below_pct: None,
                    complexities: Vec::new(),
                })
                .collect(),
            ..DelegationSettings::default()
        };
        let payload = failure_payload(
            "T",
            "claude-cli:a",
            "rate_limit",
            "hit your limit",
            "",
            &[],
            Vec::new(),
            0,
            true,
            &[],
            &settings,
            "",
        );
        assert!(payload["quotaHint"]
            .as_str()
            .unwrap()
            .contains("delegate_quota"));
        let suggested: Vec<_> = payload["suggestedModels"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|m| m.as_str())
            .collect();
        assert!(!suggested.contains(&"claude-cli:b"), "{suggested:?}");
        let other = failure_payload(
            "T",
            "claude-cli:a",
            "cli_error",
            "boom",
            "",
            &[],
            Vec::new(),
            0,
            true,
            &[],
            &settings,
            "",
        );
        assert!(other.get("quotaHint").is_none());
    }

    #[test]
    fn quota_ceiling_failure_has_no_resume_and_filters_the_blocked_cli() {
        let settings = DelegationSettings {
            enabled: true,
            models: ["claude-cli:a", "claude-cli:b", "codex:gpt-x"]
                .iter()
                .map(|m| crate::models::DelegationModelRule {
                    model: m.to_string(),
                    enabled: true,
                    role_hint: String::new(),
                    max_concurrent: 2,
                    skip_when_quota_below_pct: None,
                    complexities: Vec::new(),
                })
                .collect(),
            ..DelegationSettings::default()
        };
        let payload = |can_resume| {
            failure_payload(
                "T",
                "claude-cli:a",
                "quota_ceiling",
                "Model claude-cli:a bị chặn: quota 5h còn lại 15% < mức tối thiểu 20%.",
                "",
                &[],
                Vec::new(),
                0,
                can_resume,
                &[],
                &settings,
                "",
            )
        };
        // Dù có thể resume thì task bị chặn lúc khởi chạy cũng không có tuỳ chọn resume.
        for can_resume in [false, true] {
            let p = payload(can_resume);
            assert_eq!(p["options"], json!(["replace", "skip", "cancel"]));
            assert_eq!(p["suggestedModels"], json!(["codex:gpt-x"]));
            let hint = p["quotaHint"].as_str().unwrap();
            assert!(hint.contains("delegate_quota") && hint.contains("pm_add_task"));
            assert!(hint.contains("claude-cli:a"));
        }
        // Các loại lỗi khác không bị ảnh hưởng.
        let other = failure_payload(
            "T",
            "claude-cli:a",
            "cli_error",
            "boom",
            "",
            &[],
            Vec::new(),
            0,
            true,
            &[],
            &settings,
            "",
        );
        assert_eq!(
            other["options"],
            json!(["resume", "replace", "skip", "cancel"])
        );
        assert!(other.get("quotaHint").is_none());
    }

    #[test]
    fn requested_model_is_only_blocked_when_ceiling_applies_to_its_cli() {
        let ctx = |ceiling_pct, remaining_pct, model: &str| selector::SelectionContext {
            coordinator_model: "claude-cli:claude-opus-5-5-high".into(),
            requested_model: model.into(),
            ceiling: quota_guard::CeilingState {
                ceiling_pct,
                remaining_pct,
            },
            ..Default::default()
        };
        let claude = "claude-cli:claude-haiku-5-5-low";
        let err = reject_blocked_requested_model(&ctx(20, Some(15), claude)).unwrap_err();
        assert_eq!(err.0, 409);
        assert_eq!(failure_kind(&err.1, false, None), "quota_ceiling");
        // Trần 0, không có dữ liệu quota, còn đúng bằng mức, CLI khác, model để trống: không chặn.
        assert!(reject_blocked_requested_model(&ctx(0, Some(5), claude)).is_ok());
        assert!(reject_blocked_requested_model(&ctx(20, None, claude)).is_ok());
        assert!(reject_blocked_requested_model(&ctx(20, Some(20), claude)).is_ok());
        assert!(reject_blocked_requested_model(&ctx(20, Some(15), "codex:gpt-6-sol-low")).is_ok());
        assert!(reject_blocked_requested_model(&ctx(20, Some(15), "")).is_ok());
    }

    #[test]
    fn coordinator_quota_ceiling_is_clamped_and_round_trips_as_camel_case() {
        let clamp = |v: u8| {
            sanitize_settings(DelegationSettings {
                coordinator_quota_ceiling_pct: v,
                ..Default::default()
            })
            .coordinator_quota_ceiling_pct
        };
        assert_eq!(
            (clamp(0), clamp(80), clamp(100), clamp(150)),
            (0, 80, 100, 100)
        );
        assert_eq!(
            DelegationSettings::default().coordinator_quota_ceiling_pct,
            0
        );

        let saved = DelegationSettings {
            coordinator_quota_ceiling_pct: 80,
            ..Default::default()
        };
        let json = serde_json::to_value(&saved).unwrap();
        assert_eq!(json["coordinatorQuotaCeilingPct"], 80);
        let back: DelegationSettings = serde_json::from_value(json).unwrap();
        assert_eq!(back, saved);
        // Cấu hình cũ chưa có trường: mặc định tắt
        let old: DelegationSettings = serde_json::from_str(r#"{"enabled":true}"#).unwrap();
        assert_eq!(old.coordinator_quota_ceiling_pct, 0);
    }

    #[test]
    fn ceiling_errors_map_to_their_own_failure_kind() {
        let reason = quota_guard::CeilingHit {
            remaining: 15,
            ceiling: 20,
        }
        .selection_reason();
        let error = selector::SelectionError::AllModelsUnavailable(format!("m: {reason}"));
        assert_eq!(failure_kind(&error.message(), false, None), "quota_ceiling");
        assert_eq!(failure_kind("API Error: 429", false, None), "rate_limit");
    }

    #[test]
    fn classifies_test_failed_distinct_from_cli_error_and_worker_blocked() {
        let mk_report = |status: &str, issues: &[&str], recs: &[&str]| report::TaskReport {
            core: crate::models::TaskReport {
                status: status.to_string(),
                summary: "Kết quả".to_string(),
                files_changed: Vec::new(),
                checks: Vec::new(),
                issues: issues.iter().map(|s| s.to_string()).collect(),
            },
            recommendations: recs.iter().map(|s| s.to_string()).collect(),
        };

        let failed_rep = mk_report("failed", &["cargo test fail"], &["Sửa src/a.rs"]);
        let blocked_with_both = mk_report("blocked", &["lỗi assert"], &["Sửa hàm foo"]);
        let blocked_no_recs = mk_report("blocked", &["thiếu env"], &[]);
        let blocked_no_issues = mk_report("blocked", &[], &["gợi ý"]);

        assert_eq!(
            failure_kind_for_worker("", false, Some(&failed_rep), true),
            "test_failed"
        );
        assert_eq!(
            failure_kind_for_worker("", false, Some(&blocked_with_both), true),
            "test_failed"
        );
        assert_eq!(
            failure_kind_for_worker("", false, Some(&blocked_no_recs), true),
            "worker_blocked"
        );
        assert_eq!(
            failure_kind_for_worker("", false, Some(&blocked_no_issues), true),
            "worker_blocked"
        );
        assert_eq!(
            failure_kind_for_worker("CLI thoát với mã 1", false, None, true),
            "cli_error"
        );
        // Không phải tester thì giữ phân loại cũ.
        assert_eq!(
            failure_kind_for_worker("", false, Some(&failed_rep), false),
            "cli_error"
        );
        assert_eq!(
            failure_kind_for_worker("", false, Some(&blocked_with_both), false),
            "worker_blocked"
        );
    }

    #[test]
    fn test_failed_payload_includes_resume_recommendations_and_fix_hint() {
        let settings = DelegationSettings::default();
        let recs = vec![
            "Sửa hàm add trong src/calc.rs".to_string(),
            "Giao coder rồi chạy lại cargo test".to_string(),
        ];
        let payload = failure_payload(
            "T-test",
            "claude-cli:sonnet",
            "test_failed",
            "src/calc.rs:12 expected 4 got 5",
            "1 test fail",
            &[],
            Vec::new(),
            0,
            true,
            &recs,
            &settings,
            "root",
        );
        assert_eq!(payload["failureKind"], "test_failed");
        assert_eq!(
            payload["options"],
            json!(["resume", "replace", "skip", "cancel"])
        );
        assert_eq!(payload["recommendations"], json!(recs));
        assert_eq!(payload["fixHint"], TEST_FAILED_FIX_HINT);
        assert!(payload.get("quotaHint").is_none());

        // Hết lượt thử lại thì bỏ resume nhưng vẫn giữ recommendations và fixHint.
        let capped = failure_payload(
            "T-test",
            "claude-cli:sonnet",
            "test_failed",
            "vẫn lỗi",
            "",
            &[],
            Vec::new(),
            settings.max_task_retries,
            true,
            &recs,
            &settings,
            "root",
        );
        assert_eq!(capped["options"], json!(["replace", "skip", "cancel"]));
        assert_eq!(capped["recommendations"], json!(recs));
        assert_eq!(capped["fixHint"], TEST_FAILED_FIX_HINT);

        // Loại lỗi khác không thêm recommendations hay fixHint.
        let other = failure_payload(
            "T-code",
            "claude-cli:sonnet",
            "cli_error",
            "boom",
            "",
            &[],
            Vec::new(),
            0,
            true,
            &recs,
            &settings,
            "root",
        );
        assert!(other.get("recommendations").is_none());
        assert!(other.get("fixHint").is_none());
    }

    fn reply_row(root: &str, child: &str, model: &str, provider: &str) -> DelegatedTaskRow {
        let now = Utc::now().to_rfc3339();
        DelegatedTaskRow {
            task_id: format!("dt-{}", Uuid::new_v4().simple()),
            root_conversation_id: root.to_string(),
            parent_conversation_id: root.to_string(),
            parent_member_source: String::new(),
            parent_step_index: 0,
            depth: 1,
            child_conversation_id: child.to_string(),
            child_provider: provider.to_string(),
            requested_model: String::new(),
            assigned_model: model.to_string(),
            title: "reply account".into(),
            role: "worker".into(),
            prompt_brief: "p".into(),
            project_path: "/tmp".into(),
            status: "failed".into(),
            summary: String::new(),
            error: "boom".into(),
            fallback_attempts: 0,
            fallback_history_json: "[]".into(),
            retries_used: 0,
            spawned_at: now.clone(),
            finished_at: Some(now.clone()),
            updated_at: now,
        }
    }

    #[test]
    fn reply_account_mismatch_covers_agy_claude_and_codex() {
        let child = format!("reply-acc-{}", Uuid::new_v4());
        // Worker chạy ở tài khoản chính (chưa gắn): chỉ model của tài khoản chính được tiếp tục
        for (main, sandbox, name) in [
            (
                "agy:gemini-4-neon-high",
                "agy:gemini-4-neon-high@sb-aaaaaaaaaaaa",
                "agy",
            ),
            (
                "claude-cli:claude-opus-5-5-high",
                "claude-cli:claude-opus-5-5-high@sb-aaaaaaaaaaaa",
                "Claude",
            ),
            (
                "codex:gpt-6-sol-high",
                "codex:gpt-6-sol-high@sb-aaaaaaaaaaaa",
                "Codex",
            ),
        ] {
            assert_eq!(reply_account_mismatch(main, &child), None, "{main}");
            let error = reply_account_mismatch(sandbox, &child).expect(sandbox);
            assert!(error.contains(&format!("tài khoản {name} khác")), "{error}");
        }
    }

    #[tokio::test]
    async fn reply_to_a_worker_with_a_different_claude_or_codex_account_is_conflict() {
        let (_, io) = socketioxide::SocketIo::new_layer();
        io.ns("/", || {});
        for (provider, model) in [
            (
                "claude-cli",
                "claude-cli:claude-opus-5-5-high@sb-bbbbbbbbbbbb",
            ),
            (chat::CODEX_SOURCE, "codex:gpt-6-sol-high@sb-bbbbbbbbbbbb"),
        ] {
            let root = format!("reply-acc-root-{}", Uuid::new_v4());
            let child = format!("{root}-worker");
            let row = reply_row(&root, &child, model, provider);
            assert!(store::insert_delegated_task(&row));
            // Worker chạy ở tài khoản chính nhưng task gán model của tài khoản sandbox
            let result = reply_task(
                AppState::new(io.clone()),
                DelegationReplyRequest {
                    task_id: row.task_id.clone(),
                    prompt: "tiếp tục".into(),
                    model: None,
                },
            )
            .await;
            store::cleanup_pm_recovery_test(&root, std::slice::from_ref(&child));
            let (code, error) = result.expect_err(model);
            assert_eq!(code, 409, "{error}");
            assert!(error.contains("tài khoản"), "{error}");
        }
    }

    struct LocalWorker {
        root: String,
        settings: DelegationSettings,
        children: Vec<String>,
    }

    thread_local! {
        static LOCAL_WORKER: std::cell::RefCell<Option<LocalWorker>> =
            const { std::cell::RefCell::new(None) };
    }

    pub(super) fn local_worker_settings() -> Option<DelegationSettings> {
        LOCAL_WORKER.with(|slot| slot.borrow().as_ref().map(|w| w.settings.clone()))
    }

    pub(super) fn local_worker_launch(
        root: &str,
        request: &ChatSendRequest,
    ) -> Option<crate::models::ChatSendResponse> {
        LOCAL_WORKER.with(|slot| {
            let mut slot = slot.borrow_mut();
            let worker = slot.as_mut()?;
            if worker.root != root {
                return None;
            }
            let child = if request.conversation_id.is_empty() {
                let child = format!("{root}-worker-{}", Uuid::new_v4());
                worker.children.push(child.clone());
                child
            } else {
                request.conversation_id.clone()
            };
            register_child_mapping(&child, root);
            Some(crate::models::ChatSendResponse {
                ok: true,
                conversation_id: child,
                project_path: request.project_path.clone(),
                error: String::new(),
                source: provider_source_of_model(&request.model).into(),
                delivery: String::new(),
            })
        })
    }

    struct LocalPlanFixture {
        root: String,
        plan_id: String,
        state: AppState,
    }

    impl LocalPlanFixture {
        fn new() -> Self {
            let (_, io) = socketioxide::SocketIo::new_layer();
            io.ns("/", || {});
            let root = format!("test-pm-tester-loop-{}", Uuid::new_v4());
            let model = format!("claude-cli:{root}-worker");
            let settings = DelegationSettings {
                enabled: true,
                models: vec![crate::models::DelegationModelRule {
                    model,
                    enabled: true,
                    role_hint: String::new(),
                    max_concurrent: 4,
                    skip_when_quota_below_pct: None,
                    complexities: Vec::new(),
                }],
                max_subagents: 4,
                max_concurrent_total: 2,
                ..DelegationSettings::default()
            };
            assert!(LOCAL_WORKER
                .replace(Some(LocalWorker {
                    root: root.clone(),
                    settings,
                    children: Vec::new(),
                }))
                .is_none());
            Self {
                plan_id: format!("{root}-plan"),
                root,
                state: AppState::new(io),
            }
        }

        fn model(&self) -> String {
            local_worker_settings().unwrap().models[0].model.clone()
        }

        fn register_child(&self, child: &str) {
            LOCAL_WORKER.with(|slot| {
                slot.borrow_mut()
                    .as_mut()
                    .unwrap()
                    .children
                    .push(child.to_string())
            });
        }

        fn read_plan(&self) -> crate::models::PmPlanDto {
            store::pm_plan_by_id(&self.plan_id).unwrap()
        }

        fn events(&self, kind: &str) -> Vec<crate::models::PmEventDto> {
            store::pm_events_after(&self.root, 0, usize::MAX)
                .into_iter()
                .filter(|e| e.kind == kind)
                .collect()
        }
    }

    impl Drop for LocalPlanFixture {
        fn drop(&mut self) {
            let worker = LOCAL_WORKER.take().unwrap();
            pending_child_roots()
                .lock()
                .unwrap_or_else(|err| err.into_inner())
                .retain(|_, entry| entry.root_id != self.root);
            store::cleanup_pm_recovery_test(&self.root, &worker.children);
        }
    }

    #[tokio::test]
    async fn tester_failure_fix_and_retest_loop_runs_in_order_and_reaches_verifying() {
        let f = LocalPlanFixture::new();
        let now = Utc::now().to_rfc3339();
        let child_id = format!("{}-tester-1", f.root);
        f.register_child(&child_id);
        let tester_row = DelegatedTaskRow {
            task_id: format!("{}-dt-test", f.root),
            root_conversation_id: f.root.clone(),
            parent_conversation_id: f.root.clone(),
            parent_member_source: String::new(),
            parent_step_index: 0,
            depth: 1,
            child_conversation_id: child_id.clone(),
            child_provider: "claude-cli".into(),
            requested_model: String::new(),
            assigned_model: f.model(),
            title: "T-test · Kiểm thử".into(),
            // Dùng role=worker + preferredRoleHint chứa tester để kiểm chứng nhận diện qua hint.
            role: "worker".into(),
            prompt_brief: "Chạy kiểm thử".into(),
            project_path: "/tmp".into(),
            status: "running".into(),
            summary: String::new(),
            error: String::new(),
            fallback_attempts: 0,
            fallback_history_json: "[]".into(),
            retries_used: 0,
            spawned_at: now.clone(),
            finished_at: None,
            updated_at: now.clone(),
        };
        assert!(store::insert_delegated_task(&tester_row));

        let plan: crate::models::PmPlanDto = serde_json::from_value(json!({
            "planId": f.plan_id,
            "rootConversationId": f.root,
            "parentConversationId": f.root,
            "projectPath": "/tmp",
            "goal": "Kiểm chứng vòng tester -> sửa -> test lại",
            "status": "executing",
            "tasks": [
                {
                    "id": "T-test",
                    "title": "Kiểm thử",
                    "role": "worker",
                    "preferredRoleHint": "qa-tester",
                    "assignedModel": f.model(),
                    "wave": 0,
                    "dependsOn": [],
                    "prompt": "Chạy cargo test",
                    "estimatedComplexity": "small",
                    "status": "running",
                    "taskId": tester_row.task_id,
                    "childConversationId": child_id
                },
                {
                    "id": "T-dep",
                    "title": "Đóng gói sau test",
                    "role": "worker",
                    "assignedModel": f.model(),
                    "wave": 1,
                    "dependsOn": ["T-test"],
                    "prompt": "Hoàn tất sau khi test đạt",
                    "estimatedComplexity": "small",
                    "status": "planned"
                }
            ],
            "createdAt": now,
            "updatedAt": now
        }))
        .unwrap();
        assert!(store::upsert_pm_plan(&plan, None, &[]));

        // 1. Tester báo lỗi kèm khuyến nghị.
        let recs = json!([
            "Sửa hàm add trong src/calc.rs để trả về a + b",
            "Giao worker coder sửa rồi chạy lại cargo test"
        ]);
        let report_json = json!({
            "status": "failed",
            "summary": "1 ca kiểm thử thất bại",
            "filesChanged": [],
            "checks": ["cargo test -> 1 failed"],
            "issues": ["src/calc.rs:12 expected 4 got 5"],
            "recommendations": recs
        });
        finish_worker(
            &f.state,
            &tester_row,
            WorkerFinish {
                is_ok: true,
                stopped: false,
                streaming_text: format!("<muop-report>{report_json}</muop-report>"),
                error: String::new(),
            },
        );
        plan::dispatch_ready_tasks(f.state.clone(), &f.plan_id).await;

        let failed = f.events("task_failed");
        assert_eq!(failed.len(), 1);
        assert_eq!(failed[0].payload["failureKind"], "test_failed");
        assert_eq!(failed[0].payload["recommendations"], recs);
        assert_eq!(failed[0].payload["fixHint"], TEST_FAILED_FIX_HINT);
        assert_eq!(
            failed[0].payload["options"],
            json!(["resume", "replace", "skip", "cancel"])
        );
        assert_eq!(failed[0].payload["reportParsed"], true);
        assert_eq!(failed[0].payload["report"]["recommendations"], recs);

        let after_fail = f.read_plan();
        assert_eq!(after_fail.tasks[0].status, "failed");
        assert_eq!(after_fail.tasks[0].failure_kind, "test_failed");
        assert_eq!(after_fail.tasks[1].status, "blocked");
        assert_eq!(f.events("task_blocked").len(), 1);
        let decisions = f.events("decision_required");
        assert_eq!(decisions.len(), 1);
        assert_eq!(
            decisions[0].payload["pending"][0]["failureKind"],
            "test_failed"
        );

        // 2. PM thêm task sửa lỗi T-fix.
        let fix_input: crate::models::PmPlanSubmitTask = serde_json::from_value(json!({
            "id": "T-fix",
            "title": "Sửa hàm add",
            "role": "coder",
            "model": "claude-cli:claude-sonnet-5-5-high",
            "scopeFiles": ["src/calc.rs"],
            "dependsOn": [],
            "prompt": "Sửa hàm add trả về a + b"
        }))
        .unwrap();
        let after_fix_add = plan::add_task(&f.state, &f.plan_id, fix_input, None)
            .await
            .unwrap();
        let fix_task = after_fix_add
            .tasks
            .iter()
            .find(|t| t.id == "T-fix")
            .unwrap();
        assert_eq!(fix_task.status, "running");
        assert!(!fix_task.task_id.is_empty());

        // 3. Thử tạo vòng phụ thuộc khi replaces: bị 400 và không thay đổi kế hoạch.
        let bad_cycle: crate::models::PmPlanSubmitTask = serde_json::from_value(json!({
            "id": "T-cycle",
            "title": "Vòng lặp",
            "role": "tester",
            "dependsOn": ["T-dep"],
            "prompt": "Không hợp lệ"
        }))
        .unwrap();
        assert_eq!(
            plan::add_task(&f.state, &f.plan_id, bad_cycle, Some("T-test"))
                .await
                .unwrap_err()
                .0,
            400
        );
        let unchanged = f.read_plan();
        assert_eq!(unchanged.tasks[0].status, "failed");
        assert_eq!(unchanged.tasks[1].depends_on, ["T-test"]);
        assert!(unchanged.tasks.iter().all(|t| t.id != "T-cycle"));

        // 4. PM thêm tester mới T-retest phụ thuộc T-fix và replaces T-test.
        let retest_input: crate::models::PmPlanSubmitTask = serde_json::from_value(json!({
            "id": "T-retest",
            "title": "Kiểm thử lại",
            "role": "tester",
            "model": "claude-cli:claude-sonnet-5-5-high",
            "dependsOn": ["T-fix"],
            "prompt": "Chạy lại cargo test"
        }))
        .unwrap();
        let after_retest_add = plan::add_task(&f.state, &f.plan_id, retest_input, Some("T-test"))
            .await
            .unwrap();
        assert_eq!(after_retest_add.tasks[0].status, "superseded");
        assert_eq!(after_retest_add.tasks[1].depends_on, ["T-retest"]);
        let retest_task = after_retest_add
            .tasks
            .iter()
            .find(|t| t.id == "T-retest")
            .unwrap();
        // T-retest CHƯA được chạy vì T-fix đang chạy.
        assert_eq!(retest_task.status, "planned");
        assert!(retest_task.task_id.is_empty());
        assert_eq!(
            f.events("task_superseded")[0].payload["replacementPlanTaskId"],
            "T-retest"
        );

        // 5. T-fix hoàn tất -> T-retest mới bắt đầu chạy.
        let fix_row = store::delegated_task_by_id(&fix_task.task_id).unwrap();
        finish_worker(
            &f.state,
            &fix_row,
            WorkerFinish {
                is_ok: true,
                stopped: false,
                streaming_text: "<muop-report>{\"status\":\"done\",\"summary\":\"Đã sửa add\",\"filesChanged\":[\"src/calc.rs\"]}</muop-report>".into(),
                error: String::new(),
            },
        );
        plan::dispatch_ready_tasks(f.state.clone(), &f.plan_id).await;
        let after_fix_done = f.read_plan();
        let retest_running = after_fix_done
            .tasks
            .iter()
            .find(|t| t.id == "T-retest")
            .unwrap();
        assert_eq!(retest_running.status, "running");
        assert!(!retest_running.task_id.is_empty());
        assert_ne!(after_fix_done.tasks[1].status, "running");

        // 6. T-retest đạt (kèm khuyến nghị tùy chọn) -> T-dep bắt đầu chạy.
        let retest_row = store::delegated_task_by_id(&retest_running.task_id).unwrap();
        finish_worker(
            &f.state,
            &retest_row,
            WorkerFinish {
                is_ok: true,
                stopped: false,
                streaming_text: "<muop-report>{\"status\":\"done\",\"summary\":\"Tất cả test đạt\",\"checks\":[\"cargo test -> 1 passed\"],\"recommendations\":[\"Có thể thêm test số âm\"]}</muop-report>".into(),
                error: String::new(),
            },
        );
        plan::dispatch_ready_tasks(f.state.clone(), &f.plan_id).await;
        let completed_retest = f
            .events("task_completed")
            .into_iter()
            .find(|e| e.task_id == retest_row.task_id)
            .unwrap();
        assert_eq!(
            completed_retest.payload["report"]["recommendations"],
            json!(["Có thể thêm test số âm"])
        );

        let after_retest_done = f.read_plan();
        assert_eq!(after_retest_done.tasks[1].status, "running");
        let dep_row = store::delegated_task_by_id(&after_retest_done.tasks[1].task_id).unwrap();
        finish_worker(
            &f.state,
            &dep_row,
            WorkerFinish {
                is_ok: true,
                stopped: false,
                streaming_text:
                    "<muop-report>{\"status\":\"done\",\"summary\":\"Đã đóng gói\"}</muop-report>"
                        .into(),
                error: String::new(),
            },
        );
        plan::dispatch_ready_tasks(f.state.clone(), &f.plan_id).await;

        let final_plan = f.read_plan();
        assert_eq!(final_plan.status, "verifying");
        assert_ne!(final_plan.status, "unresolved");
        assert_eq!(f.events("verify_requested").len(), 1);
    }

    #[tokio::test]
    async fn tester_blocked_with_issues_and_recommendations_maps_to_test_failed() {
        let f = LocalPlanFixture::new();
        let now = Utc::now().to_rfc3339();
        let child_id = format!("{}-tester-blocked", f.root);
        f.register_child(&child_id);
        let row = DelegatedTaskRow {
            task_id: format!("{}-dt-blocked-tester", f.root),
            root_conversation_id: f.root.clone(),
            parent_conversation_id: f.root.clone(),
            parent_member_source: String::new(),
            parent_step_index: 0,
            depth: 1,
            child_conversation_id: child_id,
            child_provider: "claude-cli".into(),
            requested_model: String::new(),
            assigned_model: f.model(),
            title: "QA".into(),
            role: "QA".into(),
            prompt_brief: "Kiểm thử".into(),
            project_path: "/tmp".into(),
            status: "running".into(),
            summary: String::new(),
            error: String::new(),
            fallback_attempts: 0,
            fallback_history_json: "[]".into(),
            retries_used: 0,
            spawned_at: now.clone(),
            finished_at: None,
            updated_at: now,
        };
        assert!(store::insert_delegated_task(&row));

        finish_worker(
            &f.state,
            &row,
            WorkerFinish {
                is_ok: true,
                stopped: false,
                streaming_text: "<muop-report>{\"status\":\"blocked\",\"summary\":\"Không vượt qua kiểm thử\",\"issues\":[\"HTTP 500 ở /api/items\"],\"recommendations\":[\"Sửa handler items trong server/src/api/items.rs\"]}</muop-report>".into(),
                error: String::new(),
            },
        );

        assert_eq!(
            store::delegated_task_by_id(&row.task_id).unwrap().status,
            "failed"
        );
        let failed = f.events("task_failed");
        assert_eq!(failed.len(), 1);
        assert_eq!(failed[0].payload["failureKind"], "test_failed");
        assert_eq!(
            failed[0].payload["recommendations"],
            json!(["Sửa handler items trong server/src/api/items.rs"])
        );
        assert_eq!(failed[0].payload["fixHint"], TEST_FAILED_FIX_HINT);
        assert!(f.events("task_blocked").is_empty());
    }

    #[tokio::test]
    async fn opencode_worker_runs_reports_completed_failed_and_replies() {
        let f = LocalPlanFixture::new();
        let oc_model = "opencode:opencode/deepseek-v4.1-flash-free#low";
        let oc_model_alt = "opencode:muse/muse-glimmer-1.5";
        assert_eq!(provider_source_of_model(oc_model), chat::OPENCODE_SOURCE);
        assert!(reply_account_mismatch(oc_model, "ses_test").is_none());

        // Bổ sung model opencode:* vào bảng ưu tiên với ngưỡng quota tối thiểu để chứng minh quota n/a không chặn.
        LOCAL_WORKER.with(|slot| {
            let mut w = slot.borrow_mut();
            let worker = w.as_mut().unwrap();
            worker
                .settings
                .models
                .push(crate::models::DelegationModelRule {
                    model: oc_model.to_string(),
                    enabled: true,
                    role_hint: "backend".to_string(),
                    max_concurrent: 2,
                    skip_when_quota_below_pct: Some(50),
                    complexities: vec!["small".to_string(), "medium".to_string()],
                });
            worker
                .settings
                .models
                .push(crate::models::DelegationModelRule {
                    model: oc_model_alt.to_string(),
                    enabled: true,
                    role_hint: "general".to_string(),
                    max_concurrent: 1,
                    skip_when_quota_below_pct: Some(80),
                    complexities: vec!["large".to_string()],
                });
        });

        let (dto, _) = start_task(
            f.state.clone(),
            DelegationStartRequest {
                parent_conversation_id: f.root.clone(),
                project_path: "/tmp".to_string(),
                prompt: "Viết hàm tiện ích".to_string(),
                model: oc_model.to_string(),
                title: "Worker OpenCode thành công".to_string(),
                role: "backend".to_string(),
                preferred_role_hint: "backend".to_string(),
                parent_step_index: 1,
            },
        )
        .await
        .expect("worker opencode phải khởi chạy được");
        assert_eq!(dto.child_provider, chat::OPENCODE_SOURCE);
        assert_eq!(dto.assigned_model, oc_model);
        assert_eq!(dto.status, "running");

        let row = store::delegated_task_by_id(&dto.task_id).unwrap();
        finish_worker(
            &f.state,
            &row,
            WorkerFinish {
                is_ok: true,
                stopped: false,
                streaming_text: "<muop-report>{\"status\":\"done\",\"summary\":\"Xong\",\"filesChanged\":[\"a.rs\"],\"checks\":[\"cargo check\"],\"issues\":[]}</muop-report>".into(),
                error: String::new(),
            },
        );
        let done_events = f.events("task_completed");
        assert_eq!(done_events.len(), 1);
        assert_eq!(done_events[0].payload["model"], oc_model);
        assert_eq!(done_events[0].payload["reportParsed"], true);
        assert_eq!(
            store::delegated_task_by_id(&dto.task_id).unwrap().status,
            "completed"
        );

        // Lượt worker thứ hai báo failed, sau đó reply sang model opencode khác thành công, nhưng reply sang claude bị 409.
        let (dto2, _) = start_task(
            f.state.clone(),
            DelegationStartRequest {
                parent_conversation_id: f.root.clone(),
                project_path: "/tmp".to_string(),
                prompt: "Kiểm tra lỗi".to_string(),
                model: oc_model.to_string(),
                title: "Worker OpenCode lỗi".to_string(),
                role: "backend".to_string(),
                preferred_role_hint: String::new(),
                parent_step_index: 2,
            },
        )
        .await
        .expect("worker opencode 2 phải khởi chạy được");
        let row2 = store::delegated_task_by_id(&dto2.task_id).unwrap();
        finish_worker(
            &f.state,
            &row2,
            WorkerFinish {
                is_ok: false,
                stopped: false,
                streaming_text: String::new(),
                error: "OpenCode trả về lỗi HTTP 500".into(),
            },
        );
        let fail_events = f.events("task_failed");
        assert_eq!(fail_events.len(), 1);
        assert_eq!(fail_events[0].payload["model"], oc_model);
        assert_eq!(
            store::delegated_task_by_id(&dto2.task_id).unwrap().status,
            "failed"
        );

        let cross = reply_task(
            f.state.clone(),
            DelegationReplyRequest {
                task_id: dto2.task_id.clone(),
                prompt: "Thử lại bằng Claude".to_string(),
                model: Some("claude-cli:claude-haiku-5-5-low".to_string()),
            },
        )
        .await;
        assert_eq!(cross.unwrap_err().0, 409);

        let resumed = reply_task(
            f.state.clone(),
            DelegationReplyRequest {
                task_id: dto2.task_id.clone(),
                prompt: "Thử lại bằng model OpenCode khác".to_string(),
                model: Some(oc_model_alt.to_string()),
            },
        )
        .await
        .expect("reply cùng provider opencode phải được phép");
        assert_eq!(resumed.assigned_model, oc_model_alt);
        assert_eq!(resumed.child_provider, chat::OPENCODE_SOURCE);
    }
}
