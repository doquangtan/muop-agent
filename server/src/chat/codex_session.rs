//! Chat qua `codex app-server` (provider `codex-cli`, model `codex:<id>[-<mức suy luận>]`).
//!
//! - Mỗi cuộc hội thoại là một thread Codex (id thread = id conversation). Lượt đầu `thread/start`,
//!   các lượt sau `thread/resume` rồi `turn/start`.
//! - Sự kiện của lượt (notification và server-request) đi qua `CodexClient::subscribe`, được ánh xạ sang cùng
//!   luồng stream mà Claude/agy dùng, nên `finish_turn` không đổi.
//! - Quyền: toàn quyền → `approvalPolicy: never`, sandbox `danger-full-access`, yêu cầu duyệt được chấp nhận ngay.
//!   Chế độ hỏi → `on-request` + `workspace-write`; yêu cầu duyệt hiện trên stream (`permissionRequest`) và chờ
//!   người dùng qua `answer_permission` (endpoint hiện có).
//! - Câu hỏi (`item/tool/requestUserInput`): bật `awaitingAnswer`; tin nhắn kế tiếp của người dùng là đáp án.
//! - Dừng lượt: `turn/interrupt` (tiến trình app-server dùng chung được giữ lại). Chèn tin: `turn/steer`.
//! - Lượt không có pid theo lượt nên không vào `running_turns`: không được nhận lại sau khi server khởi động lại.

use super::*;
use crate::codex::{self, CodexClient, CodexEvent};
use crate::infra::store::StoredConversationContext;
use crate::models::PermissionRequest;
use attachments::PreparedImage;
use std::sync::Mutex as StdMutex;
use tokio::sync::broadcast;
use tokio::sync::broadcast::error::RecvError;

/// Chế độ quyền của Codex dùng chung với extension: đọc và ghi `approval_policy` + `sandbox_mode`
/// trong cấu hình Codex (`config/read`, `config/batchWrite`), không lưu riêng trong muop.
/// Giá trị bộ nhớ đệm, cập nhật mỗi lần đọc hoặc ghi cấu hình; lượt đọc trước khi bắt đầu.
static FULL_ACCESS: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
/// Khoảng im lặng của sự kiện trước khi đối chiếu trạng thái lượt với app-server (phòng khi mất sự kiện)
const RECONCILE_AFTER: Duration = Duration::from_secs(20);

/// Chế độ quyền của Codex (bộ nhớ đệm) đang là toàn quyền
pub fn codex_full_access() -> bool {
    FULL_ACCESS.load(std::sync::atomic::Ordering::Relaxed)
}

/// Toàn quyền khi `approval_policy` = `never` và `sandbox_mode` = `danger-full-access`
/// (đúng quy ước các chế độ của extension). Thiếu khóa thì coi là chế độ hỏi (mặc định của Codex).
pub fn full_access_from_config(approval: Option<&str>, sandbox: Option<&str>) -> bool {
    approval == Some("never") && sandbox == Some("danger-full-access")
}

/// Đọc chế độ quyền từ cấu hình Codex dùng chung và cập nhật bộ nhớ đệm
pub async fn codex_permission_read() -> Result<bool, String> {
    let res = codex::shared()
        .request(
            "config/read",
            json!({ "includeLayers": false }),
            codex::REQUEST_TIMEOUT,
        )
        .await?;
    let cfg = res.get("config").cloned().unwrap_or(Value::Null);
    let full = full_access_from_config(
        cfg.get("approval_policy").and_then(Value::as_str),
        cfg.get("sandbox_mode").and_then(Value::as_str),
    );
    FULL_ACCESS.store(full, std::sync::atomic::Ordering::Relaxed);
    Ok(full)
}

/// Ghi chế độ quyền vào cấu hình Codex dùng chung (cùng cách extension ghi: `config/batchWrite`)
pub async fn codex_permission_write(full: bool) -> Result<(), String> {
    let (approval, sandbox) = if full {
        ("never", "danger-full-access")
    } else {
        ("on-request", "workspace-write")
    };
    codex::shared()
        .request(
            "config/batchWrite",
            json!({
                "edits": [
                    { "keyPath": "approval_policy", "value": approval, "mergeStrategy": "upsert" },
                    { "keyPath": "sandbox_mode", "value": sandbox, "mergeStrategy": "upsert" },
                ],
                "filePath": null,
                "expectedVersion": null,
                "reloadUserConfig": true,
            }),
            codex::REQUEST_TIMEOUT,
        )
        .await?;
    FULL_ACCESS.store(full, std::sync::atomic::Ordering::Relaxed);
    Ok(())
}

/// Loại yêu cầu duyệt của Codex. Quyết định trả về khác nhau theo loại.
#[derive(Clone, Copy, PartialEq, Eq)]
enum ApprovalKind {
    /// Chạy lệnh (`item/commandExecution/requestApproval`)
    Command,
    /// Thay đổi tệp (`item/fileChange/requestApproval`)
    FileChange,
    /// Cấp thêm quyền (`item/permissions/requestApproval`)
    Permissions,
}

/// Yêu cầu từ server Codex đang chờ người dùng
#[derive(Clone)]
enum Waiting {
    Approval {
        /// `id` JSON-RPC của server, dùng để trả lời đúng yêu cầu
        rpc_id: Value,
        kind: ApprovalKind,
        /// Quyền server xin (chỉ với `Permissions`), gửi lại khi cho phép
        requested: Value,
        tool_name: String,
        input: Value,
    },
    UserInput {
        rpc_id: Value,
        /// `(id câu hỏi, nội dung câu hỏi)`
        questions: Vec<(String, String)>,
    },
}

/// Một lượt Codex đang chạy, theo id thread (= id conversation)
struct ActiveTurn {
    /// Id lượt do Codex cấp; có sau khi `turn/start` trả về
    turn_id: Option<String>,
    /// Yêu cầu đang chờ, theo thứ tự đến: `(request_id hiển thị, yêu cầu)`
    waiting: Vec<(String, Waiting)>,
}

static ACTIVE: std::sync::OnceLock<StdMutex<HashMap<String, ActiveTurn>>> =
    std::sync::OnceLock::new();

fn lock_active() -> std::sync::MutexGuard<'static, HashMap<String, ActiveTurn>> {
    ACTIVE
        .get_or_init(|| StdMutex::new(HashMap::new()))
        .lock()
        .unwrap_or_else(|e| e.into_inner())
}

/// Đọc hoặc sửa lượt đang chạy của conversation. Không gọi lồng nhau (khóa không tái nhập).
fn with_active<R>(cid: &str, f: impl FnOnce(&mut ActiveTurn) -> R) -> Option<R> {
    lock_active().get_mut(cid).map(f)
}

/// Khóa ghép yêu cầu hiển thị trên stream (không trùng với yêu cầu của Claude và agy)
fn request_key(id: &Value) -> String {
    let raw = id
        .as_str()
        .map(str::to_string)
        .unwrap_or_else(|| id.to_string());
    format!("codex-{raw}")
}

/// Tham số chính sách duyệt và sandbox theo chế độ quyền
fn policy_params(full: bool) -> Value {
    if full {
        json!({ "approvalPolicy": "never", "sandbox": "danger-full-access" })
    } else {
        json!({ "approvalPolicy": "on-request", "sandbox": "workspace-write" })
    }
}

/// Chính sách gửi kèm mỗi lượt (`turn/start`), như extension: lượt không kế thừa policy của thread cũ
fn turn_policy_params(full: bool) -> Value {
    if full {
        json!({ "approvalPolicy": "never", "sandboxPolicy": { "type": "dangerFullAccess" } })
    } else {
        json!({
            "approvalPolicy": "on-request",
            "sandboxPolicy": { "type": "workspaceWrite", "networkAccess": false },
        })
    }
}

/// Nội dung lượt: chữ kèm đường dẫn ảnh (`localImage`) đã lưu trên máy
fn user_input(text: &str, images: &[PreparedImage]) -> Value {
    let mut items = vec![json!({ "type": "text", "text": text, "text_elements": [] })];
    items.extend(images.iter().map(
        |img| json!({ "type": "localImage", "path": img.path.to_string_lossy().into_owned() }),
    ));
    Value::Array(items)
}

/// Mở thread (lượt đầu) hoặc tiếp tục thread (các lượt sau). Trả về id thread.
async fn open_thread(
    client: &CodexClient,
    resume: Option<&str>,
    cwd: &str,
    model: Option<&str>,
    policy: &Value,
) -> Result<String, String> {
    let mut params = policy.clone();
    params["cwd"] = json!(cwd);
    if let Some(m) = model {
        params["model"] = json!(m);
    }
    let (method, result) = match resume {
        Some(tid) => {
            params["threadId"] = json!(tid);
            params["excludeTurns"] = json!(true);
            (
                "thread/resume",
                client
                    .request("thread/resume", params, codex::REQUEST_TIMEOUT)
                    .await?,
            )
        }
        None => {
            params["ephemeral"] = json!(false);
            (
                "thread/start",
                client
                    .request("thread/start", params, codex::REQUEST_TIMEOUT)
                    .await?,
            )
        }
    };
    result
        .pointer("/thread/id")
        .and_then(Value::as_str)
        .map(str::to_string)
        .ok_or_else(|| format!("{method} không trả về id thread"))
}

fn new_turn_state(tracked_id: String) -> TurnState {
    TurnState {
        tracked_id,
        committed: String::new(),
        live: String::new(),
        thinking_text: String::new(),
        current_block_type: String::new(),
        result_error: None,
        rate_limited: false,
        init_tx: None,
        text_step: None,
        thoughts: Vec::new(),
        asked_question: false,
        result_seen: false,
        background_tasks: Vec::new(),
    }
}

/// Mở hoặc tiếp tục một lượt Codex. `resume` là id thread của cuộc hội thoại (`None` = cuộc mới).
/// Tạo thread Codex mới trước lượt (PM Mode cần id thật trong ngữ cảnh). Trả về id thread.
pub(crate) async fn create_thread(cwd: &str, model: &str) -> Result<String, String> {
    let client = codex::shared();
    let (base_model, _) = super::provider::split_codex_effort(model);
    let model = (!base_model.is_empty()).then_some(base_model);
    let full = codex_permission_read()
        .await
        .unwrap_or_else(|_| codex_full_access());
    open_thread(&client, None, cwd, model.as_deref(), &policy_params(full)).await
}

/// Trả về id conversation (= id thread). Lỗi thì không có lượt nào chạy và không có gì được ghi.
pub(crate) async fn start_turn(
    ctx: TurnCtx,
    resume: Option<String>,
    pre_created: bool,
    text: String,
    images: Vec<PreparedImage>,
    client_message_id: Option<String>,
) -> Result<String, String> {
    let client = codex::shared();
    let (base_model, effort) = super::provider::split_codex_effort(&ctx.model);
    let model = (!base_model.is_empty()).then_some(base_model);
    // Đọc quyền hiện tại từ cấu hình dùng chung; lỗi thì dùng giá trị đã biết
    let full = codex_permission_read().await.unwrap_or_else(|e| {
        eprintln!("[CODEX] không đọc được chế độ quyền: {e}");
        codex_full_access()
    });
    let policy = policy_params(full);
    // Thread đã tạo trước lượt (PM Mode) chưa có rollout nên không `thread/resume`: dùng luôn id đó
    let thread_id = match (pre_created, resume.as_deref()) {
        (true, Some(tid)) => tid.to_string(),
        _ => {
            open_thread(
                &client,
                resume.as_deref(),
                &ctx.cwd,
                model.as_deref(),
                &policy,
            )
            .await?
        }
    };

    // Đăng ký lượt trước khi gửi, để sự kiện và yêu cầu của lượt có chỗ nhận
    {
        let mut map = lock_active();
        if map.contains_key(&thread_id) {
            return Err("Lượt trước vẫn đang chạy".to_string());
        }
        map.insert(
            thread_id.clone(),
            ActiveTurn {
                turn_id: None,
                waiting: Vec::new(),
            },
        );
    }

    // Đăng ký nhận sự kiện trước `turn/start`: sự kiện đến sớm vẫn nằm trong bộ đệm của người nhận
    let events = client.subscribe();
    let mut turn_params = json!({
        "threadId": thread_id,
        "input": user_input(&text, &images),
    });
    if let Value::Object(map) = &mut turn_params {
        if let Value::Object(policy) = turn_policy_params(full) {
            map.extend(policy);
        }
    }
    if let Some(m) = model.as_deref() {
        turn_params["model"] = json!(m);
    }
    if let Some(e) = effort {
        turn_params["effort"] = json!(e);
    }
    if let Some(id) = client_message_id.filter(|s| !s.is_empty()) {
        turn_params["clientUserMessageId"] = json!(id);
    }
    let started = client
        .request("turn/start", turn_params, codex::REQUEST_TIMEOUT)
        .await;
    let turn_id = started
        .as_ref()
        .ok()
        .and_then(|v| v.pointer("/turn/id"))
        .and_then(Value::as_str)
        .map(str::to_string);
    let Some(turn_id) = turn_id else {
        lock_active().remove(&thread_id);
        return Err(started
            .err()
            .map(tag_rpc_error)
            .unwrap_or_else(|| "turn/start không trả về id lượt".to_string()));
    };
    with_active(&thread_id, |t| t.turn_id = Some(turn_id.clone()));

    ctx.register(&thread_id);
    ctx.emit(&thread_id, String::new(), "starting", String::new());
    let st = new_turn_state(thread_id.clone());
    tokio::spawn(run_turn(ctx, st, client, events, turn_id));
    Ok(thread_id)
}

/// Kết thúc của một lượt: trạng thái do Codex báo và thông điệp lỗi (nếu có)
struct Outcome {
    status: String,
    message: String,
    rate_limited: bool,
}

impl Outcome {
    fn from_turn(turn: &Value) -> Outcome {
        let status = turn
            .get("status")
            .and_then(Value::as_str)
            .unwrap_or("completed")
            .to_string();
        let error = turn.get("error").filter(|e| !e.is_null());
        let message = error
            .and_then(|e| e.get("message"))
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim()
            .to_string();
        let rate_limited = error
            .and_then(|e| e.get("codexErrorInfo"))
            .is_some_and(is_rate_limit_info);
        Outcome {
            status,
            message,
            rate_limited,
        }
    }

    fn failed(message: impl Into<String>) -> Outcome {
        Outcome {
            status: "failed".to_string(),
            message: message.into(),
            rate_limited: false,
        }
    }
}

/// Lỗi giới hạn của Codex (`codexErrorInfo`): dạng chuỗi hoặc object có một khóa
fn is_rate_limit_info(info: &Value) -> bool {
    const RATE_LIMITS: [&str; 3] = [
        "usageLimitExceeded",
        "rateLimitExceeded",
        "serverOverloaded",
    ];
    let name = info.as_str().or_else(|| {
        info.as_object()
            .and_then(|o| o.keys().next().map(String::as_str))
    });
    name.is_some_and(|n| RATE_LIMITS.contains(&n))
}

/// Trạng thái hiển thị riêng của lượt, không đi vào nội dung cuối
#[derive(Default)]
struct View {
    /// Danh sách việc (`turn/plan/updated`), chỉ hiện trong lúc chạy
    checklist: String,
    /// Mục (`agentMessage`/`plan`) đang ghép từ delta vào `live`
    live_item: Option<String>,
}

async fn run_turn(
    ctx: TurnCtx,
    mut st: TurnState,
    client: CodexClient,
    mut events: broadcast::Receiver<CodexEvent>,
    turn_id: String,
) {
    let mut view = View::default();
    let outcome = loop {
        match tokio::time::timeout(RECONCILE_AFTER, events.recv()).await {
            Ok(Ok(event)) => {
                if let Some(out) = handle_event(&ctx, &mut st, &mut view, &client, &turn_id, event)
                {
                    break out;
                }
            }
            Ok(Err(RecvError::Lagged(missed))) => {
                eprintln!(
                    "[CODEX] conv='{}' bỏ lỡ {missed} sự kiện, đối chiếu trạng thái lượt",
                    st.tracked_id
                );
                if let Some(out) = reconcile(&client, &st.tracked_id, &turn_id).await {
                    break out;
                }
            }
            Ok(Err(RecvError::Closed)) => break Outcome::failed("codex app-server đã dừng"),
            // Im lặng quá lâu (có thể mất sự kiện): hỏi lại trạng thái lượt
            Err(_) => {
                if let Some(out) = reconcile(&client, &st.tracked_id, &turn_id).await {
                    break out;
                }
            }
        }
    };
    finish(&ctx, st, view, outcome);
}

/// Đối chiếu trạng thái lượt với app-server. Trả kết quả khi lượt đã kết thúc hoặc tiến trình đã chết.
async fn reconcile(client: &CodexClient, thread_id: &str, turn_id: &str) -> Option<Outcome> {
    // Lượt đang chạy là lượt mới nhất của thread (mặc định sắp giảm dần): chỉ cần một bản ghi
    let params = json!({ "threadId": thread_id, "limit": 1 });
    match client
        .request("thread/turns/list", params, codex::REQUEST_TIMEOUT)
        .await
    {
        Ok(v) => v
            .get("data")
            .and_then(Value::as_array)
            .and_then(|turns| {
                turns
                    .iter()
                    .find(|t| t.get("id").and_then(Value::as_str) == Some(turn_id))
            })
            .filter(|t| t.get("status").and_then(Value::as_str) != Some("inProgress"))
            .map(Outcome::from_turn),
        Err(e) if e.contains("đã thoát") || e.contains("đã dừng") => Some(Outcome::failed(
            format!("codex app-server đã dừng giữa lượt: {e}"),
        )),
        Err(_) => None,
    }
}

/// Xử lý một sự kiện của app-server. Trả kết quả khi lượt này kết thúc.
fn handle_event(
    ctx: &TurnCtx,
    st: &mut TurnState,
    view: &mut View,
    client: &CodexClient,
    turn_id: &str,
    event: CodexEvent,
) -> Option<Outcome> {
    let thread_id = st.tracked_id.clone();
    match event {
        CodexEvent::Notification { method, params } => {
            // Sự kiện của lượt khác (conversation khác dùng chung tiến trình) bị bỏ qua
            if params.get("threadId").and_then(Value::as_str) != Some(thread_id.as_str()) {
                return None;
            }
            on_notification(ctx, st, view, turn_id, &method, &params)
        }
        CodexEvent::ServerRequest { id, method, params } => {
            if params.get("threadId").and_then(Value::as_str) == Some(thread_id.as_str()) {
                on_server_request(ctx, st, view, client, id, &method, &params);
            }
            None
        }
    }
}

fn on_notification(
    ctx: &TurnCtx,
    st: &mut TurnState,
    view: &mut View,
    turn_id: &str,
    method: &str,
    params: &Value,
) -> Option<Outcome> {
    match method {
        "turn/completed" => {
            let turn = params.get("turn")?;
            if turn.get("id").and_then(Value::as_str) != Some(turn_id) {
                return None;
            }
            return Some(Outcome::from_turn(turn));
        }
        "item/started" => on_item_started(ctx, st, view, params.get("item")),
        "item/completed" => on_item_completed(ctx, st, view, params.get("item")),
        "item/agentMessage/delta" | "item/plan/delta" => {
            let item_id = params.get("itemId").and_then(Value::as_str);
            let delta = params.get("delta").and_then(Value::as_str).unwrap_or("");
            if !delta.is_empty() {
                if view.live_item.as_deref() != item_id {
                    commit_live(st);
                    view.live_item = item_id.map(str::to_string);
                }
                st.live.push_str(delta);
                show(ctx, st, view, "agent_response");
            }
        }
        "item/reasoning/textDelta" | "item/reasoning/summaryTextDelta" => {
            if let Some(delta) = params.get("delta").and_then(Value::as_str) {
                st.thinking_text.push_str(delta);
                show(ctx, st, view, "thinking");
            }
        }
        "turn/plan/updated" => {
            view.checklist = checklist_text(params);
            show(ctx, st, view, "agent_response");
        }
        "thread/tokenUsage/updated" => save_context(ctx, &st.tracked_id, params),
        // Lỗi không tự thử lại thì lượt sẽ kết thúc bằng `turn/completed` (failed); giữ thông điệp để báo
        "error" => {
            if !params
                .get("willRetry")
                .and_then(Value::as_bool)
                .unwrap_or(false)
            {
                let error = params.get("error");
                if let Some(msg) = error.and_then(|e| e.get("message")).and_then(Value::as_str) {
                    st.result_error = Some(msg.trim().to_string());
                }
                if error
                    .and_then(|e| e.get("codexErrorInfo"))
                    .is_some_and(is_rate_limit_info)
                {
                    st.rate_limited = true;
                }
            }
        }
        _ => {}
    }
    None
}

fn on_item_started(ctx: &TurnCtx, st: &mut TurnState, view: &View, item: Option<&Value>) {
    let kind = item.and_then(|i| i.get("type")).and_then(Value::as_str);
    match kind {
        Some("reasoning") => show(ctx, st, view, "thinking"),
        // Tin trả lời và kế hoạch hiện qua delta
        Some("agentMessage") | Some("plan") | Some("userMessage") | None => {}
        // Lệnh, sửa tệp, MCP, tìm web...
        Some(_) => show(ctx, st, view, "tool_use"),
    }
}

fn on_item_completed(ctx: &TurnCtx, st: &mut TurnState, view: &mut View, item: Option<&Value>) {
    let Some(item) = item else { return };
    let kind = item.get("type").and_then(Value::as_str);
    let id = item.get("id").and_then(Value::as_str);
    match kind {
        // Nội dung cuối của mục thay cho phần đã ghép từ delta
        Some("agentMessage") | Some("plan") => {
            if view.live_item.as_deref() == id && id.is_some() {
                st.live.clear();
            } else {
                commit_live(st);
            }
            view.live_item = None;
            let text = item.get("text").and_then(Value::as_str).unwrap_or("");
            push_committed(st, text);
            show(ctx, st, view, "agent_response");
        }
        Some("userMessage") | Some("reasoning") | None => {}
        Some(_) => show(ctx, st, view, "tool_result"),
    }
}

/// Yêu cầu từ server Codex: duyệt quyền, câu hỏi, hoặc yêu cầu không hỗ trợ
fn on_server_request(
    ctx: &TurnCtx,
    st: &mut TurnState,
    view: &mut View,
    client: &CodexClient,
    id: Value,
    method: &str,
    params: &Value,
) {
    let cid = st.tracked_id.clone();
    let full = codex_full_access();
    let field = |key: &str| params.get(key).cloned().unwrap_or(Value::Null);
    match method {
        "item/commandExecution/requestApproval" => request_approval(
            ctx,
            client,
            &cid,
            id,
            ApprovalKind::Command,
            "Bash",
            json!({ "command": field("command"), "cwd": field("cwd"), "reason": field("reason") }),
            Value::Null,
            full,
        ),
        "item/fileChange/requestApproval" => request_approval(
            ctx,
            client,
            &cid,
            id,
            ApprovalKind::FileChange,
            "Edit",
            json!({ "reason": field("reason"), "grantRoot": field("grantRoot") }),
            Value::Null,
            full,
        ),
        "item/permissions/requestApproval" => {
            let requested = field("permissions");
            request_approval(
                ctx,
                client,
                &cid,
                id,
                ApprovalKind::Permissions,
                "Permissions",
                json!({ "permissions": requested.clone(), "reason": field("reason"), "cwd": field("cwd") }),
                requested,
                full,
            )
        }
        "item/tool/requestUserInput" => request_user_input(ctx, st, view, client, &cid, id, params),
        "mcpServer/elicitation/request" => {
            // Công cụ của muop-agent (PM mode) được tự duyệt, giống agy; MCP server khác vẫn bị từ chối
            let ours = params.get("serverName").and_then(Value::as_str) == Some("muop-agent");
            let action = if ours { "accept" } else { "decline" };
            respond_to(client, &cid, &id, &json!({ "action": action }))
        }
        "item/tool/call" => respond_to(
            client,
            &cid,
            &id,
            &json!({
                "success": false,
                "contentItems": [{ "type": "inputText", "text": "muop-agent chưa hỗ trợ công cụ này trong lượt chat." }],
            }),
        ),
        other => {
            eprintln!("[CODEX] conv='{cid}' yêu cầu chưa hỗ trợ: {other}");
            respond_to(client, &cid, &id, &json!({}));
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn request_approval(
    ctx: &TurnCtx,
    client: &CodexClient,
    cid: &str,
    id: Value,
    kind: ApprovalKind,
    tool_name: &str,
    input: Value,
    requested: Value,
    full: bool,
) {
    // Toàn quyền: chấp nhận ngay, không chờ người dùng
    if full {
        respond_to(client, cid, &id, &approval_result(kind, true, &requested));
        return;
    }
    let key = request_key(&id);
    let waiting = Waiting::Approval {
        rpc_id: id.clone(),
        kind,
        requested: requested.clone(),
        tool_name: tool_name.to_string(),
        input,
    };
    let registered = with_active(cid, |t| t.waiting.push((key.clone(), waiting))).is_some();
    if !registered {
        respond_to(client, cid, &id, &approval_result(kind, false, &requested));
        return;
    }
    eprintln!("[CODEX] conv='{cid}' xin duyệt {tool_name} request={key}");
    surface(&ctx.state, cid);
}

fn request_user_input(
    ctx: &TurnCtx,
    st: &mut TurnState,
    view: &View,
    client: &CodexClient,
    cid: &str,
    id: Value,
    params: &Value,
) {
    let mut questions: Vec<(String, String)> = Vec::new();
    let mut block = String::new();
    for q in params
        .get("questions")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        let (Some(qid), Some(text)) = (
            q.get("id").and_then(Value::as_str),
            q.get("question").and_then(Value::as_str),
        ) else {
            continue;
        };
        questions.push((qid.to_string(), text.trim().to_string()));
        block.push_str(&format!("❓ {}\n", text.trim()));
        for opt in q
            .get("options")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
        {
            let label = opt.get("label").and_then(Value::as_str).unwrap_or("");
            let desc = opt.get("description").and_then(Value::as_str).unwrap_or("");
            if !label.is_empty() {
                block.push_str(&format!("- {label}"));
                if !desc.is_empty() {
                    block.push_str(&format!(" — {desc}"));
                }
                block.push('\n');
            }
        }
        block.push('\n');
    }
    if questions.is_empty() {
        respond_to(client, cid, &id, &json!({ "answers": {} }));
        return;
    }
    // Câu hỏi nằm trong nội dung lượt để người dùng thấy trước khi trả lời
    commit_live(st);
    push_committed(st, block.trim_end());
    show(ctx, st, view, "agent_response");

    let key = request_key(&id);
    let waiting = Waiting::UserInput {
        rpc_id: id.clone(),
        questions,
    };
    if with_active(cid, |t| t.waiting.push((key, waiting))).is_none() {
        respond_to(client, cid, &id, &json!({ "answers": {} }));
        return;
    }
    surface(&ctx.state, cid);
}

/// Kết quả trả lời cho yêu cầu duyệt: chấp nhận/từ chối, hoặc cấp quyền đã xin
fn approval_result(kind: ApprovalKind, allow: bool, requested: &Value) -> Value {
    match kind {
        ApprovalKind::Command | ApprovalKind::FileChange => {
            json!({ "decision": if allow { "accept" } else { "decline" } })
        }
        ApprovalKind::Permissions => {
            let permissions = if allow { requested.clone() } else { json!({}) };
            json!({ "permissions": permissions, "scope": "turn" })
        }
    }
}

fn respond_to(client: &CodexClient, cid: &str, id: &Value, result: &Value) {
    if let Err(e) = client.respond(id, result) {
        eprintln!("[CODEX] conv='{cid}' không trả lời được yêu cầu: {e}");
    }
}

/// Đặt yêu cầu duyệt đầu tiên và trạng thái chờ câu trả lời lên stream, rồi phát lại cho client
fn surface(state: &AppState, cid: &str) {
    let (perm, awaiting) = with_active(cid, |t| {
        let perm = t.waiting.iter().find_map(|(rid, w)| match w {
            Waiting::Approval {
                tool_name, input, ..
            } => Some(PermissionRequest {
                request_id: rid.clone(),
                tool_name: tool_name.clone(),
                input: input.clone(),
                created_at: Utc::now().to_rfc3339(),
            }),
            Waiting::UserInput { .. } => None,
        });
        let awaiting = t
            .waiting
            .iter()
            .any(|(_, w)| matches!(w, Waiting::UserInput { .. }));
        (perm, awaiting)
    })
    .unwrap_or((None, false));
    super::claude_channel::set_stream_permission(state, cid, perm);
    set_awaiting(state, cid, awaiting);
}

fn set_awaiting(state: &AppState, cid: &str, awaiting: bool) {
    let updated = match state.active_streams.lock() {
        Ok(mut streams) => match streams.get_mut(cid) {
            Some(stream) => {
                stream.awaiting_answer = awaiting;
                true
            }
            None => false,
        },
        Err(_) => false,
    };
    if updated {
        state.broadcast_stream_throttled(cid);
    }
}

/// Chuyển sang toàn quyền: duyệt luôn mọi yêu cầu đang chờ của các lượt Codex đang chạy.
/// Yêu cầu tạo lúc còn ở chế độ hỏi (ví dụ lượt con của PM) không còn ai trả lời nên sẽ treo mãi.
pub fn allow_pending_approvals(state: &AppState) -> usize {
    let pending: Vec<(String, String)> = lock_active()
        .iter()
        .flat_map(|(cid, t)| {
            t.waiting
                .iter()
                .filter(|(_, w)| matches!(w, Waiting::Approval { .. }))
                .map(move |(rid, _)| (cid.clone(), rid.clone()))
        })
        .collect();
    for (cid, rid) in &pending {
        if let Some(Err(e)) = answer_approval(state, cid, rid, true) {
            eprintln!("[CODEX] conv='{cid}' không duyệt được yêu cầu {rid}: {e}");
        }
    }
    pending.len()
}

/// Trả lời yêu cầu duyệt đang chờ của Codex. `None` nếu `request_id` không thuộc Codex (người gọi thử đường khác).
pub(crate) fn answer_approval(
    state: &AppState,
    cid: &str,
    request_id: &str,
    allow: bool,
) -> Option<Result<(), String>> {
    let taken = with_active(cid, |t| {
        let idx = t
            .waiting
            .iter()
            .position(|(rid, w)| rid == request_id && matches!(w, Waiting::Approval { .. }))?;
        Some(t.waiting.remove(idx).1)
    })
    .flatten()?;
    let Waiting::Approval {
        rpc_id,
        kind,
        requested,
        ..
    } = taken
    else {
        return None;
    };
    let result = approval_result(kind, allow, &requested);
    surface(state, cid);
    Some(codex::shared().respond(&rpc_id, &result))
}

/// Điểm vào của endpoint duyệt quyền: Codex trước, còn lại chuyển cho Claude.
pub(crate) async fn answer_permission(
    state: &AppState,
    cid: &str,
    request_id: &str,
    allow: bool,
    message: &str,
) -> Result<(), String> {
    if let Some(result) = answer_approval(state, cid, request_id, allow) {
        return result;
    }
    super::claude_channel::answer_permission(state, cid, request_id, allow, message).await
}

/// Tin nhắn của người dùng trả lời câu hỏi đang chờ của Codex. `true` nếu đã gửi đáp án vào lượt đang chạy.
pub(crate) fn try_answer(state: &AppState, cid: &str, text: &str) -> bool {
    let taken = with_active(cid, |t| {
        let idx = t
            .waiting
            .iter()
            .position(|(_, w)| matches!(w, Waiting::UserInput { .. }))?;
        Some(t.waiting.remove(idx).1)
    })
    .flatten();
    let Some(Waiting::UserInput { rpc_id, questions }) = taken else {
        return false;
    };
    let texts: Vec<String> = questions.iter().map(|(_, q)| q.clone()).collect();
    let answers = super::claude_channel::answers_for(text, &texts);
    let map: serde_json::Map<String, Value> = questions
        .iter()
        .zip(answers.iter())
        .map(|((qid, _), (_, answer))| (qid.clone(), json!({ "answers": [answer] })))
        .collect();
    match codex::shared().respond(&rpc_id, &json!({ "answers": map })) {
        Ok(()) => {
            surface(state, cid);
            true
        }
        Err(e) => {
            eprintln!("[CODEX] conv='{cid}' không gửi được đáp án: {e}");
            false
        }
    }
}

/// Từ chối câu hỏi đang chờ của Codex (Telegram hoặc dừng lượt). `true` nếu có câu hỏi đang chờ.
pub(crate) fn cancel_user_input(state: &AppState, cid: &str, reason: &str) -> bool {
    let taken = with_active(cid, |t| {
        let idx = t
            .waiting
            .iter()
            .position(|(_, w)| matches!(w, Waiting::UserInput { .. }))?;
        Some(t.waiting.remove(idx).1)
    })
    .flatten();
    let Some(Waiting::UserInput { rpc_id, .. }) = taken else {
        return false;
    };
    eprintln!("[CODEX] conv='{cid}' bỏ câu hỏi: {reason}");
    respond_to(&codex::shared(), cid, &rpc_id, &json!({ "answers": {} }));
    surface(state, cid);
    true
}

/// Từ chối mọi yêu cầu còn chờ (lượt bị dừng hoặc kết thúc) để tiến trình không treo
fn deny_waiting(state: &AppState, cid: &str) {
    let pending = with_active(cid, |t| std::mem::take(&mut t.waiting)).unwrap_or_default();
    if pending.is_empty() {
        return;
    }
    let client = codex::shared();
    for (_, w) in pending {
        match w {
            Waiting::Approval {
                rpc_id,
                kind,
                requested,
                ..
            } => respond_to(
                &client,
                cid,
                &rpc_id,
                &approval_result(kind, false, &requested),
            ),
            Waiting::UserInput { rpc_id, .. } => {
                respond_to(&client, cid, &rpc_id, &json!({ "answers": {} }))
            }
        }
    }
    surface(state, cid);
}

/// Dừng lượt Codex đang chạy bằng `turn/interrupt`; tiến trình app-server dùng chung được giữ lại.
/// `false` nếu conversation không có lượt Codex đang chạy (hoặc lượt chưa có id).
pub(crate) fn interrupt(state: &AppState, cid: &str) -> bool {
    let Some((thread_id, Some(turn_id))) =
        with_active(cid, |t| (cid.to_string(), t.turn_id.clone()))
    else {
        return false;
    };
    deny_waiting(state, cid);
    let client = codex::shared();
    tokio::spawn(async move {
        let params = json!({ "threadId": thread_id, "turnId": turn_id });
        if let Err(e) = client
            .request("turn/interrupt", params, codex::REQUEST_TIMEOUT)
            .await
        {
            eprintln!("[CODEX] không dừng được lượt: {e}");
        }
    });
    true
}

/// Chèn tin nhắn vào lượt Codex đang chạy (`turn/steer`). Lỗi thì người gọi xếp hàng follow-up.
pub(crate) async fn steer(cid: &str, text: &str, images: &[PreparedImage]) -> Result<(), String> {
    let (thread_id, turn_id) = with_active(cid, |t| (cid.to_string(), t.turn_id.clone()))
        .ok_or_else(|| "Không có lượt Codex đang chạy".to_string())?;
    let turn_id = turn_id.ok_or_else(|| "Lượt Codex chưa sẵn sàng nhận tin".to_string())?;
    let params = json!({
        "threadId": thread_id,
        "expectedTurnId": turn_id,
        "input": user_input(text, images),
    });
    codex::shared()
        .request("turn/steer", params, codex::REQUEST_TIMEOUT)
        .await
        .map(|_| ())
        .map_err(tag_rpc_error)
}

/// Lỗi của lời gọi gửi tin tới app-server. Không có phản hồi (hết thời gian, tiến trình thoát trước khi trả lời)
/// nghĩa là chưa biết app-server đã nhận tin chưa: đánh dấu để không xếp hàng hay chạy lại (tránh gửi hai lần).
/// Phản hồi lỗi JSON-RPC là từ chối chắc chắn.
fn tag_rpc_error(error: String) -> String {
    if rpc_error_is_ambiguous(&error) {
        super::start::ambiguous_error(error)
    } else {
        error
    }
}

fn rpc_error_is_ambiguous(error: &str) -> bool {
    error.contains("không trả lời") || error.contains("đã thoát trước khi trả lời")
}

#[cfg(test)]
mod send_error_tests {
    use super::*;

    #[test]
    fn missing_response_is_ambiguous_but_rpc_rejection_is_not() {
        assert!(rpc_error_is_ambiguous(
            "codex app-server không trả lời turn/start trong 60 giây"
        ));
        assert!(rpc_error_is_ambiguous(
            "codex app-server đã thoát trước khi trả lời turn/steer"
        ));
        assert!(!rpc_error_is_ambiguous("turn/start: model không hợp lệ"));
        assert!(tag_rpc_error("turn/steer: sai lượt".to_string()) == "turn/steer: sai lượt");
        assert!(
            tag_rpc_error("codex app-server không trả lời x trong 1 giây".to_string())
                .starts_with(super::super::start::AMBIGUOUS_SEND_TAG)
        );
    }
}

/// Nội dung đang hiển thị: phần đã chốt, phần đang ghép, và danh sách việc nếu có
fn display_text(st: &TurnState, view: &View) -> String {
    let body = compose_text(&st.committed, &st.live);
    match (body.is_empty(), view.checklist.is_empty()) {
        (_, true) => body,
        (true, false) => view.checklist.clone(),
        (false, false) => format!("{body}\n\n{}", view.checklist),
    }
}

fn show(ctx: &TurnCtx, st: &TurnState, view: &View, step: &str) {
    ctx.emit(
        &st.tracked_id,
        display_text(st, view),
        step,
        st.thinking_text.clone(),
    );
}

/// Chốt phần đang ghép (`live`) vào nội dung cuối
fn commit_live(st: &mut TurnState) {
    let text = std::mem::take(&mut st.live);
    push_committed(st, &text);
}

fn push_committed(st: &mut TurnState, text: &str) {
    let text = text.trim_end();
    if text.trim().is_empty() {
        return;
    }
    if !st.committed.is_empty() {
        st.committed.push_str("\n\n");
    }
    st.committed.push_str(text);
}

/// Danh sách việc từ `turn/plan/updated` dạng checklist markdown
fn checklist_text(params: &Value) -> String {
    let mut lines: Vec<String> = Vec::new();
    if let Some(ex) = params
        .get("explanation")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        lines.push(format!("_{ex}_"));
    }
    for step in params
        .get("plan")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        let text = step.get("step").and_then(Value::as_str).unwrap_or("");
        if text.is_empty() {
            continue;
        }
        let mark = match step.get("status").and_then(Value::as_str) {
            Some("completed") => "[x]",
            Some("inProgress") => "[~]",
            _ => "[ ]",
        };
        lines.push(format!("- {mark} {text}"));
    }
    lines.join("\n")
}

/// Ghi số token ngữ cảnh của lượt vào bảng ngữ cảnh (cùng bảng với agy, nguồn `codex-rpc`)
fn save_context(ctx: &TurnCtx, cid: &str, params: &Value) {
    let usage = params.get("tokenUsage");
    let used = usage
        .and_then(|u| u.get("last"))
        .and_then(|l| l.get("inputTokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let window = usage
        .and_then(|u| u.get("modelContextWindow"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    crate::infra::store::save_conversation_context(
        cid,
        &StoredConversationContext {
            model_id: format!("{CODEX_PREFIX}{}", ctx.model),
            context_tokens: used,
            max_context_tokens: window,
            conversation_updated_at: String::new(),
            source: "codex-rpc".to_string(),
        },
    );
}

/// Chốt lượt: gỡ đăng ký, từ chối yêu cầu còn chờ, rồi gọi `finish_turn` chung với các provider khác
fn finish(ctx: &TurnCtx, mut st: TurnState, mut view: View, outcome: Outcome) {
    let cid = st.tracked_id.clone();
    deny_waiting(&ctx.state, &cid);
    // Gỡ trước khi `finish_turn`: tin xếp hàng follow-up có thể bắt đầu lượt mới ngay sau đó
    lock_active().remove(&cid);
    let is_ok = outcome.status == "completed";
    view.checklist.clear();
    st.live.clear();
    st.rate_limited |= outcome.rate_limited;
    if !is_ok {
        st.result_error = Some(if outcome.message.is_empty() {
            match outcome.status.as_str() {
                "interrupted" => "Lượt đã bị gián đoạn".to_string(),
                _ => "Codex kết thúc lượt bất thường".to_string(),
            }
        } else {
            outcome.message
        });
    }
    finish_turn(ctx, st, is_ok, String::new(), Provider::Codex);
}

#[cfg(test)]
mod tests {
    #[test]
    fn full_access_follows_shared_codex_config() {
        assert!(full_access_from_config(
            Some("never"),
            Some("danger-full-access")
        ));
        assert!(!full_access_from_config(
            Some("on-request"),
            Some("workspace-write")
        ));
        assert!(!full_access_from_config(
            Some("never"),
            Some("workspace-write")
        ));
        // Thiếu khóa thì là chế độ hỏi (mặc định của Codex)
        assert!(!full_access_from_config(None, None));
    }

    #[test]
    fn turn_policy_matches_mode_for_each_turn() {
        let full = turn_policy_params(true);
        assert_eq!(full["approvalPolicy"], "never");
        assert_eq!(full["sandboxPolicy"]["type"], "dangerFullAccess");
        let ask = turn_policy_params(false);
        assert_eq!(ask["approvalPolicy"], "on-request");
        assert_eq!(ask["sandboxPolicy"]["type"], "workspaceWrite");
    }

    use super::*;

    #[test]
    fn rate_limit_info_accepts_string_and_object_forms() {
        assert!(is_rate_limit_info(&json!("usageLimitExceeded")));
        assert!(is_rate_limit_info(&json!({"rateLimitExceeded": {}})));
        assert!(!is_rate_limit_info(&json!("badRequest")));
        assert!(!is_rate_limit_info(&json!({"httpConnectionFailed": {}})));
    }

    #[test]
    fn outcome_reads_turn_status_and_error() {
        let turn = json!({
            "id": "t1", "status": "failed",
            "error": {"message": "You've hit your usage limit", "codexErrorInfo": "usageLimitExceeded"}
        });
        let out = Outcome::from_turn(&turn);
        assert_eq!(out.status, "failed");
        assert_eq!(out.message, "You've hit your usage limit");
        assert!(out.rate_limited);
        let done = Outcome::from_turn(&json!({"id": "t2", "status": "completed", "error": null}));
        assert_eq!(done.status, "completed");
        assert!(done.message.is_empty());
        assert!(!done.rate_limited);
    }

    #[test]
    fn approval_results_match_protocol_shapes() {
        assert_eq!(
            approval_result(ApprovalKind::Command, true, &Value::Null),
            json!({"decision": "accept"})
        );
        assert_eq!(
            approval_result(ApprovalKind::FileChange, false, &Value::Null),
            json!({"decision": "decline"})
        );
        let req = json!({"fileSystem": {"write": ["/tmp"]}});
        assert_eq!(
            approval_result(ApprovalKind::Permissions, true, &req),
            json!({"permissions": req, "scope": "turn"})
        );
        assert_eq!(
            approval_result(ApprovalKind::Permissions, false, &req),
            json!({"permissions": {}, "scope": "turn"})
        );
    }

    #[test]
    fn request_key_is_stable_for_string_and_number_ids() {
        assert_eq!(request_key(&json!("req-9")), "codex-req-9");
        assert_eq!(request_key(&json!(7)), "codex-7");
    }

    #[test]
    fn checklist_marks_steps_by_status() {
        let text = checklist_text(&json!({
            "explanation": "Kế hoạch",
            "plan": [
                {"step": "Đọc code", "status": "completed"},
                {"step": "Sửa lỗi", "status": "inProgress"},
                {"step": "Test", "status": "pending"},
            ]
        }));
        assert_eq!(
            text,
            "_Kế hoạch_\n- [x] Đọc code\n- [~] Sửa lỗi\n- [ ] Test"
        );
    }

    #[test]
    fn user_input_puts_text_first_then_local_images() {
        let items = user_input("xin chào", &[]);
        assert_eq!(items[0]["type"], "text");
        assert_eq!(items[0]["text"], "xin chào");
        assert_eq!(items.as_array().map(Vec::len), Some(1));
    }

    #[test]
    fn push_committed_separates_paragraphs_and_skips_blank() {
        let mut st = new_turn_state("c".to_string());
        push_committed(&mut st, "Một.");
        push_committed(&mut st, "   ");
        push_committed(&mut st, "Hai.\n");
        assert_eq!(st.committed, "Một.\n\nHai.");
    }
}
