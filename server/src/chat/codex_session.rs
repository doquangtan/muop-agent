//! Chat qua `codex app-server` (provider `codex-cli`, model `codex:<id>[-<mức suy luận>]`).
//!
//! - Mỗi cuộc hội thoại là một thread Codex (id thread = id conversation). Lượt đầu `thread/start`,
//!   các lượt sau `thread/resume` rồi `turn/start`.
//! - Mỗi tài khoản có app-server riêng qua `codex::client_for(account)` (`None` = Main). Khi lượt bắt
//!   đầu, client của tài khoản được gắn vào `ACTIVE[thread_id]` để `turn/steer`, `turn/interrupt`,
//!   trả lời quyền (`respond`), câu hỏi (`requestUserInput`) và hủy yêu cầu chờ luôn đi đúng client
//!   của tài khoản đó; thiếu tài khoản hoặc không có lượt đang chạy thì báo lỗi, không rơi về Main.
//! - Sự kiện của lượt (notification và server-request) đi qua `client.subscribe()` của riêng tài khoản
//!   đó, được ánh xạ sang cùng luồng stream mà Claude/agy dùng, nên `finish_turn` không đổi.
//! - Quyền dùng chung theo provider (`D6`), chính sách `approvalPolicy`/`sandbox` lấy từ
//!   `codex::sandbox_policy_for(account, mode)`: Main giữ `workspace-write` / `danger-full-access`,
//!   sandbox dùng `danger-full-access` + `externalSandbox` (tránh bwrap lồng) và giữ `on-request` +
//!   `approvalsReviewer: "user"` ở chế độ hỏi.
//! - Câu hỏi (`item/tool/requestUserInput`): bật `awaitingAnswer`; tin nhắn kế tiếp của người dùng là đáp án.
//! - Dừng lượt: `turn/interrupt` trên đúng client của lượt (không đụng lượt của tài khoản khác). Chèn tin: `turn/steer`.
//! - Lượt không có pid theo lượt nên không vào `running_turns`: không được nhận lại sau khi server khởi động lại.

use super::*;
use crate::cli_sandbox::CliKind;
use crate::codex::{self, CodexClient, CodexEvent};
use crate::infra::store::StoredConversationContext;
use crate::models::PermissionRequest;
use attachments::PreparedImage;
use std::future::Future;
use std::pin::Pin;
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

type RpcFuture<'a> = Pin<Box<dyn Future<Output = Result<Value, String>> + Send + 'a>>;

/// Giao diện tối thiểu tới một `codex app-server` theo tài khoản (tách ra để test song song bằng CLI giả).
trait RpcClient: Send + Sync {
    #[allow(dead_code)]
    fn account(&self) -> Option<&str>;
    fn subscribe(&self) -> broadcast::Receiver<CodexEvent>;
    fn request<'a>(&'a self, method: &'a str, params: Value, timeout: Duration) -> RpcFuture<'a>;
    fn respond(&self, request_id: &Value, result: &Value) -> Result<(), String>;
}

impl RpcClient for CodexClient {
    fn account(&self) -> Option<&str> {
        CodexClient::account(self)
    }

    fn subscribe(&self) -> broadcast::Receiver<CodexEvent> {
        CodexClient::subscribe(self)
    }

    fn request<'a>(&'a self, method: &'a str, params: Value, timeout: Duration) -> RpcFuture<'a> {
        Box::pin(CodexClient::request(self, method, params, timeout))
    }

    fn respond(&self, request_id: &Value, result: &Value) -> Result<(), String> {
        CodexClient::respond(self, request_id, result)
    }
}

/// Tay cầm clone nhẹ tới `codex app-server` của đúng một tài khoản.
#[derive(Clone)]
struct ClientHandle(Arc<dyn RpcClient>);

impl ClientHandle {
    fn from_codex(client: CodexClient) -> Self {
        Self(Arc::new(client))
    }

    #[allow(dead_code)]
    fn account(&self) -> Option<&str> {
        self.0.account()
    }

    fn subscribe(&self) -> broadcast::Receiver<CodexEvent> {
        self.0.subscribe()
    }

    async fn request(
        &self,
        method: &str,
        params: Value,
        timeout: Duration,
    ) -> Result<Value, String> {
        self.0.request(method, params, timeout).await
    }

    fn respond(&self, request_id: &Value, result: &Value) -> Result<(), String> {
        self.0.respond(request_id, result)
    }
}

fn validate_account_with(
    account: Option<&str>,
    exists_fn: impl FnOnce(&str) -> Result<bool, String>,
) -> Result<Option<String>, String> {
    let Some(id) = codex::normalize_account(account) else {
        return Ok(None);
    };
    crate::cli_sandbox::validate_id(&id)?;
    if exists_fn(&id)? {
        Ok(Some(id))
    } else {
        Err(format!("Không tìm thấy tài khoản Codex sandbox '{id}'"))
    }
}

fn validate_account(account: Option<&str>) -> Result<Option<String>, String> {
    validate_account_with(account, |id| {
        crate::infra::store::get_cli_sandbox_account(CliKind::Codex.provider_key(), id)
            .map(|row| row.is_some())
            .map_err(|e| format!("Không kiểm tra được tài khoản Codex sandbox '{id}': {e}"))
    })
}

fn resolve_turn_account_with(
    linked: Option<&str>,
    requested: Option<&str>,
    is_resume: bool,
    exists_fn: impl FnOnce(&str) -> Result<bool, String>,
) -> Result<Option<String>, String> {
    let wanted = validate_account_with(requested, exists_fn)?;
    if is_resume {
        let linked_norm = codex::normalize_account(linked);
        if linked_norm != wanted {
            return match (linked_norm, wanted) {
                (Some(sb), None) => Err(format!(
                    "Cuộc hội thoại thuộc tài khoản Codex sandbox '{sb}' nên không thể chạy bằng tài khoản chính"
                )),
                _ => Err("Không thể đổi tài khoản Codex cho cuộc hội thoại đã bắt đầu".to_string()),
            };
        }
    }
    Ok(wanted)
}

fn linked_codex_account(cid: &str) -> Option<String> {
    crate::infra::store::get_conversation_cli_account(cid)
        .filter(|row| row.provider == CliKind::Codex.provider_key())
        .map(|row| row.account_id)
}

fn resolve_turn_account(
    resume: Option<&str>,
    pre_created: bool,
    requested: Option<&str>,
) -> Result<Option<String>, String> {
    let is_resume = !pre_created && resume.is_some();
    let linked = if is_resume {
        resume.and_then(linked_codex_account)
    } else {
        None
    };
    resolve_turn_account_with(linked.as_deref(), requested, is_resume, |id| {
        crate::infra::store::get_cli_sandbox_account(CliKind::Codex.provider_key(), id)
            .map(|row| row.is_some())
            .map_err(|e| format!("Không kiểm tra được tài khoản Codex sandbox '{id}': {e}"))
    })
}

/// Một lượt Codex đang chạy, theo id thread (= id conversation)
struct ActiveTurn {
    /// Id lượt do Codex cấp; có sau khi `turn/start` trả về
    turn_id: Option<String>,
    /// Tài khoản gắn với lượt này (`None` = Main, `Some(id)` = sandbox)
    #[allow(dead_code)]
    account: Option<String>,
    /// Client app-server đúng của tài khoản này; mọi thao tác giữa lượt đều tra từ đây
    client: ClientHandle,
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

/// Tài khoản đang gắn với lượt Codex đang chạy (`None` = không có lượt; `Some(None)` = Main).
#[allow(dead_code)]
pub(crate) fn active_account(cid: &str) -> Option<Option<String>> {
    lock_active().get(cid).map(|t| t.account.clone())
}

/// Khóa ghép yêu cầu hiển thị trên stream (không trùng với yêu cầu của Claude và agy)
fn request_key(id: &Value) -> String {
    let raw = id
        .as_str()
        .map(str::to_string)
        .unwrap_or_else(|| id.to_string());
    format!("codex-{raw}")
}

/// Tham số chính sách duyệt và sandbox theo chế độ quyền của Main (giữ để kiểm thử tương thích).
#[cfg(test)]
fn turn_policy_params(full: bool) -> Value {
    codex::sandbox_policy_for(None, codex::CodexPermissionMode::from_full_access(full)).turn_params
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
    client: &ClientHandle,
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
/// Tạo thread Codex mới trước lượt trên tài khoản chính (PM Mode cần id thật trong ngữ cảnh).
pub(crate) async fn create_thread(cwd: &str, model: &str) -> Result<String, String> {
    create_thread_for_account(cwd, model, None).await
}

/// Tạo thread Codex mới trên đúng tài khoản (`None` = Main, `Some(id)` = sandbox đã tồn tại).
/// Không rơi về Main nếu tài khoản sandbox không hợp lệ hoặc không tồn tại.
#[allow(dead_code)]
pub(crate) async fn create_thread_for_account(
    cwd: &str,
    model: &str,
    account: Option<String>,
) -> Result<String, String> {
    let account = validate_account(account.as_deref())?;
    let (base_model, _) = super::provider::split_codex_effort(model);
    let model = (!base_model.is_empty()).then_some(base_model);
    let full = codex_permission_read()
        .await
        .unwrap_or_else(|_| codex_full_access());
    let policy = codex::sandbox_policy_for(
        account.as_deref(),
        codex::CodexPermissionMode::from_full_access(full),
    );
    let client = ClientHandle::from_codex(codex::client_for(account.as_deref()));
    open_thread(&client, None, cwd, model.as_deref(), &policy.thread_params).await
}

/// Trả về id conversation (= id thread) trên tài khoản chính (Main).
/// Lỗi thì không có lượt nào chạy và không có gì được ghi.
pub(crate) async fn start_turn(
    ctx: TurnCtx,
    resume: Option<String>,
    pre_created: bool,
    text: String,
    images: Vec<PreparedImage>,
    client_message_id: Option<String>,
) -> Result<String, String> {
    start_turn_for_account(
        ctx,
        resume,
        pre_created,
        text,
        images,
        client_message_id,
        None,
    )
    .await
}

/// Trả về id conversation (= id thread) trên đúng tài khoản (`None` = Main, `Some(id)` = sandbox).
/// Kiểm tra tài khoản trước khi gọi app-server; không rơi về Main khi thiếu hoặc lệch tài khoản.
#[allow(dead_code)]
pub(crate) async fn start_turn_for_account(
    ctx: TurnCtx,
    resume: Option<String>,
    pre_created: bool,
    text: String,
    images: Vec<PreparedImage>,
    client_message_id: Option<String>,
    account: Option<String>,
) -> Result<String, String> {
    let account = resolve_turn_account(resume.as_deref(), pre_created, account.as_deref())?;
    // Đọc quyền hiện tại từ cấu hình dùng chung (D6); lỗi thì dùng giá trị đã biết
    let full = codex_permission_read().await.unwrap_or_else(|e| {
        eprintln!("[CODEX] không đọc được chế độ quyền: {e}");
        codex_full_access()
    });
    let client = ClientHandle::from_codex(codex::client_for(account.as_deref()));
    start_turn_with_client(
        ctx,
        client,
        account,
        full,
        resume,
        pre_created,
        text,
        images,
        client_message_id,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn start_turn_with_client(
    ctx: TurnCtx,
    client: ClientHandle,
    account: Option<String>,
    full: bool,
    resume: Option<String>,
    pre_created: bool,
    text: String,
    images: Vec<PreparedImage>,
    client_message_id: Option<String>,
) -> Result<String, String> {
    let (base_model, effort) = super::provider::split_codex_effort(&ctx.model);
    let model = (!base_model.is_empty()).then_some(base_model);
    let policy = codex::sandbox_policy_for(
        account.as_deref(),
        codex::CodexPermissionMode::from_full_access(full),
    );
    // Thread đã tạo trước lượt (PM Mode) chưa có rollout nên không `thread/resume`: dùng luôn id đó
    let thread_id = match (pre_created, resume.as_deref()) {
        (true, Some(tid)) => tid.to_string(),
        _ => {
            open_thread(
                &client,
                resume.as_deref(),
                &ctx.cwd,
                model.as_deref(),
                &policy.thread_params,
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
                account,
                client: client.clone(),
                waiting: Vec::new(),
            },
        );
    }

    // Đăng ký nhận sự kiện chỉ từ app-server của tài khoản này trước `turn/start`
    let events = client.subscribe();
    let mut turn_params = json!({
        "threadId": thread_id,
        "input": user_input(&text, &images),
    });
    if let Value::Object(map) = &mut turn_params {
        if let Value::Object(policy_map) = policy.turn_params {
            map.extend(policy_map);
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
    client: ClientHandle,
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
async fn reconcile(client: &ClientHandle, thread_id: &str, turn_id: &str) -> Option<Outcome> {
    // Lượt đang chạy là lượt mới nhất của thread (mặc định sắp giảm dần): chỉ cần một bản ghi
    let params = json!({ "threadId": thread_id, "limit": 1 });
    match client
        .request("thread/turns/list", params, codex::REQUEST_TIMEOUT)
        .await
    {
        Ok(v) => reconciled_outcome(&v, turn_id),
        Err(e) if e.contains("đã thoát") || e.contains("đã dừng") => Some(Outcome::failed(
            format!("codex app-server đã dừng giữa lượt: {e}"),
        )),
        Err(_) => None,
    }
}

/// Phản hồi thiếu trạng thái không xác nhận lượt đã xong. Tiếp tục đợi
/// `turn/completed` hoặc lần đối soát sau nếu app-server trả dữ liệu chưa đủ.
fn reconciled_outcome(reply: &Value, turn_id: &str) -> Option<Outcome> {
    let turn = reply
        .get("data")?
        .as_array()?
        .iter()
        .find(|t| t.get("id").and_then(Value::as_str) == Some(turn_id))?;
    match turn.get("status")?.as_str()? {
        "completed" | "interrupted" | "failed" => Some(Outcome::from_turn(turn)),
        _ => None,
    }
}

/// Xử lý một sự kiện của app-server. Trả kết quả khi lượt này kết thúc.
fn handle_event(
    ctx: &TurnCtx,
    st: &mut TurnState,
    view: &mut View,
    client: &ClientHandle,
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
    client: &ClientHandle,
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
    client: &ClientHandle,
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
    client: &ClientHandle,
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

fn respond_to(client: &ClientHandle, cid: &str, id: &Value, result: &Value) {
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
    let (client, taken) = with_active(cid, |t| {
        let idx = t
            .waiting
            .iter()
            .position(|(rid, w)| rid == request_id && matches!(w, Waiting::Approval { .. }))?;
        Some((t.client.clone(), t.waiting.remove(idx).1))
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
    Some(client.respond(&rpc_id, &result))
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
        Some((t.client.clone(), t.waiting.remove(idx).1))
    })
    .flatten();
    let Some((client, Waiting::UserInput { rpc_id, questions })) = taken else {
        return false;
    };
    let texts: Vec<String> = questions.iter().map(|(_, q)| q.clone()).collect();
    let answers = super::claude_channel::answers_for(text, &texts);
    let map: serde_json::Map<String, Value> = questions
        .iter()
        .zip(answers.iter())
        .map(|((qid, _), (_, answer))| (qid.clone(), json!({ "answers": [answer] })))
        .collect();
    match client.respond(&rpc_id, &json!({ "answers": map })) {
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
        Some((t.client.clone(), t.waiting.remove(idx).1))
    })
    .flatten();
    let Some((client, Waiting::UserInput { rpc_id, .. })) = taken else {
        return false;
    };
    eprintln!("[CODEX] conv='{cid}' bỏ câu hỏi: {reason}");
    respond_to(&client, cid, &rpc_id, &json!({ "answers": {} }));
    surface(state, cid);
    true
}

/// Từ chối mọi yêu cầu còn chờ (lượt bị dừng hoặc kết thúc) để tiến trình không treo
fn deny_waiting(state: &AppState, cid: &str) {
    let Some((client, pending)) =
        with_active(cid, |t| (t.client.clone(), std::mem::take(&mut t.waiting)))
    else {
        return;
    };
    if pending.is_empty() {
        return;
    }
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

/// Dừng lượt Codex đang chạy bằng `turn/interrupt` trên đúng client của lượt; không đụng lượt khác.
/// `false` nếu conversation không có lượt Codex đang chạy (hoặc lượt chưa có id).
pub(crate) fn interrupt(state: &AppState, cid: &str) -> bool {
    let Some((client, thread_id, Some(turn_id))) = with_active(cid, |t| {
        (t.client.clone(), cid.to_string(), t.turn_id.clone())
    }) else {
        return false;
    };
    deny_waiting(state, cid);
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

/// Chèn tin nhắn vào lượt Codex đang chạy (`turn/steer`) trên đúng client của lượt.
/// Lỗi thì người gọi xếp hàng follow-up.
pub(crate) async fn steer(cid: &str, text: &str, images: &[PreparedImage]) -> Result<(), String> {
    let (client, thread_id, turn_id) = with_active(cid, |t| {
        (t.client.clone(), cid.to_string(), t.turn_id.clone())
    })
    .ok_or_else(|| "Không có lượt Codex đang chạy".to_string())?;
    let turn_id = turn_id.ok_or_else(|| "Lượt Codex chưa sẵn sàng nhận tin".to_string())?;
    let params = json!({
        "threadId": thread_id,
        "expectedTurnId": turn_id,
        "input": user_input(text, images),
    });
    client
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
    fn silent_turn_only_finishes_on_confirmed_terminal_status() {
        for turn in [
            json!({"id":"t", "status":"inProgress"}),
            json!({"id":"t"}),
            json!({"id":"t", "status":"unknown"}),
            json!({"id":"other", "status":"completed"}),
        ] {
            assert!(reconciled_outcome(&json!({"data":[turn]}), "t").is_none());
        }
        for status in ["completed", "interrupted", "failed"] {
            let reply = json!({"data":[{"id":"t", "status":status}]});
            assert_eq!(reconciled_outcome(&reply, "t").unwrap().status, status);
        }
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

    /// CLI giả chạy bằng python3 qua stdio JSONL (giống `codex app-server`), ghi lại mọi request và
    /// response mà server nhận được để kiểm chứng định tuyến theo tài khoản.
    struct FakeCli {
        account: Option<String>,
        events: broadcast::Sender<CodexEvent>,
        stdin: StdMutex<std::process::ChildStdin>,
        pending: Arc<StdMutex<HashMap<u64, tokio::sync::oneshot::Sender<Result<Value, String>>>>>,
        next_id: std::sync::atomic::AtomicU64,
        child: StdMutex<std::process::Child>,
    }

    impl FakeCli {
        fn spawn(account: Option<&str>) -> Option<Arc<Self>> {
            const SCRIPT: &str = r#"
import json, sys

def send(obj):
    print(json.dumps(obj), flush=True)

def reply(i, result):
    send({"id": i, "result": result})

recorded_requests = []
recorded_responses = []

for line in sys.stdin:
    try:
        msg = json.loads(line)
    except Exception:
        continue
    if "method" not in msg:
        recorded_responses.append(msg)
        continue
    m = msg.get("method")
    i = msg.get("id")
    p = msg.get("params") or {}
    if m == "_emit":
        send({"method": p["method"], "params": p["params"]})
        reply(i, {"ok": True})
    elif m == "_emit_req":
        send({"id": p["id"], "method": p["method"], "params": p["params"]})
        reply(i, {"ok": True})
    elif m == "_recorded":
        reply(i, {"requests": recorded_requests, "responses": recorded_responses})
    else:
        recorded_requests.append({"method": m, "params": p})
        if m == "thread/start":
            tid = p.get("cwd") or "thread-default"
            reply(i, {"thread": {"id": tid}})
        elif m == "thread/resume":
            reply(i, {"thread": {"id": p["threadId"]}})
        elif m == "turn/start":
            reply(i, {"turn": {"id": "turn-" + p["threadId"]}})
        elif m == "turn/steer":
            reply(i, {"turnId": p["expectedTurnId"]})
        elif m == "turn/interrupt":
            reply(i, {"interrupted": True})
        else:
            reply(i, {"ok": True})
"#;
            let mut child = std::process::Command::new("python3")
                .args(["-I", "-c", SCRIPT])
                .stdin(std::process::Stdio::piped())
                .stdout(std::process::Stdio::piped())
                .spawn()
                .ok()?;
            let stdin = child.stdin.take()?;
            let stdout = child.stdout.take()?;
            let (events, _) = broadcast::channel(64);
            let pending: Arc<
                StdMutex<HashMap<u64, tokio::sync::oneshot::Sender<Result<Value, String>>>>,
            > = Arc::new(StdMutex::new(HashMap::new()));
            let ev_tx = events.clone();
            let pend = pending.clone();
            std::thread::spawn(move || {
                use std::io::BufRead;
                for line in std::io::BufReader::new(stdout)
                    .lines()
                    .map_while(Result::ok)
                {
                    let Ok(msg) = serde_json::from_str::<Value>(&line) else {
                        continue;
                    };
                    match (msg.get("id"), msg.get("method").and_then(Value::as_str)) {
                        (Some(id), Some(method)) => {
                            let params = msg.get("params").cloned().unwrap_or(Value::Null);
                            let _ = ev_tx.send(CodexEvent::ServerRequest {
                                id: id.clone(),
                                method: method.to_string(),
                                params,
                            });
                        }
                        (None, Some(method)) => {
                            let params = msg.get("params").cloned().unwrap_or(Value::Null);
                            let _ = ev_tx.send(CodexEvent::Notification {
                                method: method.to_string(),
                                params,
                            });
                        }
                        (Some(id), None) => {
                            if let Some(n) = id.as_u64() {
                                if let Some(tx) =
                                    pend.lock().unwrap_or_else(|e| e.into_inner()).remove(&n)
                                {
                                    let _ = tx.send(Ok(msg
                                        .get("result")
                                        .cloned()
                                        .unwrap_or(Value::Null)));
                                }
                            }
                        }
                        _ => {}
                    }
                }
            });
            Some(Arc::new(Self {
                account: account.map(str::to_string),
                events,
                stdin: StdMutex::new(stdin),
                pending,
                next_id: std::sync::atomic::AtomicU64::new(1),
                child: StdMutex::new(child),
            }))
        }

        fn send_line(&self, line: Value) -> Result<(), String> {
            use std::io::Write;
            let mut stdin = self.stdin.lock().unwrap_or_else(|e| e.into_inner());
            writeln!(stdin, "{line}").map_err(|e| e.to_string())?;
            stdin.flush().map_err(|e| e.to_string())
        }

        async fn emit(&self, method: &str, params: Value) {
            self.request(
                "_emit",
                json!({ "method": method, "params": params }),
                Duration::from_secs(5),
            )
            .await
            .expect("emit notification");
        }

        async fn emit_server_request(&self, id: Value, method: &str, params: Value) {
            self.request(
                "_emit_req",
                json!({ "id": id, "method": method, "params": params }),
                Duration::from_secs(5),
            )
            .await
            .expect("emit server request");
        }

        async fn recorded(&self) -> (Vec<Value>, Vec<Value>) {
            let v = self
                .request("_recorded", json!({}), Duration::from_secs(5))
                .await
                .expect("read recorded");
            let reqs = v["requests"].as_array().cloned().unwrap_or_default();
            let resps = v["responses"].as_array().cloned().unwrap_or_default();
            (reqs, resps)
        }

        fn close(&self) {
            let _ = self.child.lock().unwrap_or_else(|e| e.into_inner()).kill();
            let _ = self.child.lock().unwrap_or_else(|e| e.into_inner()).wait();
        }
    }

    impl RpcClient for FakeCli {
        fn account(&self) -> Option<&str> {
            self.account.as_deref()
        }

        fn subscribe(&self) -> broadcast::Receiver<CodexEvent> {
            self.events.subscribe()
        }

        fn request<'a>(
            &'a self,
            method: &'a str,
            params: Value,
            timeout: Duration,
        ) -> RpcFuture<'a> {
            Box::pin(async move {
                let id = self
                    .next_id
                    .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                let (tx, rx) = tokio::sync::oneshot::channel();
                self.pending
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .insert(id, tx);
                self.send_line(json!({ "id": id, "method": method, "params": params }))?;
                tokio::time::timeout(timeout, rx)
                    .await
                    .map_err(|_| format!("codex app-server không trả lời {method}"))?
                    .map_err(|_| format!("codex app-server đã thoát trước khi trả lời {method}"))?
            })
        }

        fn respond(&self, request_id: &Value, result: &Value) -> Result<(), String> {
            self.send_line(json!({ "id": request_id, "result": result }))
        }
    }

    fn test_state() -> AppState {
        let (_, io) = socketioxide::SocketIo::new_layer();
        AppState::new(io)
    }

    fn test_ctx(state: &AppState, thread_cwd: &str) -> TurnCtx {
        TurnCtx {
            state: state.clone(),
            pid: 0,
            cwd: thread_cwd.to_string(),
            prompt: "test".to_string(),
            started_at: Utc::now().to_rfc3339(),
            model: "gpt-test".to_string(),
            request: ChatSendRequest {
                prompt: String::new(),
                project_path: String::new(),
                conversation_id: String::new(),
                agent_name: String::new(),
                model: String::new(),
                images: Vec::new(),
                client_message_id: None,
                pm_mode: false,
                agy_account_id: None,
            },
            attempt: 0,
            provider: Provider::Codex,
            autonomous: false,
            delegated_root: None,
        }
    }

    fn stream_snapshot(state: &AppState, cid: &str) -> Option<ChatTurnStreamState> {
        state.active_streams.lock().ok()?.get(cid).cloned()
    }

    async fn wait_for(desc: &str, mut cond: impl FnMut() -> bool) {
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while std::time::Instant::now() < deadline {
            if cond() {
                return;
            }
            tokio::time::sleep(Duration::from_millis(15)).await;
        }
        panic!("hết thời gian chờ: {desc}");
    }

    #[test]
    fn account_validation_rejects_missing_invalid_and_mismatched_without_main_fallback() {
        assert_eq!(
            validate_account_with(None, |_| panic!("Main không được tra DB")),
            Ok(None)
        );
        assert_eq!(
            validate_account_with(Some(""), |_| panic!("rỗng là Main")),
            Ok(None)
        );
        assert_eq!(
            validate_account_with(Some("MAIN"), |_| panic!("main là Main")),
            Ok(None)
        );

        let err = validate_account_with(Some("sb-000000000000"), |_| Ok(false)).unwrap_err();
        assert!(
            err.contains("Không tìm thấy tài khoản Codex sandbox"),
            "{err}"
        );

        assert!(validate_account_with(Some("../escape"), |_| Ok(true)).is_err());

        let db_err =
            validate_account_with(Some("sb-aaaaaaaaaaaa"), |_| Err("lỗi đọc DB".to_string()))
                .unwrap_err();
        assert!(db_err.contains("lỗi đọc DB"), "{db_err}");

        // Lệch tài khoản khi resume: không rơi về Main và không đổi sang tài khoản khác
        let linked_to_sb =
            resolve_turn_account_with(Some("sb-aaaaaaaaaaaa"), None, true, |_| Ok(true))
                .unwrap_err();
        assert!(
            linked_to_sb.contains("không thể chạy bằng tài khoản chính"),
            "{linked_to_sb}"
        );

        let switched = resolve_turn_account_with(
            Some("sb-aaaaaaaaaaaa"),
            Some("sb-bbbbbbbbbbbb"),
            true,
            |_| Ok(true),
        )
        .unwrap_err();
        assert!(switched.contains("Không thể đổi tài khoản"), "{switched}");

        assert_eq!(
            resolve_turn_account_with(
                Some("sb-aaaaaaaaaaaa"),
                Some("sb-aaaaaaaaaaaa"),
                true,
                |_| Ok(true),
            ),
            Ok(Some("sb-aaaaaaaaaaaa".to_string()))
        );
        assert_eq!(
            resolve_turn_account_with(None, Some("sb-aaaaaaaaaaaa"), false, |_| Ok(true)),
            Ok(Some("sb-aaaaaaaaaaaa".to_string()))
        );
        assert_eq!(
            resolve_turn_account_with(None, Some("sb-aaaaaaaaaaaa"), true, |_| Ok(true))
                .unwrap_err(),
            "Không thể đổi tài khoản Codex cho cuộc hội thoại đã bắt đầu"
        );
    }

    #[tokio::test]
    async fn missing_account_and_unknown_conversation_return_vietnamese_errors() {
        let state = test_state();
        let err_create = create_thread_for_account("/tmp", "gpt-test", Some("../bad".to_string()))
            .await
            .unwrap_err();
        assert!(!err_create.is_empty());

        let err_start = start_turn_for_account(
            test_ctx(&state, "/tmp"),
            None,
            false,
            "hi".to_string(),
            vec![],
            None,
            Some("../bad".to_string()),
        )
        .await
        .unwrap_err();
        assert!(!err_start.is_empty());

        let missing_cid = "codex-missing-conv-xc3";
        let steer_err = steer(missing_cid, "chen", &[]).await.unwrap_err();
        assert!(
            steer_err.contains("Không có lượt Codex đang chạy"),
            "{steer_err}"
        );
        assert!(!interrupt(&state, missing_cid));
        assert!(answer_approval(&state, missing_cid, "codex-1", true).is_none());
        assert!(!try_answer(&state, missing_cid, "đáp án"));
        assert!(!cancel_user_input(&state, missing_cid, "hủy"));
    }

    #[tokio::test]
    async fn two_accounts_parallel_isolate_events_policy_and_interrupt() {
        let (Some(main_cli), Some(sb_cli)) = (
            FakeCli::spawn(None),
            FakeCli::spawn(Some("sb-aaaaaaaaaaaa")),
        ) else {
            eprintln!("bỏ qua: không có python3");
            return;
        };
        let state = test_state();
        let main_tid = "xc3-parallel-main";
        let sb_tid = "xc3-parallel-sb";

        let got_main = start_turn_with_client(
            test_ctx(&state, main_tid),
            ClientHandle(main_cli.clone()),
            None,
            false,
            None,
            false,
            "hello main".to_string(),
            vec![],
            None,
        )
        .await
        .unwrap();
        let got_sb = start_turn_with_client(
            test_ctx(&state, sb_tid),
            ClientHandle(sb_cli.clone()),
            Some("sb-aaaaaaaaaaaa".to_string()),
            false,
            None,
            false,
            "hello sb".to_string(),
            vec![],
            None,
        )
        .await
        .unwrap();
        assert_eq!(got_main, main_tid);
        assert_eq!(got_sb, sb_tid);
        assert_eq!(active_account(main_tid), Some(None));
        assert_eq!(
            active_account(sb_tid),
            Some(Some("sb-aaaaaaaaaaaa".to_string()))
        );

        // Phát sự kiện giả chéo threadId từ sandbox sang Main: Main tuyệt đối không được nhận
        sb_cli
            .emit(
                "item/agentMessage/delta",
                json!({ "threadId": main_tid, "itemId": "leak", "delta": "LEAK-FROM-SB" }),
            )
            .await;
        main_cli
            .emit(
                "item/agentMessage/delta",
                json!({ "threadId": sb_tid, "itemId": "leak", "delta": "LEAK-FROM-MAIN" }),
            )
            .await;
        main_cli
            .emit(
                "item/agentMessage/delta",
                json!({ "threadId": main_tid, "itemId": "m1", "delta": "MAIN-OK" }),
            )
            .await;
        sb_cli
            .emit(
                "item/agentMessage/delta",
                json!({ "threadId": sb_tid, "itemId": "s1", "delta": "SB-OK" }),
            )
            .await;
        sb_cli
            .emit(
                "turn/plan/updated",
                json!({
                    "threadId": sb_tid,
                    "explanation": "SB plan",
                    "plan": [{ "step": "Bước riêng sandbox", "status": "inProgress" }],
                }),
            )
            .await;

        wait_for("Main và Sandbox nhận đủ delta riêng", || {
            let m = stream_snapshot(&state, main_tid)
                .map(|s| s.streaming_text)
                .unwrap_or_default();
            let s = stream_snapshot(&state, sb_tid)
                .map(|s| s.streaming_text)
                .unwrap_or_default();
            m.contains("MAIN-OK") && s.contains("SB-OK") && s.contains("Bước riêng sandbox")
        })
        .await;
        let main_text = stream_snapshot(&state, main_tid).unwrap().streaming_text;
        let sb_text = stream_snapshot(&state, sb_tid).unwrap().streaming_text;
        assert!(!main_text.contains("LEAK-FROM-SB"), "{main_text}");
        assert!(!main_text.contains("Bước riêng sandbox"), "{main_text}");
        assert!(!sb_text.contains("LEAK-FROM-MAIN"), "{sb_text}");

        // Steer chỉ đi tới sandbox
        steer(sb_tid, "chen vao sb", &[]).await.unwrap();

        // Yêu cầu duyệt quyền và câu hỏi chỉ đi qua đúng client sandbox
        sb_cli
            .emit_server_request(
                json!("req-sb-1"),
                "item/commandExecution/requestApproval",
                json!({ "threadId": sb_tid, "command": "ls", "cwd": sb_tid }),
            )
            .await;
        wait_for("approval hiện trên stream sandbox", || {
            stream_snapshot(&state, sb_tid)
                .and_then(|s| s.permission_request)
                .is_some_and(|p| p.request_id == "codex-req-sb-1")
        })
        .await;
        assert!(
            stream_snapshot(&state, main_tid)
                .and_then(|s| s.permission_request)
                .is_none(),
            "Main không được hiện approval của sandbox"
        );
        answer_approval(&state, sb_tid, "codex-req-sb-1", true)
            .expect("phải trả lời approval sandbox")
            .unwrap();

        sb_cli
            .emit_server_request(
                json!("req-sb-q"),
                "item/tool/requestUserInput",
                json!({
                    "threadId": sb_tid,
                    "questions": [{ "id": "q1", "question": "Chọn gì?" }],
                }),
            )
            .await;
        wait_for("awaiting_answer bật trên stream sandbox", || {
            stream_snapshot(&state, sb_tid).is_some_and(|s| s.awaiting_answer)
        })
        .await;
        assert!(try_answer(&state, sb_tid, "Chọn A"));

        // Interrupt sandbox KHÔNG được gửi turn/interrupt tới Main
        assert!(interrupt(&state, sb_tid));
        tokio::time::sleep(Duration::from_millis(80)).await;
        sb_cli
            .emit(
                "turn/completed",
                json!({ "threadId": sb_tid, "turn": { "id": format!("turn-{sb_tid}"), "status": "interrupted" } }),
            )
            .await;
        wait_for("lượt sandbox kết thúc", || {
            active_account(sb_tid).is_none()
        })
        .await;
        assert_eq!(
            active_account(main_tid),
            Some(None),
            "lượt Main vẫn phải đang chạy khi dừng sandbox"
        );

        // Main vẫn hoàn tất bình thường
        main_cli
            .emit(
                "turn/completed",
                json!({ "threadId": main_tid, "turn": { "id": format!("turn-{main_tid}"), "status": "completed" } }),
            )
            .await;
        wait_for("lượt Main kết thúc", || {
            active_account(main_tid).is_none()
        })
        .await;

        let (main_reqs, main_resps) = main_cli.recorded().await;
        let (sb_reqs, sb_resps) = sb_cli.recorded().await;

        // Policy theo từng tài khoản (XC1)
        let main_thread = main_reqs
            .iter()
            .find(|r| r["method"] == "thread/start")
            .unwrap();
        assert_eq!(main_thread["params"]["approvalPolicy"], "on-request");
        assert_eq!(main_thread["params"]["sandbox"], "workspace-write");
        let main_turn = main_reqs
            .iter()
            .find(|r| r["method"] == "turn/start")
            .unwrap();
        assert_eq!(
            main_turn["params"]["sandboxPolicy"]["type"],
            "workspaceWrite"
        );

        let sb_thread = sb_reqs
            .iter()
            .find(|r| r["method"] == "thread/start")
            .unwrap();
        assert_eq!(sb_thread["params"]["approvalPolicy"], "on-request");
        assert_eq!(sb_thread["params"]["approvalsReviewer"], "user");
        assert_eq!(sb_thread["params"]["sandbox"], "danger-full-access");
        let sb_turn = sb_reqs
            .iter()
            .find(|r| r["method"] == "turn/start")
            .unwrap();
        assert_eq!(sb_turn["params"]["approvalsReviewer"], "user");
        assert_eq!(
            sb_turn["params"]["sandboxPolicy"]["type"],
            "externalSandbox"
        );

        // steer & interrupt chỉ có trên sandbox
        assert!(sb_reqs.iter().any(|r| r["method"] == "turn/steer"));
        assert!(sb_reqs.iter().any(|r| r["method"] == "turn/interrupt"));
        assert!(!main_reqs.iter().any(|r| r["method"] == "turn/steer"));
        assert!(!main_reqs.iter().any(|r| r["method"] == "turn/interrupt"));

        // respond approval và requestUserInput chỉ có trên sandbox
        assert!(
            main_resps.is_empty(),
            "Main không được nhận response: {main_resps:?}"
        );
        assert!(sb_resps
            .iter()
            .any(|r| r["id"] == "req-sb-1" && r["result"]["decision"] == "accept"));
        assert!(sb_resps.iter().any(
            |r| r["id"] == "req-sb-q" && r["result"]["answers"]["q1"]["answers"][0] == "Chọn A"
        ));

        main_cli.close();
        sb_cli.close();
    }

    #[tokio::test]
    async fn resume_and_cancel_user_input_route_to_exact_sandbox_client() {
        let (Some(sb1), Some(sb2)) = (
            FakeCli::spawn(Some("sb-111111111111")),
            FakeCli::spawn(Some("sb-222222222222")),
        ) else {
            eprintln!("bỏ qua: không có python3");
            return;
        };
        let state = test_state();
        let tid1 = "xc3-resume-sb1";
        let tid2 = "xc3-resume-sb2";

        start_turn_with_client(
            test_ctx(&state, tid1),
            ClientHandle(sb1.clone()),
            Some("sb-111111111111".to_string()),
            true,
            Some(tid1.to_string()),
            false,
            "resume 1".to_string(),
            vec![],
            None,
        )
        .await
        .unwrap();
        start_turn_with_client(
            test_ctx(&state, tid2),
            ClientHandle(sb2.clone()),
            Some("sb-222222222222".to_string()),
            false,
            Some(tid2.to_string()),
            false,
            "resume 2".to_string(),
            vec![],
            None,
        )
        .await
        .unwrap();

        sb1.emit_server_request(
            json!("q-sb1"),
            "item/tool/requestUserInput",
            json!({
                "threadId": tid1,
                "questions": [{ "id": "q", "question": "Hỏi sb1?" }],
            }),
        )
        .await;
        wait_for("câu hỏi sb1", || {
            stream_snapshot(&state, tid1).is_some_and(|s| s.awaiting_answer)
        })
        .await;
        assert!(cancel_user_input(&state, tid1, "hủy"));

        for (cli, tid) in [(&sb1, tid1), (&sb2, tid2)] {
            cli.emit(
                "turn/completed",
                json!({ "threadId": tid, "turn": { "id": format!("turn-{tid}"), "status": "completed" } }),
            )
            .await;
        }
        wait_for("cả hai lượt kết thúc", || {
            active_account(tid1).is_none() && active_account(tid2).is_none()
        })
        .await;

        let (reqs1, resps1) = sb1.recorded().await;
        let (reqs2, resps2) = sb2.recorded().await;
        let r1 = reqs1
            .iter()
            .find(|r| r["method"] == "thread/resume")
            .unwrap();
        assert_eq!(r1["params"]["approvalPolicy"], "never");
        assert_eq!(r1["params"]["sandbox"], "danger-full-access");
        assert!(r1["params"].get("approvalsReviewer").is_none());
        let t1 = reqs1.iter().find(|r| r["method"] == "turn/start").unwrap();
        assert_eq!(t1["params"]["sandboxPolicy"]["type"], "externalSandbox");
        assert_eq!(t1["params"]["approvalPolicy"], "never");

        let r2 = reqs2
            .iter()
            .find(|r| r["method"] == "thread/resume")
            .unwrap();
        assert_eq!(r2["params"]["approvalPolicy"], "on-request");
        assert_eq!(r2["params"]["approvalsReviewer"], "user");
        assert_eq!(r2["params"]["sandbox"], "danger-full-access");

        assert!(resps1
            .iter()
            .any(|r| r["id"] == "q-sb1" && r["result"]["answers"] == json!({})));
        assert!(resps2.is_empty());

        sb1.close();
        sb2.close();
    }
}
