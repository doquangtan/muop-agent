//! Đổi điều phối viên (PM) của kế hoạch đang chạy: dừng điều phối viên cũ, chuyển ngữ cảnh và trạng thái
//! kế hoạch sang model mới để nó tiếp tục vòng lặp sự kiện (mục 8.22).
//!
//! Điều phối viên mới nhận một lượt hệ thống mang mã `pm-coordinator:<root>:<…>` (được miễn khóa chat,
//! xem `lock.rs`) đi qua `handoff::send_routed`: cùng provider thì chỉ đổi model của conversation; khác
//! provider thì handoff tạo thành viên chuỗi mới và tự thêm ngữ cảnh hội thoại trước đó. Worker con của kế
//! hoạch KHÔNG bị dừng.

use super::{events, lock};
use crate::chat::{self, handoff, thread, AppState};
use crate::infra::store;
use crate::models::{ChatSendRequest, ChatSendResponse, PmEventDto, PmPlanDto, PmPlanTaskDto};
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

/// Thời gian chờ điều phối viên cũ dừng hẳn
#[cfg(not(test))]
const STOP_WAIT: Duration = Duration::from_secs(15);
#[cfg(test)]
const STOP_WAIT: Duration = Duration::from_millis(300);
const STOP_POLL: Duration = Duration::from_millis(200);
/// Số sự kiện gần nhất đưa vào prompt chuyển giao
const RECENT_EVENTS: usize = 20;
/// Độ dài tối đa của một giá trị văn bản chèn vào prompt
const FIELD_MAX: usize = 200;
/// Lý do mặc định khi người dùng không nhập
const DEFAULT_REASON: &str = "không còn phản hồi / hết quota";
/// Tiền tố mã tin nhắn của lượt chuyển giao (miễn khóa chat, xem `lock::EXEMPT_PREFIXES`)
pub const CLIENT_PREFIX: &str = "pm-coordinator:";
/// Loại sự kiện ghi vào nhật ký PM (không thuộc loại đánh thức, xem `wake::read_pending_parents`)
pub const EVENT_KIND: &str = "coordinator_changed";
/// Thẻ mở và đóng của khối chuyển giao (`build_takeover_prompt` sinh, `strip_pm_takeover` gỡ)
const TAKEOVER_OPEN: &str = "<muop-pm-coordinator-takeover";
const TAKEOVER_CLOSE: &str = "</muop-pm-coordinator-takeover>";

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SwitchRequest {
    /// Root của chuỗi hoặc một thành viên của chuỗi
    pub conversation_id: String,
    pub model: String,
    #[serde(default)]
    pub reason: Option<String>,
    #[serde(default)]
    pub client_message_id: Option<String>,
}

/// Kết quả đổi điều phối viên
#[derive(Debug)]
pub struct SwitchOutcome {
    pub conversation_id: String,
    pub model: String,
    pub plan: PmPlanDto,
    /// Có lượt của điều phối viên cũ bị dừng
    pub stopped: bool,
    /// Yêu cầu trùng `clientMessageId` đã xử lý trước đó: không dừng, không gửi lại
    pub duplicate: bool,
}

type Failure = (u16, String);

/// Trạng thái kế hoạch cho phép đổi điều phối viên
fn is_switchable_status(status: &str) -> bool {
    lock::is_locking_status(status) || status == "pending_approval"
}

/// Kế hoạch đang hoạt động của root (mới nhất trước)
fn active_plan(root: &str) -> Option<PmPlanDto> {
    store::list_pm_plans_for_root(root)
        .into_iter()
        .find(|plan| is_switchable_status(&plan.status))
}

/// Model hợp lệ: không rỗng, nằm trong danh sách model hiện có
fn validate_model(model: &str, available: &[String]) -> Result<String, Failure> {
    let model = model.trim();
    if model.is_empty() {
        return Err((400, "Thiếu model của điều phối viên mới.".to_string()));
    }
    if !available.iter().any(|m| m == model) {
        return Err((
            400,
            format!("Model `{model}` không có trong danh sách model hiện có."),
        ));
    }
    Ok(model.to_string())
}

fn in_flight() -> &'static Mutex<HashSet<String>> {
    static SET: OnceLock<Mutex<HashSet<String>>> = OnceLock::new();
    SET.get_or_init(|| Mutex::new(HashSet::new()))
}

/// Giữ khóa xử lý một mã tin; nhả khi hết phạm vi
struct InFlight(String);

impl InFlight {
    fn acquire(id: &str) -> Option<Self> {
        let mut set = in_flight().lock().unwrap_or_else(|e| e.into_inner());
        set.insert(id.to_string()).then(|| Self(id.to_string()))
    }
}

impl Drop for InFlight {
    fn drop(&mut self) {
        if let Ok(mut set) = in_flight().lock() {
            set.remove(&self.0);
        }
    }
}

/// Root đang được đổi điều phối viên: vòng đánh thức không gửi lô sự kiện cho điều phối viên cũ trong lúc này
fn switching() -> &'static Mutex<HashSet<String>> {
    static SET: OnceLock<Mutex<HashSet<String>>> = OnceLock::new();
    SET.get_or_init(|| Mutex::new(HashSet::new()))
}

/// Chuỗi của `root` đang đổi điều phối viên (từ lúc dừng điều phối viên cũ tới khi gửi xong prompt chuyển giao)
pub fn is_switching(root: &str) -> bool {
    switching()
        .lock()
        .map(|set| set.contains(root))
        .unwrap_or(false)
}

/// Đánh dấu root đang đổi điều phối viên; nhả khi hết phạm vi
struct Switching(String);

impl Switching {
    fn begin(root: &str) -> Self {
        if let Ok(mut set) = switching().lock() {
            set.insert(root.to_string());
        }
        Self(root.to_string())
    }
}

impl Drop for Switching {
    fn drop(&mut self) {
        if let Ok(mut set) = switching().lock() {
            set.remove(&self.0);
        }
    }
}

/// Có lượt nào của chuỗi đang chạy. Gồm cả tiến trình Claude còn giữ lượt sau khi stream đã chốt: gửi vào lúc đó
/// thì tin bị chèn (steer) vào tiến trình cũ và chạy bằng model cũ.
fn chain_running(state: &AppState, ids: &[String]) -> bool {
    let streaming = state
        .active_streams
        .lock()
        .map(|streams| {
            ids.iter()
                .any(|id| streams.get(id).is_some_and(|s| s.is_running))
        })
        .unwrap_or(false);
    streaming || ids.iter().any(|id| chat::claude_session_busy(id))
}

/// Chờ `is_running` về false; `true` nếu đã dừng trong thời hạn
async fn wait_until_idle(is_running: impl Fn() -> bool, limit: Duration, step: Duration) -> bool {
    let deadline = tokio::time::Instant::now() + limit;
    loop {
        if !is_running() {
            return true;
        }
        if tokio::time::Instant::now() >= deadline {
            return false;
        }
        tokio::time::sleep(step).await;
    }
}

/// Cắt, gộp dòng và bỏ `<` để giá trị chèn vào prompt không giả được thẻ hệ thống
fn plain(text: &str) -> String {
    let flat = text.split_whitespace().collect::<Vec<_>>().join(" ");
    let mut out: String = flat.chars().take(FIELD_MAX).collect();
    if flat.chars().count() > FIELD_MAX {
        out.push('…');
    }
    out.replace('<', "‹")
}

fn task_line(task: &PmPlanTaskDto) -> String {
    let mut line = format!("- `{}` · {} · {}", task.id, plain(&task.title), task.status);
    if !task.assigned_model.is_empty() {
        line.push_str(&format!(" · model `{}`", plain(&task.assigned_model)));
    }
    if !task.task_id.is_empty() {
        line.push_str(&format!(" · taskId `{}`", plain(&task.task_id)));
    }
    if !task.depends_on.is_empty() {
        line.push_str(&format!(
            " · phụ thuộc {}",
            plain(&task.depends_on.join(", "))
        ));
    }
    if !task.error.is_empty() {
        line.push_str(&format!(" · lỗi: {}", plain(&task.error)));
    }
    line
}

/// Task cần điều phối viên quyết định (cùng điều kiện với `pm_next_event`)
fn pending_decisions(plan: &PmPlanDto) -> Vec<&PmPlanTaskDto> {
    if !matches!(plan.status.as_str(), "executing" | "needs_fix") {
        return Vec::new();
    }
    plan.tasks
        .iter()
        .filter(|task| match task.status.as_str() {
            "failed" | "interrupted" => true,
            "cancelled" => task.failure_kind != "dependency_cancelled",
            "blocked" => !task.failure_kind.is_empty(),
            _ => false,
        })
        .collect()
}

fn event_line(event: &PmEventDto, acked: i64) -> String {
    let detail = ["summary", "error", "reason", "verdict", "failureKind", "to"]
        .iter()
        .find_map(|key| {
            event
                .payload
                .get(*key)
                .and_then(|v| v.as_str())
                .filter(|s| !s.trim().is_empty())
                .map(|s| format!("{key}: {}", plain(s)))
        })
        .unwrap_or_default();
    let mut line = format!("- #{} `{}`", event.seq, event.kind);
    if !event.task_id.is_empty() {
        line.push_str(&format!(" task `{}`", plain(&event.task_id)));
    }
    if event.seq > acked {
        line.push_str(" (CHƯA ack)");
    }
    if !detail.is_empty() {
        line.push_str(&format!(" · {detail}"));
    }
    line
}

/// Dữ liệu dựng prompt chuyển giao
pub struct TakeoverContext<'a> {
    pub root: &'a str,
    pub plan: &'a PmPlanDto,
    pub from_model: &'a str,
    pub to_model: &'a str,
    pub reason: &'a str,
    /// Mốc ack hiện tại của nhật ký sự kiện
    pub acked_seq: i64,
    /// Sự kiện gần nhất (kể cả đã ack), cũ trước
    pub recent: &'a [PmEventDto],
}

/// Dựng khối `<muop-pm-coordinator-takeover>` gửi cho điều phối viên mới
pub fn build_takeover_prompt(ctx: &TakeoverContext<'_>) -> String {
    let plan = ctx.plan;
    let from = if ctx.from_model.is_empty() {
        "không rõ"
    } else {
        ctx.from_model
    };
    let tasks = if plan.tasks.is_empty() {
        "- (chưa có task)".to_string()
    } else {
        plan.tasks
            .iter()
            .map(task_line)
            .collect::<Vec<_>>()
            .join("\n")
    };
    let pending = pending_decisions(plan);
    let decisions = if pending.is_empty() {
        "Không có quyết định nào đang chờ.".to_string()
    } else {
        let deadline = plan
            .decision_deadline_at
            .map(|at| format!(" Hạn quyết định: {}.", at.to_rfc3339()))
            .unwrap_or_default();
        format!(
            "Cần quyết định (resume / replace / skip / cancel) cho:\n{}\n{deadline}",
            pending
                .iter()
                .map(|task| task_line(task))
                .collect::<Vec<_>>()
                .join("\n")
        )
    };
    let skip = ctx.recent.len().saturating_sub(RECENT_EVENTS);
    let recent = if ctx.recent.is_empty() {
        "- (nhật ký chưa có sự kiện)".to_string()
    } else {
        ctx.recent[skip..]
            .iter()
            .map(|event| event_line(event, ctx.acked_seq))
            .collect::<Vec<_>>()
            .join("\n")
    };
    let assumptions = if plan.assumptions.is_empty() {
        String::new()
    } else {
        format!("\nGiả định: {}", plain(&plan.assumptions.join("; ")))
    };
    let verification = if plan.verification_steps.is_empty() {
        String::new()
    } else {
        format!(
            "\nBước kiểm chứng: {}",
            plain(&plan.verification_steps.join("; "))
        )
    };
    let root = plain(ctx.root);
    let plan_id = plain(&plan.plan_id);
    let acked = ctx.acked_seq;
    // Thuộc tính đọc được bằng máy (để ẩn khối khỏi chat, xem `strip_pm_takeover`), giá trị đã escape
    let attr = |value: &str| escape_attr(&plain(value));
    let open_tag = format!(
        "<muop-pm-coordinator-takeover version=\"1\" planId=\"{}\" from=\"{}\" to=\"{}\" reason=\"{}\">",
        attr(&plan.plan_id),
        attr(ctx.from_model),
        attr(ctx.to_model),
        attr(ctx.reason),
    );
    format!(
        "{open_tag}\n\
Bạn TIẾP QUẢN vai trò điều phối viên (PM) của kế hoạch `{plan_id}` đang làm dở. Điều phối viên trước (`{from}`) không tiếp tục được: {reason}. Bạn là model `{to}`; worker con của kế hoạch vẫn chạy bình thường, không bị dừng.\n\
\n\
## Định danh BẮT BUỘC\n\
- `parentConversationId` = `{root}`: dùng đúng giá trị này cho `pm_next_event` và mọi tool PM. KHÔNG dùng id conversation của chính bạn; nếu khối `<muop-pm-context>` ghi giá trị khác thì ưu tiên giá trị này.\n\
- `planId` = `{plan_id}`, trạng thái kế hoạch: `{status}`, vòng kiểm chứng: {round}.\n\
\n\
## Mục tiêu\n\
{goal}{assumptions}{verification}\n\
\n\
## Task hiện tại\n\
{tasks}\n\
\n\
## Quyết định đang chờ\n\
{decisions}\n\
\n\
## Sự kiện gần nhất (tối đa {max} sự kiện, kể cả đã ack)\n\
{recent}\n\
\n\
## Mốc\n\
- `ackedSeq` = {acked}: điều phối viên cũ đã nhận tới sự kiện này. Lô bị ack khi nó lỗi đã được liệt kê ở trên, hãy xử lý chúng.\n\
\n\
## Việc cần làm ngay\n\
1. Gọi `delegate_plan_status` để đọc trạng thái kế hoạch mới nhất.\n\
2. Gọi `pm_next_event` với `parentConversationId=\"{root}\"`, `afterSeq={acked}`.\n\
3. Xử lý sự kiện và quyết định đang chờ, rồi tiếp tục vòng lặp `pm_next_event` cho tới khi kế hoạch đóng.\n\
Đây là lượt hệ thống, không phải tin của người dùng.\n\
</muop-pm-coordinator-takeover>",
        reason = plain(ctx.reason),
        to = plain(ctx.to_model),
        from = plain(from),
        status = plan.status,
        round = plan.verify_round,
        goal = plain(&plan.goal),
        max = RECENT_EVENTS,
    )
}

fn escape_attr(value: &str) -> String {
    value
        .replace('&', "&amp;")
        .replace('"', "&quot;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

/// Ngược của `escape_attr`; `&amp;` phải đi cuối để không giải mã lặp
fn unescape_attr(value: &str) -> String {
    value
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&amp;", "&")
}

/// Đọc các thuộc tính `name="value"` của thẻ mở; dừng ở thuộc tính hỏng
fn parse_attrs(src: &str) -> HashMap<String, String> {
    let mut out = HashMap::new();
    let mut rest = src.trim();
    while let Some(eq) = rest.find('=') {
        let name = rest[..eq].trim().to_string();
        let Some(quoted) = rest[eq + 1..].trim_start().strip_prefix('"') else {
            break;
        };
        let Some(end) = quoted.find('"') else {
            break;
        };
        out.insert(name, unescape_attr(&quoted[..end]));
        rest = quoted[end + 1..].trim_start();
    }
    out
}

/// Phong bì `coordinator_changed` đưa vào nhật ký hiển thị (cùng dạng với phong bì sự kiện PM)
fn takeover_event(attrs: &HashMap<String, String>) -> Value {
    let get = |key: &str| attrs.get(key).cloned().unwrap_or_default();
    let plan_id = get("planId");
    json!({
        "seq": 0,
        "parentConversationId": "",
        "planId": plan_id.clone(),
        "kind": EVENT_KIND,
        "taskId": "",
        "createdAt": "",
        "payload": {
            "from": get("from"),
            "to": get("to"),
            "reason": get("reason"),
            "planId": plan_id,
        },
    })
}

/// Tách khối `<muop-pm-coordinator-takeover>` khỏi văn bản bước người dùng.
/// Trả về `(clean_text, Some(JSON mảng sự kiện))` khi có khối; khối hỏng hoặc thiếu thuộc tính vẫn bị gỡ
/// (payload để trống), và khối chưa đóng thì bỏ tới cuối văn bản để không lộ nội dung thô.
pub fn strip_pm_takeover(input: &str) -> (String, Option<String>) {
    let mut remaining = input;
    let mut clean = String::new();
    let mut events = Vec::new();
    while let Some(start) = remaining.find(TAKEOVER_OPEN) {
        clean.push_str(&remaining[..start]);
        let after = &remaining[start..];
        let attr_start = TAKEOVER_OPEN.len();
        let (attr_src, body_start) = match after.find('>') {
            Some(gt) => (&after[attr_start..gt], gt + 1),
            None => (&after[attr_start..], after.len()),
        };
        events.push(takeover_event(&parse_attrs(attr_src)));
        let next = match after[body_start..].find(TAKEOVER_CLOSE) {
            Some(rel) => body_start + rel + TAKEOVER_CLOSE.len(),
            None => after.len(),
        };
        remaining = after[next..].trim_start_matches(['\r', '\n']);
    }
    if events.is_empty() {
        return (input.to_string(), None);
    }
    clean.push_str(remaining);
    (
        clean.trim().to_string(),
        Some(Value::Array(events).to_string()),
    )
}

/// Model đang dùng của điều phối viên (thành viên đang hoạt động, không thì root)
pub(super) fn current_model(root: &str) -> String {
    let active = store::thread_members(root)
        .into_iter()
        .find(|member| member.is_active)
        .map(|member| member.conversation_id)
        .unwrap_or_else(|| root.to_string());
    let model = store::conversation_model(&active)
        .or_else(|| store::conversation_model(root))
        .unwrap_or_default();
    if model.trim().is_empty() {
        return model;
    }
    // Điều phối viên chạy ở tài khoản sandbox (agy, Claude hoặc Codex): gắn tài khoản vào id model để quota và
    // so sánh dùng chung đúng tài khoản (hạn mức tài khoản Dev độc lập với tài khoản chính)
    let account =
        conversation_account(&model, &active).or_else(|| conversation_account(&model, root));
    chat::provider::qualify_account(&model, account.as_deref())
}

/// Tài khoản sandbox gắn với conversation `cid` cho provider của `model` (agy: `conversation_agy_account`;
/// Claude/Codex: `conversation_cli_account` đúng provider). `None` = tài khoản chính.
fn conversation_account(model: &str, cid: &str) -> Option<String> {
    if model.trim().starts_with(chat::provider::OPENCODE_PREFIX) {
        return None;
    }
    use chat::provider::Provider;
    let provider_key = match chat::provider::resolve_model(model).0 {
        Provider::Agy => return store::get_conversation_agy_account(cid),
        Provider::ClaudeCli => "claude-cli",
        Provider::Codex => "codex",
    };
    store::get_conversation_cli_account(cid)
        .filter(|link| link.provider == provider_key)
        .map(|link| link.account_id)
}

/// Id model (có hậu tố `@<tài khoản>`) của mọi tài khoản sandbox agy, Claude và Codex đã đăng nhập: các model
/// điều phối viên được phép đổi sang ngoài danh sách của tài khoản chính.
fn sandbox_qualified_model_ids() -> Vec<String> {
    let mut models = crate::scanner::agy_sandbox_qualified_model_ids();
    for set in crate::scanner::claude_sandbox_models()
        .into_iter()
        .chain(crate::scanner::codex_sandbox_models())
    {
        models.extend(
            set.models
                .into_iter()
                .map(|m| chat::provider::qualify_account(&m.id, Some(&set.account_id))),
        );
    }
    models
}

/// Đổi điều phối viên với model và thao tác dừng/gửi thật
pub async fn switch(state: &AppState, req: SwitchRequest) -> Result<SwitchOutcome, Failure> {
    let available = tokio::task::spawn_blocking(|| {
        let mut models = crate::scanner::default_models();
        models.extend(sandbox_qualified_model_ids());
        models
    })
    .await
    .map_err(|e| (500, format!("Không đọc được danh sách model: {e}")))?;
    switch_with(
        state,
        req,
        &available,
        |app, id| chat::stop_chat_turn(app, id),
        |app, request| handoff::send_routed(app, request),
    )
    .await
}

/// Lõi của `switch`; `stop` và `send` được truyền vào để test không chạm CLI thật
pub async fn switch_with<S, F, Fut>(
    state: &AppState,
    req: SwitchRequest,
    available: &[String],
    stop: S,
    send: F,
) -> Result<SwitchOutcome, Failure>
where
    S: Fn(&AppState, &str) -> bool,
    F: FnOnce(AppState, ChatSendRequest) -> Fut,
    Fut: Future<Output = ChatSendResponse>,
{
    let cid = req.conversation_id.trim().to_string();
    if cid.is_empty() {
        return Err((400, "Thiếu conversationId.".to_string()));
    }
    let lookup = cid.clone();
    let (root, chain, plan) = tokio::task::spawn_blocking(move || {
        let root = thread::root_of(&lookup);
        let chain = thread::chain_conversation_ids(&root);
        let plan = active_plan(&root);
        (root, chain, plan)
    })
    .await
    .map_err(|e| (500, format!("Không đọc được kế hoạch PM: {e}")))?;
    let Some(plan) = plan else {
        return Err((
            409,
            "Conversation này không có kế hoạch PM đang hoạt động để đổi điều phối viên."
                .to_string(),
        ));
    };
    let model = validate_model(&req.model, available)?;
    let reason = req
        .reason
        .as_deref()
        .map(str::trim)
        .filter(|r| !r.is_empty())
        .unwrap_or(DEFAULT_REASON)
        .to_string();

    // Mã tin: có clientMessageId thì cố định theo mã đó để khử trùng, không thì theo thời gian
    let suffix = req
        .client_message_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| chrono::Utc::now().timestamp_millis().to_string());
    let client_id = format!("{CLIENT_PREFIX}{root}:{suffix}");
    let _guard = InFlight::acquire(&client_id).ok_or((
        409,
        "Yêu cầu đổi điều phối viên này đang được xử lý.".to_string(),
    ))?;
    let claimed = {
        let ids = [client_id.clone(), format!("{}{client_id}", "handoff:")];
        tokio::task::spawn_blocking(move || ids.iter().any(|id| store::client_message_claimed(id)))
            .await
            .unwrap_or(false)
    };
    if claimed {
        return Ok(SwitchOutcome {
            conversation_id: root,
            model,
            plan,
            stopped: false,
            duplicate: true,
        });
    }

    // Chặn vòng đánh thức cho tới khi gửi xong prompt chuyển giao, để lô sự kiện không đến điều phối viên cũ
    let _switching = Switching::begin(&root);

    // Dừng điều phối viên cũ (không đụng worker con) và chờ stream kết thúc
    let mut stopped = false;
    if chain_running(state, &chain) {
        stopped = stop(state, &root);
        let app = state.clone();
        let ids = chain.clone();
        let idle = wait_until_idle(|| chain_running(&app, &ids), STOP_WAIT, STOP_POLL).await;
        if !idle {
            return Err((409, "Điều phối viên cũ chưa dừng.".to_string()));
        }
    }

    // Đọc lại sau khi dừng: lô sự kiện cuối có thể vừa đến
    let probe = root.clone();
    let (plan, from_model, acked, recent) = tokio::task::spawn_blocking(move || {
        let plan = active_plan(&probe);
        let parent = plan
            .as_ref()
            .map(|p| p.parent_conversation_id.clone())
            .unwrap_or_else(|| probe.clone());
        let acked = store::pm_event_cursor(&parent);
        let recent = store::pm_events_after(&parent, 0, usize::MAX);
        (plan, current_model(&probe), acked, recent)
    })
    .await
    .map_err(|e| (500, format!("Không đọc được nhật ký PM: {e}")))?;
    let Some(plan) = plan else {
        return Err((
            409,
            "Kế hoạch PM đã kết thúc trong lúc đổi điều phối viên.".to_string(),
        ));
    };
    let prompt = build_takeover_prompt(&TakeoverContext {
        root: &root,
        plan: &plan,
        from_model: &from_model,
        to_model: &model,
        reason: &reason,
        acked_seq: acked,
        recent: &recent,
    });
    let project_path = if plan.project_path.trim().is_empty() {
        String::new()
    } else {
        plan.project_path.clone()
    };
    let response = send(
        state.clone(),
        ChatSendRequest {
            prompt,
            project_path,
            conversation_id: root.clone(),
            agent_name: String::new(),
            model: model.clone(),
            images: Vec::new(),
            client_message_id: Some(client_id),
            pm_mode: true,
            agy_account_id: None,
        },
    )
    .await;
    if !response.ok {
        let error = if response.error.trim().is_empty() {
            "Không gửi được lượt chuyển giao cho điều phối viên mới.".to_string()
        } else {
            response.error
        };
        return Err((409, error));
    }

    let (event_parent, plan_id) = (plan.parent_conversation_id.clone(), plan.plan_id.clone());
    let payload = json!({ "from": from_model, "to": model, "reason": reason });
    let saved = model.clone();
    let record_root = root.clone();
    let _ =
        tokio::task::spawn_blocking(move || store::set_conversation_model(&record_root, &saved))
            .await;
    events::append(state, &event_parent, &plan_id, EVENT_KIND, "", payload);
    let latest = {
        let root = root.clone();
        tokio::task::spawn_blocking(move || active_plan(&root))
            .await
            .ok()
            .flatten()
            .unwrap_or(plan)
    };
    Ok(SwitchOutcome {
        conversation_id: root,
        model,
        plan: latest,
        stopped,
        duplicate: false,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::ChatTurnStreamState;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::{Arc, Mutex};
    use uuid::Uuid;

    fn state() -> AppState {
        let (_, io) = socketioxide::SocketIo::new_layer();
        io.ns("/", |_socket: socketioxide::extract::SocketRef| {});
        AppState::new(io)
    }

    fn plan(root: &str, parent: &str, status: &str) -> PmPlanDto {
        let now = chrono::Utc::now().to_rfc3339();
        serde_json::from_value(json!({
            "planId": format!("co-plan-{}", Uuid::new_v4()), "rootConversationId": root,
            "parentConversationId": parent, "projectPath": "/tmp/co-proj", "goal": "Làm tính năng X",
            "status": status,
            "tasks": [
                {"id": "T1", "title": "Backend", "role": "backend", "prompt": "p",
                 "status": "completed", "assignedModel": "claude-cli:a", "taskId": "dt-1"},
                {"id": "T2", "title": "Giao diện <b>", "role": "frontend", "prompt": "p",
                 "status": "running", "assignedModel": "agy:b", "taskId": "dt-2", "dependsOn": ["T1"]}
            ],
            "createdAt": now, "updatedAt": now
        }))
        .unwrap()
    }

    struct Cleanup(String);
    impl Drop for Cleanup {
        fn drop(&mut self) {
            let _ = store::delete_pm_data_for_root(&self.0, &[]);
            let _ = store::thread_delete(&self.0);
        }
    }

    fn request(cid: &str, model: &str) -> SwitchRequest {
        SwitchRequest {
            conversation_id: cid.to_string(),
            model: model.to_string(),
            reason: None,
            client_message_id: None,
        }
    }

    fn models() -> Vec<String> {
        vec!["claude-cli:claude-haiku-5-5".into(), "agy:gemini-x".into()]
    }

    fn ok_response(cid: &str) -> ChatSendResponse {
        ChatSendResponse {
            ok: true,
            conversation_id: cid.to_string(),
            project_path: String::new(),
            error: String::new(),
            source: String::new(),
            delivery: String::new(),
        }
    }

    fn pm_event(seq: i64, kind: &str) -> PmEventDto {
        PmEventDto {
            seq,
            parent_conversation_id: "p".into(),
            plan_id: "pl".into(),
            kind: kind.into(),
            task_id: format!("T{seq}"),
            created_at: "2026-12-23T00:00:00Z".into(),
            payload: json!({"summary": format!("xong {seq}")}),
        }
    }

    #[test]
    fn model_validation_rejects_unknown_and_empty() {
        let list = models();
        assert_eq!(
            validate_model(" agy:gemini-x ", &list).unwrap(),
            "agy:gemini-x"
        );
        for bad in ["", "  ", "agy:khong-co"] {
            assert_eq!(validate_model(bad, &list).unwrap_err().0, 400, "{bad}");
        }
    }

    #[test]
    fn takeover_prompt_has_plan_root_tasks_seq_and_events() {
        let root = "co-root";
        let plan = plan(root, "co-member-parent", "executing");
        let events: Vec<_> = (1..=25).map(|n| pm_event(n, "task_completed")).collect();
        let prompt = build_takeover_prompt(&TakeoverContext {
            root,
            plan: &plan,
            from_model: "codex:gpt-x-high",
            to_model: "claude-cli:claude-haiku-5-5",
            reason: "hết quota",
            acked_seq: 22,
            recent: &events,
        });
        assert!(prompt.starts_with("<muop-pm-coordinator-takeover"));
        assert!(prompt.ends_with("</muop-pm-coordinator-takeover>"));
        assert!(prompt.contains(&plan.plan_id));
        assert!(prompt.contains("`parentConversationId` = `co-root`"));
        assert!(prompt.contains("parentConversationId=\"co-root\""));
        assert!(prompt.contains("afterSeq=22"));
        assert!(prompt.contains("`T1` · Backend · completed"));
        assert!(
            prompt.contains("`T2` · Giao diện ‹b> · running"),
            "{prompt}"
        );
        assert!(prompt.contains("codex:gpt-x-high") && prompt.contains("hết quota"));
        assert!(prompt.contains("delegate_plan_status") && prompt.contains("pm_next_event"));
        // Chỉ 20 sự kiện gần nhất; sự kiện sau mốc ack được đánh dấu
        assert!(!prompt.contains("#5 `"));
        assert!(prompt.contains("#6 `task_completed` task `T6`"));
        assert!(prompt.contains("#23 `task_completed` task `T23` (CHƯA ack)"));
        assert!(!prompt.contains("#22 `task_completed` task `T22` (CHƯA ack)"));
        assert!(prompt.contains("Không có quyết định nào đang chờ."));
    }

    #[test]
    fn takeover_prompt_lists_pending_decisions() {
        let mut p = plan("r", "r", "executing");
        p.tasks[1].status = "failed".into();
        p.tasks[1].error = "hết quota".into();
        let prompt = build_takeover_prompt(&TakeoverContext {
            root: "r",
            plan: &p,
            from_model: "",
            to_model: "agy:gemini-x",
            reason: DEFAULT_REASON,
            acked_seq: 0,
            recent: &[],
        });
        assert!(prompt.contains("Cần quyết định"), "{prompt}");
        assert!(prompt.contains("lỗi: hết quota"));
        assert!(prompt.contains("(nhật ký chưa có sự kiện)"));
        assert!(prompt.contains("`không rõ`"));
    }

    #[test]
    fn takeover_block_round_trips_through_strip() {
        let root = "co-root";
        let plan = plan(root, "co-member-parent", "executing");
        let prompt = build_takeover_prompt(&TakeoverContext {
            root,
            plan: &plan,
            from_model: "codex:gpt-x-high",
            to_model: "claude-cli:claude-haiku-5-5",
            reason: "Hết \"quota\" & <lỗi>",
            acked_seq: 0,
            recent: &[],
        });
        assert!(prompt.starts_with(&format!(
            "<muop-pm-coordinator-takeover version=\"1\" planId=\"{}\" from=\"codex:gpt-x-high\"",
            plan.plan_id
        )));
        let text = format!("Làm tiếp giúp mình\n\n{prompt}\n\nCảm ơn");
        let (clean, content) = strip_pm_takeover(&text);
        assert_eq!(clean, "Làm tiếp giúp mình\n\nCảm ơn");
        let events: Value = serde_json::from_str(&content.expect("có sự kiện")).unwrap();
        let event = &events[0];
        assert_eq!(events.as_array().map(Vec::len), Some(1));
        assert_eq!(event["kind"], EVENT_KIND);
        assert_eq!(event["planId"], plan.plan_id);
        assert_eq!(event["payload"]["from"], "codex:gpt-x-high");
        assert_eq!(event["payload"]["to"], "claude-cli:claude-haiku-5-5");
        // Giá trị thuộc tính được escape rồi giải mã đúng; `<` của văn bản đã đổi thành ‹ như prompt
        assert_eq!(event["payload"]["reason"], "Hết \"quota\" & ‹lỗi>");
        assert_eq!(event["payload"]["planId"], plan.plan_id);
        assert!(!clean.contains("muop-pm-coordinator-takeover"));
    }

    #[test]
    fn malformed_takeover_block_is_still_removed() {
        let (clean, content) = strip_pm_takeover(
            "Trước <muop-pm-coordinator-takeover version=\"1\" from=\"a&quot;b\">thân không đóng",
        );
        assert_eq!(clean, "Trước");
        let events: Value = serde_json::from_str(&content.expect("có sự kiện")).unwrap();
        assert_eq!(events[0]["payload"]["from"], "a\"b");
        assert_eq!(events[0]["payload"]["to"], "");
        assert_eq!(events[0]["payload"]["reason"], "");

        let (clean, content) =
            strip_pm_takeover("<muop-pm-coordinator-takeover>x</muop-pm-coordinator-takeover>");
        assert_eq!(clean, "");
        let events: Value = serde_json::from_str(&content.expect("có sự kiện")).unwrap();
        assert_eq!(events[0]["payload"]["from"], "");

        assert_eq!(strip_pm_takeover("không có khối").0, "không có khối");
        assert!(strip_pm_takeover("không có khối").1.is_none());
    }

    #[tokio::test]
    async fn no_active_plan_is_409_then_invalid_model_is_400() {
        let root = format!("co-root-{}", Uuid::new_v4());
        let _cleanup = Cleanup(root.clone());
        let app = state();
        let sent = Arc::new(AtomicBool::new(false));
        let flag = sent.clone();
        let err = switch_with(
            &app,
            request(&root, "agy:gemini-x"),
            &models(),
            |_, _| false,
            |_, _| async move {
                flag.store(true, Ordering::SeqCst);
                ok_response("x")
            },
        )
        .await
        .unwrap_err();
        assert_eq!(err.0, 409);
        assert!(err.1.contains("kế hoạch PM"));
        assert!(!sent.load(Ordering::SeqCst));

        let mut p = plan(&root, &root, "executing");
        assert!(store::upsert_pm_plan(&p, None, &[]));
        let err = switch_with(
            &app,
            request(&root, "agy:khong-co"),
            &models(),
            |_, _| false,
            |_, _| async { ok_response("x") },
        )
        .await
        .unwrap_err();
        assert_eq!(err.0, 400);
        // Kế hoạch đã xong thì không đổi được
        p.status = "completed".to_string();
        assert!(store::upsert_pm_plan(&p, None, &[]));
        let err = switch_with(
            &app,
            request(&root, "agy:gemini-x"),
            &models(),
            |_, _| false,
            |_, _| async { ok_response("x") },
        )
        .await
        .unwrap_err();
        assert_eq!(err.0, 409);
    }

    #[tokio::test]
    async fn switch_sends_takeover_with_root_parent_and_records_non_waking_event() {
        let root = format!("co-root-{}", Uuid::new_v4());
        let member = format!("co-member-{}", Uuid::new_v4());
        let _cleanup = Cleanup(root.clone());
        let now = chrono::Utc::now().to_rfc3339();
        for (cid, provider, active) in [(&root, "codex-cli", false), (&member, "claude-cli", true)]
        {
            assert!(store::thread_upsert_member(&store::ThreadMemberRow {
                thread_id: root.clone(),
                conversation_id: cid.clone(),
                provider: provider.to_string(),
                is_active: active,
                created_at: now.clone(),
            }));
        }
        store::set_conversation_model(&member, "claude-cli:claude-haiku-5-5");
        let p = plan(&root, &root, "executing");
        assert!(store::upsert_pm_plan(&p, None, &[]));
        // Một sự kiện đã ack để kiểm tra tóm tắt gồm cả sự kiện đã ack
        let first = events::persist(
            &root,
            &p.plan_id,
            "task_completed",
            "T1",
            json!({"summary": "ok"}),
        )
        .unwrap();
        assert!(store::pm_event_ack(&root, first.seq));

        let captured: Arc<Mutex<Option<ChatSendRequest>>> = Arc::default();
        let slot = captured.clone();
        let mut req = request(&member, "agy:gemini-x");
        req.reason = Some("codex hết quota".into());
        let out = switch_with(
            &state(),
            req,
            &models(),
            |_, _| false,
            move |_, r| async move {
                *slot.lock().unwrap() = Some(r);
                ok_response("ignored")
            },
        )
        .await
        .unwrap();
        assert_eq!(
            out.conversation_id, root,
            "trả root dù gửi bằng id thành viên"
        );
        assert_eq!(out.model, "agy:gemini-x");
        assert!(!out.stopped && !out.duplicate);
        assert_eq!(
            store::conversation_model(&root).as_deref(),
            Some("agy:gemini-x")
        );

        let sent = captured.lock().unwrap().take().expect("đã gửi");
        assert!(sent.pm_mode);
        assert_eq!(sent.conversation_id, root);
        assert_eq!(sent.model, "agy:gemini-x");
        let id = sent.client_message_id.as_deref().unwrap();
        assert!(id.starts_with(&format!("pm-coordinator:{root}:")), "{id}");
        assert!(sent.prompt.contains(&p.plan_id));
        assert!(sent
            .prompt
            .contains(&format!("`parentConversationId` = `{root}`")));
        assert!(!sent
            .prompt
            .contains(&format!("`parentConversationId` = `{member}`")));
        assert!(sent.prompt.contains(&format!("afterSeq={}", first.seq)));
        assert!(sent.prompt.contains("claude-cli:claude-haiku-5-5"));
        assert!(sent.prompt.contains("codex hết quota"));
        assert!(sent.prompt.contains("`T2` · Giao diện"));
        assert!(sent
            .prompt
            .contains(&format!("#{} `task_completed`", first.seq)));

        // Sự kiện coordinator_changed được ghi vào nhật ký của kế hoạch nhưng không đánh thức
        let log = store::pm_events_after(&root, 0, usize::MAX);
        let changed = log
            .iter()
            .find(|e| e.kind == EVENT_KIND)
            .expect("coordinator_changed");
        assert_eq!(changed.payload["from"], "claude-cli:claude-haiku-5-5");
        assert_eq!(changed.payload["to"], "agy:gemini-x");
        assert_eq!(changed.payload["reason"], "codex hết quota");
        assert!(changed.seq > first.seq);
        let wake_kinds = [
            "task_completed",
            "task_failed",
            "task_blocked",
            "task_cancelled",
            "decision_required",
            "verify_requested",
            "plan_approved",
            "plan_rejected",
            "plan_closed",
        ];
        assert!(!wake_kinds.contains(&EVENT_KIND));
    }

    /// Tài khoản CLI sandbox tạm trong DB, tự xóa (kèm liên kết conversation) khi hết phạm vi
    struct TempCliAccount {
        provider: &'static str,
        id: String,
    }

    impl TempCliAccount {
        fn new(provider: &'static str) -> Self {
            let id = format!("sb-{}", &Uuid::new_v4().simple().to_string()[..12]);
            store::save_cli_sandbox_account(&store::CliSandboxAccountRow {
                provider: provider.to_string(),
                id: id.clone(),
                label: "Tạm".to_string(),
                created_at: chrono::Utc::now().to_rfc3339(),
                share_git: false,
                share_ssh: false,
            })
            .expect("tạo tài khoản sandbox tạm");
            Self { provider, id }
        }
    }

    impl Drop for TempCliAccount {
        fn drop(&mut self) {
            let _ = store::delete_cli_sandbox_account(self.provider, &self.id);
        }
    }

    #[test]
    fn current_model_qualifies_the_claude_or_codex_sandbox_account_of_the_conversation() {
        let claude = TempCliAccount::new("claude-cli");
        let codex = TempCliAccount::new("codex");
        let root_claude = format!("co-root-{}", Uuid::new_v4());
        let root_codex = format!("co-root-{}", Uuid::new_v4());
        let root_mismatch = format!("co-root-{}", Uuid::new_v4());
        let root_main = format!("co-root-{}", Uuid::new_v4());
        let _cleanups =
            [&root_claude, &root_codex, &root_mismatch, &root_main].map(|r| Cleanup(r.to_string()));
        store::set_conversation_model(&root_claude, "claude-cli:claude-opus-5-5-high");
        store::set_conversation_cli_account(&root_claude, "claude-cli", &claude.id).unwrap();
        store::set_conversation_model(&root_codex, "codex:gpt-6-sol-high");
        store::set_conversation_cli_account(&root_codex, "codex", &codex.id).unwrap();
        // Liên kết của provider khác không được ghép vào model này
        store::set_conversation_model(&root_mismatch, "claude-cli:claude-opus-5-5-high");
        store::set_conversation_cli_account(&root_mismatch, "codex", &codex.id).unwrap();
        // Không có liên kết = tài khoản chính
        store::set_conversation_model(&root_main, "codex:gpt-6-sol-high");

        assert_eq!(
            current_model(&root_claude),
            format!("claude-cli:claude-opus-5-5-high@{}", claude.id)
        );
        assert_eq!(
            current_model(&root_codex),
            format!("codex:gpt-6-sol-high@{}", codex.id)
        );
        assert_eq!(
            current_model(&root_mismatch),
            "claude-cli:claude-opus-5-5-high"
        );
        assert_eq!(current_model(&root_main), "codex:gpt-6-sol-high");
        // Điều phối viên khác tài khoản thì không dùng chung quota với worker của tài khoản chính
        assert!(!super::super::quota_guard::shares_quota_with_coordinator(
            &current_model(&root_claude),
            "claude-cli:claude-haiku-5-5-low"
        ));
    }

    #[tokio::test]
    async fn switch_accepts_claude_and_codex_sandbox_models_and_keeps_the_account_suffix() {
        for model in [
            "claude-cli:claude-opus-5-5-high@sb-111111111111",
            "codex:gpt-6-sol-high@sb-222222222222",
        ] {
            let root = format!("co-root-{}", Uuid::new_v4());
            let _cleanup = Cleanup(root.clone());
            let p = plan(&root, &root, "executing");
            assert!(store::upsert_pm_plan(&p, None, &[]));
            let captured: Arc<Mutex<Option<ChatSendRequest>>> = Arc::default();
            let slot = captured.clone();
            let mut available = models();
            available.push(model.to_string());
            let out = switch_with(
                &state(),
                request(&root, model),
                &available,
                |_, _| false,
                move |_, r| async move {
                    *slot.lock().unwrap() = Some(r);
                    ok_response("ignored")
                },
            )
            .await
            .unwrap();
            assert_eq!(out.model, model);
            assert_eq!(store::conversation_model(&root).as_deref(), Some(model));
            let sent = captured.lock().unwrap().take().expect("đã gửi");
            assert_eq!(sent.model, model, "hậu tố tài khoản đi tiếp tới chat");
            // Model sandbox chưa đăng nhập (không có trong danh sách) thì bị từ chối
            let rejected = switch_with(
                &state(),
                request(&root, &model.replace("sb-", "sb-9")),
                &available,
                |_, _| false,
                |_, _| async { ok_response("ignored") },
            )
            .await
            .unwrap_err();
            assert_eq!(rejected.0, 400);
        }
    }

    #[tokio::test]
    async fn running_coordinator_is_stopped_before_sending() {
        let root = format!("co-root-{}", Uuid::new_v4());
        let _cleanup = Cleanup(root.clone());
        assert!(store::upsert_pm_plan(
            &plan(&root, &root, "executing"),
            None,
            &[]
        ));
        let app = state();
        app.active_streams.lock().unwrap().insert(
            root.clone(),
            ChatTurnStreamState {
                conversation_id: root.clone(),
                is_running: true,
                ..Default::default()
            },
        );
        let order: Arc<Mutex<Vec<&'static str>>> = Arc::default();
        let (stop_log, send_log) = (order.clone(), order.clone());
        let out = switch_with(
            &app,
            request(&root, "agy:gemini-x"),
            &models(),
            move |s, id| {
                stop_log.lock().unwrap().push("stop");
                if let Some(stream) = s.active_streams.lock().unwrap().get_mut(id) {
                    stream.is_running = false;
                }
                true
            },
            move |_, _| async move {
                send_log.lock().unwrap().push("send");
                ok_response("x")
            },
        )
        .await
        .unwrap();
        assert!(out.stopped);
        assert_eq!(*order.lock().unwrap(), ["stop", "send"]);
    }

    #[tokio::test]
    async fn duplicate_client_message_id_is_not_sent_twice() {
        let root = format!("co-root-{}", Uuid::new_v4());
        let _cleanup = Cleanup(root.clone());
        assert!(store::upsert_pm_plan(
            &plan(&root, &root, "executing"),
            None,
            &[]
        ));
        let sends = Arc::new(Mutex::new(0u32));
        let mut outcomes = Vec::new();
        for _ in 0..2 {
            let counter = sends.clone();
            let mut req = request(&root, "agy:gemini-x");
            req.client_message_id = Some("dup-1".into());
            let out = switch_with(
                &state(),
                req,
                &models(),
                |_, _| false,
                move |_, r| async move {
                    *counter.lock().unwrap() += 1;
                    // Đường gửi thật đăng ký mã tin nhắn; bản giả làm giống vậy
                    let id = r.client_message_id.clone().unwrap();
                    chat::claim_send(&id, &r.conversation_id, "", "fp".into(), "d".into())
                        .await
                        .expect("claim");
                    chat::settle_send(&id, ok_response(&r.conversation_id))
                },
            )
            .await
            .unwrap();
            outcomes.push(out.duplicate);
        }
        assert_eq!(outcomes, [false, true]);
        assert_eq!(
            *sends.lock().unwrap(),
            1,
            "lần gửi lại cùng mã không chạy lượt hai"
        );
        let changed = store::pm_events_after(&root, 0, usize::MAX)
            .into_iter()
            .filter(|e| e.kind == EVENT_KIND)
            .count();
        assert_eq!(changed, 1, "chỉ ghi một sự kiện coordinator_changed");
        let _ = store::client_message_failed(&format!("pm-coordinator:{root}:dup-1"), "dọn");
    }

    #[tokio::test]
    async fn wait_until_idle_times_out_and_succeeds() {
        assert!(
            wait_until_idle(
                || false,
                Duration::from_millis(50),
                Duration::from_millis(5)
            )
            .await
        );
        assert!(
            !wait_until_idle(|| true, Duration::from_millis(30), Duration::from_millis(5)).await
        );
        let flag = Arc::new(AtomicBool::new(true));
        let off = flag.clone();
        let (idle, _) = tokio::join!(
            wait_until_idle(
                || flag.load(Ordering::SeqCst),
                Duration::from_millis(500),
                Duration::from_millis(5)
            ),
            async move {
                tokio::time::sleep(Duration::from_millis(40)).await;
                off.store(false, Ordering::SeqCst);
            }
        );
        assert!(idle);
    }

    #[tokio::test]
    async fn unstoppable_coordinator_gives_409_and_sends_nothing() {
        let root = format!("co-root-{}", Uuid::new_v4());
        let _cleanup = Cleanup(root.clone());
        assert!(store::upsert_pm_plan(
            &plan(&root, &root, "executing"),
            None,
            &[]
        ));
        let app = state();
        app.active_streams.lock().unwrap().insert(
            root.clone(),
            ChatTurnStreamState {
                conversation_id: root.clone(),
                is_running: true,
                ..Default::default()
            },
        );
        let sent = Arc::new(AtomicBool::new(false));
        let flag = sent.clone();
        let err = switch_with(
            &app,
            request(&root, "agy:gemini-x"),
            &models(),
            |_, _| true,
            move |_, _| async move {
                flag.store(true, Ordering::SeqCst);
                ok_response("x")
            },
        )
        .await
        .unwrap_err();
        assert_eq!(err, (409, "Điều phối viên cũ chưa dừng.".to_string()));
        assert!(!sent.load(Ordering::SeqCst));
        assert!(store::pm_events_after(&root, 0, usize::MAX)
            .iter()
            .all(|e| e.kind != EVENT_KIND));
    }

    #[test]
    fn opencode_coordinator_model_validates_and_has_no_sandbox_account() {
        let model = "opencode:opencode/deepseek-v4.1-flash-free#low";
        let available = vec![model.to_string(), "claude-cli:sonnet".to_string()];
        assert_eq!(validate_model(model, &available).unwrap(), model);
        assert!(conversation_account(model, "ses_any").is_none());
    }
}
