//! Client cho `codex app-server` (provider codex-cli), hỗ trợ cả tài khoản chính (Main) và
//! nhiều tài khoản sandbox `bwrap` độc lập.
//!
//! Giao thức giống extension OpenAI Codex: spawn `codex app-server`, gửi `initialize` (clientInfo +
//! capabilities) rồi notification `initialized`, sau đó gọi các method JSON-RPC như `thread/start`,
//! `turn/start`, `model/list`, `account/read`.
//!
//! - Tài khoản chính (`None` / rỗng / `"main"`): một tiến trình dùng chung ([`shared`]).
//! - Mỗi tài khoản sandbox (`Some(id)`): một tiến trình `codex app-server` riêng qua
//!   [`client_for`], bọc `bwrap` (`cli_sandbox::wrap_cli_command(CliKind::Codex, ..)`), có file log
//!   riêng và tự dựng lại khi chết.
//! - Sự kiện (notification, server-request) đi qua [`CodexClient::subscribe`] (chỉ tài khoản đó,
//!   giữ tương thích ngược) hoặc [`CodexClient::subscribe_tagged`] / [`subscribe_all`] kèm
//!   `account: Option<String>`.
//! - Dọn tiến trình ([`shutdown_account`], [`CodexClient::shutdown`], và khi tái tạo phiên) luôn
//!   leo thang `SIGTERM` → `SIGKILL` qua `killpg` để không sót `inner bwrap` (PID 1 của PID
//!   namespace) và cháu `setsid` (spike S2 §6.2).
//! - Không có timeout nào kill tiến trình. Timeout chỉ áp cho một request RPC: hết giờ thì bỏ chờ.
//!
//! Schema tham chiếu sinh bằng `codex app-server generate-json-schema --out <thư mục>`.

#![allow(dead_code)]

mod process;
mod rpc;

pub use rpc::{CodexAccountEvent, CodexEvent};

use crate::cli_sandbox::{self, CliKind};
use crate::infra::paths;
use crate::infra::tools;
use process::Session;
use serde_json::{json, Value};
use std::collections::HashMap;
#[cfg(test)]
use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
use std::time::Duration;
use tokio::sync::{broadcast, Mutex as AsyncMutex};

const APP_SERVER_ARG: &str = "app-server";
const CLIENT_NAME: &str = "muop-agent";
const LOG_FILE: &str = "codex-app-server.log";
/// Số sự kiện giữ cho người nghe chậm trước khi bị bỏ bớt
const EVENT_CAPACITY: usize = 512;
/// Thời gian chờ bắt tay `initialize`
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(30);
/// Thời gian chờ mặc định cho một request RPC ngắn
pub const REQUEST_TIMEOUT: Duration = Duration::from_secs(30);

/// Đường dẫn tệp `codex` (dò bằng `tools::require`, không hardcode). Lỗi khi không tìm thấy.
pub fn bin() -> Result<String, String> {
    tools::require("codex")
}

/// Chuẩn hóa tham số `account`: `None`, chuỗi rỗng hoặc `"main"` (không phân biệt hoa/thường)
/// đều quy về `None` (tài khoản chính Main).
pub fn normalize_account(account: Option<&str>) -> Option<String> {
    account
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("main"))
        .map(str::to_string)
}

/// Chế độ quyền của Codex (dùng chung theo provider, D6).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CodexPermissionMode {
    /// Chế độ hỏi (`on-request`)
    Ask,
    /// Chế độ toàn quyền (`never`)
    Full,
}

impl CodexPermissionMode {
    /// Ánh xạ từ cờ `full_access` đang lưu trong cấu hình Codex.
    pub fn from_full_access(full: bool) -> Self {
        if full {
            Self::Full
        } else {
            Self::Ask
        }
    }

    /// Parse chuỗi chế độ (`"full"` → [`Self::Full`], còn lại → [`Self::Ask`]).
    pub fn from_str_lossy(raw: &str) -> Self {
        if raw.trim().eq_ignore_ascii_case("full") {
            Self::Full
        } else {
            Self::Ask
        }
    }
}

/// Tham số chính sách duyệt và sandbox gửi kèm `thread/start` (`thread/resume`) và `turn/start`.
///
/// Theo kết luận spike S2 §4: trong `bwrap` có AppArmor `unpriv_bwrap`, mọi chế độ sandbox lồng của
/// Codex (`workspace-write`, `read-only`, `use_legacy_landlock`) đều lỗi; lớp cô lập thực tế là
/// `bwrap` ngoài. Do đó tài khoản sandbox dùng `sandbox: "danger-full-access"` cho `thread/start`,
/// `sandboxPolicy: {"type": "externalSandbox", "networkAccess": "enabled"}` cho `turn/start`, và
/// vẫn giữ `approvalPolicy: "on-request"` + `approvalsReviewer: "user"` ở chế độ [`CodexPermissionMode::Ask`].
#[derive(Debug, Clone, PartialEq)]
pub struct CodexSandboxPolicy {
    /// Tham số trộn vào `thread/start` và `thread/resume`.
    pub thread_params: Value,
    /// Tham số trộn vào `turn/start`.
    pub turn_params: Value,
}

/// Chính sách duyệt và sandbox theo tài khoản (`None` = Main, `Some(id)` = sandbox) và chế độ quyền.
///
/// - **Main (`None` / rỗng / `"main"`)**: giữ nguyên hành vi cũ (`workspace-write` + `workspaceWrite`
///   khi `Ask`; `danger-full-access` + `dangerFullAccess` khi `Full`).
/// - **Sandbox (`Some(id)`)**:
///   - `thread_params`: luôn đặt `sandbox: "danger-full-access"`.
///   - `turn_params`: luôn đặt `sandboxPolicy: {"type": "externalSandbox", "networkAccess": "enabled"}`.
///   - `Ask`: giữ `approvalPolicy: "on-request"` và đặt tường minh `approvalsReviewer: "user"`.
///   - `Full`: `approvalPolicy: "never"` (giống Main, không ép `approvalsReviewer`).
pub fn sandbox_policy_for(account: Option<&str>, mode: CodexPermissionMode) -> CodexSandboxPolicy {
    let is_sandbox = normalize_account(account).is_some();
    match (is_sandbox, mode) {
        (false, CodexPermissionMode::Ask) => CodexSandboxPolicy {
            thread_params: json!({
                "approvalPolicy": "on-request",
                "sandbox": "workspace-write",
            }),
            turn_params: json!({
                "approvalPolicy": "on-request",
                "sandboxPolicy": { "type": "workspaceWrite", "networkAccess": false },
            }),
        },
        (false, CodexPermissionMode::Full) => CodexSandboxPolicy {
            thread_params: json!({
                "approvalPolicy": "never",
                "sandbox": "danger-full-access",
            }),
            turn_params: json!({
                "approvalPolicy": "never",
                "sandboxPolicy": { "type": "dangerFullAccess" },
            }),
        },
        (true, CodexPermissionMode::Ask) => CodexSandboxPolicy {
            thread_params: json!({
                "approvalPolicy": "on-request",
                "approvalsReviewer": "user",
                "sandbox": "danger-full-access",
            }),
            turn_params: json!({
                "approvalPolicy": "on-request",
                "approvalsReviewer": "user",
                "sandboxPolicy": { "type": "externalSandbox", "networkAccess": "enabled" },
            }),
        },
        (true, CodexPermissionMode::Full) => CodexSandboxPolicy {
            thread_params: json!({
                "approvalPolicy": "never",
                "sandbox": "danger-full-access",
            }),
            turn_params: json!({
                "approvalPolicy": "never",
                "sandboxPolicy": { "type": "externalSandbox", "networkAccess": "enabled" },
            }),
        },
    }
}

/// Cách khởi chạy app-server: trực tiếp (Main), bọc `bwrap` (sandbox), hoặc lệnh giả khi test.
enum Launch {
    Codex,
    Sandbox {
        account_id: String,
    },
    #[cfg(test)]
    Command {
        program: OsString,
        args: Vec<String>,
    },
}

struct Inner {
    account: Option<String>,
    launch: Launch,
    log: Option<PathBuf>,
    /// Chỉ một luồng được dựng tiến trình tại một thời điểm
    gate: AsyncMutex<()>,
    /// Tiến trình hiện tại (có thể đã chết; `live()` mới là bản dùng được)
    current: Mutex<Option<Arc<Session>>>,
    /// Kênh sự kiện riêng của client này (Main không nhận sự kiện của sandbox)
    events: broadcast::Sender<CodexEvent>,
    /// Kênh sự kiện riêng có gắn `account: Option<String>`
    tagged_events: broadcast::Sender<CodexAccountEvent>,
    /// Kênh sự kiện chung của registry (tất cả tài khoản, luôn gắn `account`)
    global_events: Option<broadcast::Sender<CodexAccountEvent>>,
}

/// Handle dùng chung tới app-server của một tài khoản. Sao chép rẻ (Arc bên trong).
#[derive(Clone)]
pub struct CodexClient {
    inner: Arc<Inner>,
}

/// Registry quản lý `CodexClient` của tài khoản chính (Main) và từng tài khoản sandbox độc lập.
struct Registry {
    main: CodexClient,
    accounts: Mutex<HashMap<String, CodexClient>>,
    all_events: broadcast::Sender<CodexAccountEvent>,
    #[cfg(test)]
    test_command: Option<(OsString, Vec<String>)>,
}

impl Registry {
    fn new_production() -> Self {
        let (all_events, _) = broadcast::channel(EVENT_CAPACITY);
        let main = CodexClient::with_launch(
            Launch::Codex,
            None,
            log_path_for(None),
            Some(all_events.clone()),
        );
        Self {
            main,
            accounts: Mutex::new(HashMap::new()),
            all_events,
            #[cfg(test)]
            test_command: None,
        }
    }

    #[cfg(test)]
    fn new_for_test(program: impl Into<OsString>, args: &[&str]) -> Self {
        let program = program.into();
        let args: Vec<String> = args.iter().map(|a| a.to_string()).collect();
        let (all_events, _) = broadcast::channel(EVENT_CAPACITY);
        let main = CodexClient::with_launch(
            Launch::Command {
                program: program.clone(),
                args: args.clone(),
            },
            None,
            None,
            Some(all_events.clone()),
        );
        Self {
            main,
            accounts: Mutex::new(HashMap::new()),
            all_events,
            test_command: Some((program, args)),
        }
    }

    fn client_for(&self, account: Option<&str>) -> CodexClient {
        let Some(id) = normalize_account(account) else {
            return self.main.clone();
        };
        let mut map = lock(&self.accounts);
        if let Some(existing) = map.get(&id) {
            return existing.clone();
        }
        let client = self.build_sandbox_client(id.clone());
        map.insert(id, client.clone());
        client
    }

    fn build_sandbox_client(&self, id: String) -> CodexClient {
        #[cfg(test)]
        if let Some((ref program, ref args)) = self.test_command {
            return CodexClient::with_launch(
                Launch::Command {
                    program: program.clone(),
                    args: args.clone(),
                },
                Some(id),
                None,
                Some(self.all_events.clone()),
            );
        }
        let log = log_path_for(Some(&id));
        CodexClient::with_launch(
            Launch::Sandbox {
                account_id: id.clone(),
            },
            Some(id),
            log,
            Some(self.all_events.clone()),
        )
    }

    fn is_account_running(&self, account: Option<&str>) -> bool {
        let Some(id) = normalize_account(account) else {
            return self.main.is_running();
        };
        let client = lock(&self.accounts).get(&id).cloned();
        client.is_some_and(|c| c.is_running())
    }

    fn shutdown_account(&self, id: &str) {
        let Some(id) = normalize_account(Some(id)) else {
            // Tuyệt đối không đụng app-server dùng chung của tài khoản chính Main
            return;
        };
        let removed = lock(&self.accounts).remove(&id);
        if let Some(client) = removed {
            client.shutdown();
        }
    }

    #[cfg(test)]
    fn shutdown_account_with_grace(&self, id: &str, grace: Duration) -> bool {
        let Some(id) = normalize_account(Some(id)) else {
            return false;
        };
        let removed = lock(&self.accounts).remove(&id);
        match removed {
            Some(client) => client.shutdown_with_grace(grace),
            None => false,
        }
    }

    fn subscribe_all(&self) -> broadcast::Receiver<CodexAccountEvent> {
        self.all_events.subscribe()
    }
}

static REGISTRY: OnceLock<Registry> = OnceLock::new();

fn registry() -> &'static Registry {
    REGISTRY.get_or_init(Registry::new_production)
}

/// Client dùng chung cho tài khoản chính (Main): một tiến trình app-server cho toàn bộ process.
pub fn shared() -> CodexClient {
    registry().main.clone()
}

/// Lấy [`CodexClient`] theo tài khoản: `None` / rỗng / `"main"` trả [`shared()`], còn `Some(id)`
/// trả client riêng chạy trong sandbox `bwrap` của tài khoản đó.
pub fn client_for(account: Option<&str>) -> CodexClient {
    registry().client_for(account)
}

/// Dừng và gỡ tiến trình `codex app-server` của tài khoản sandbox `id` (dùng khi xóa tài khoản hoặc
/// đổi cờ chia sẻ git/ssh). Leo thang `SIGTERM` → `SIGKILL` qua `killpg`; KHÔNG bao giờ đụng Main.
pub fn shutdown_account(id: &str) {
    registry().shutdown_account(id);
}

/// Tiến trình `codex app-server` của tài khoản (`None` = Main) hiện có đang chạy hay không
/// (không tự dựng tiến trình nếu chưa chạy).
pub fn is_account_running(account: Option<&str>) -> bool {
    registry().is_account_running(account)
}

/// Nhận sự kiện từ mọi tài khoản (Main lẫn sandbox); mỗi sự kiện đều mang `account: Option<String>`.
pub fn subscribe_all() -> broadcast::Receiver<CodexAccountEvent> {
    registry().subscribe_all()
}

/// Đường dẫn file log stderr của `codex app-server` cho tài khoản (`None` = Main).
/// Trả `None` nếu `id` sandbox không hợp lệ (tránh tạo file ngoài `app_data_dir()`).
pub fn log_path_for(account: Option<&str>) -> Option<PathBuf> {
    log_path_in(&paths::app_data_dir(), account)
}

fn log_path_in(app_data_dir: &Path, account: Option<&str>) -> Option<PathBuf> {
    match normalize_account(account) {
        None => Some(app_data_dir.join(LOG_FILE)),
        Some(id) => {
            cli_sandbox::validate_id(&id).ok()?;
            Some(app_data_dir.join(format!("codex-app-server-{id}.log")))
        }
    }
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

impl CodexClient {
    fn with_launch(
        launch: Launch,
        account: Option<String>,
        log: Option<PathBuf>,
        global_events: Option<broadcast::Sender<CodexAccountEvent>>,
    ) -> Self {
        let (events, _) = broadcast::channel(EVENT_CAPACITY);
        let (tagged_events, _) = broadcast::channel(EVENT_CAPACITY);
        Self {
            inner: Arc::new(Inner {
                account,
                launch,
                log,
                gate: AsyncMutex::new(()),
                current: Mutex::new(None),
                events,
                tagged_events,
                global_events,
            }),
        }
    }

    /// Client chạy một lệnh tùy ý (chỉ dùng trong test, thay cho `codex app-server`)
    #[cfg(test)]
    fn with_command(program: impl Into<OsString>, args: &[&str]) -> Self {
        Self::with_launch(
            Launch::Command {
                program: program.into(),
                args: args.iter().map(|a| a.to_string()).collect(),
            },
            None,
            None,
            None,
        )
    }

    /// Id tài khoản sandbox gắn với client này (`None` = tài khoản chính Main).
    pub fn account(&self) -> Option<&str> {
        self.inner.account.as_deref()
    }

    /// Tiến trình app-server của client này hiện có đang chạy hay không.
    pub fn is_running(&self) -> bool {
        self.live().is_some()
    }

    /// Nhận sự kiện từ app-server của riêng tài khoản này (giữ tương thích ngược; Main không nhận
    /// sự kiện của sandbox).
    pub fn subscribe(&self) -> broadcast::Receiver<CodexEvent> {
        self.inner.events.subscribe()
    }

    /// Nhận sự kiện từ app-server của tài khoản này kèm trường `account: Option<String>`.
    pub fn subscribe_tagged(&self) -> broadcast::Receiver<CodexAccountEvent> {
        self.inner.tagged_events.subscribe()
    }

    /// Gửi một request JSON-RPC và chờ kết quả. Dựng lại tiến trình nếu nó đã chết.
    pub async fn request(
        &self,
        method: &str,
        params: Value,
        timeout: Duration,
    ) -> Result<Value, String> {
        let session = self.session().await?;
        session.call(method, params, timeout).await
    }

    /// Trả lời một server-request (ví dụ yêu cầu duyệt lệnh) bằng đúng `id` server đã gửi.
    /// Nếu tiến trình đã chết thì yêu cầu đó không còn và trả lỗi.
    pub fn respond(&self, request_id: &Value, result: &Value) -> Result<(), String> {
        let session = self
            .live()
            .ok_or("codex app-server không còn chạy nên không trả lời được yêu cầu này")?;
        session.respond(request_id, result)
    }

    /// `model/list`: danh sách model của tài khoản
    pub async fn model_list(&self) -> Result<Value, String> {
        self.request("model/list", json!({}), REQUEST_TIMEOUT).await
    }

    /// `account/read`: tài khoản đang đăng nhập (không làm mới token)
    pub async fn account_read(&self) -> Result<Value, String> {
        self.request(
            "account/read",
            json!({ "refreshToken": false }),
            REQUEST_TIMEOUT,
        )
        .await
    }

    /// `account/rateLimits/read`: hạn mức hiện tại của tài khoản
    pub async fn rate_limits_read(&self) -> Result<Value, String> {
        self.request("account/rateLimits/read", Value::Null, REQUEST_TIMEOUT)
            .await
    }

    /// Dừng tiến trình app-server hiện tại (leo thang `SIGTERM` → `SIGKILL` qua `killpg`).
    pub fn shutdown(&self) {
        if let Some(session) = lock(&self.inner.current).take() {
            session.kill();
        }
    }

    #[cfg(test)]
    fn shutdown_with_grace(&self, grace: Duration) -> bool {
        if let Some(session) = lock(&self.inner.current).take() {
            return session.kill_with_grace(grace);
        }
        false
    }

    /// Tiến trình đang dùng được, hoặc `None` nếu chưa có / đã chết
    fn live(&self) -> Option<Arc<Session>> {
        lock(&self.inner.current)
            .as_ref()
            .filter(|s| !s.is_dead())
            .cloned()
    }

    /// Tiến trình đang sống; nếu chưa có hoặc đã chết thì dọn sạch phiên cũ (leo thang `SIGKILL`
    /// nếu còn sót `inner bwrap`/cháu) rồi dựng lại và bắt tay `initialize`.
    async fn session(&self) -> Result<Arc<Session>, String> {
        if let Some(session) = self.live() {
            return Ok(session);
        }
        let _gate = self.inner.gate.lock().await;
        // Luồng khác có thể vừa dựng xong khi mình chờ khóa
        if let Some(session) = self.live() {
            return Ok(session);
        }
        let old = lock(&self.inner.current).take();
        if let Some(old) = old {
            let _ = tokio::task::spawn_blocking(move || old.kill()).await;
        }
        let session = self.spawn()?;
        let handshake = session
            .call(
                "initialize",
                json!({
                    "clientInfo": {
                        "name": CLIENT_NAME,
                        "title": "muop-agent",
                        "version": env!("CARGO_PKG_VERSION"),
                    },
                    // Giống extension: bật API thử nghiệm để nhận đủ sự kiện
                    "capabilities": { "experimentalApi": true },
                }),
                HANDSHAKE_TIMEOUT,
            )
            .await
            .and_then(|_| session.notify("initialized"));
        if let Err(e) = handshake {
            let _ = tokio::task::spawn_blocking(move || session.kill()).await;
            return Err(format!("Không bắt tay được với codex app-server: {e}"));
        }
        *lock(&self.inner.current) = Some(session.clone());
        Ok(session)
    }

    fn spawn(&self) -> Result<Arc<Session>, String> {
        let cmd = match &self.inner.launch {
            Launch::Codex => {
                let mut cmd = Command::new(bin()?);
                cmd.arg(APP_SERVER_ARG);
                cmd
            }
            Launch::Sandbox { account_id } => {
                let profile = cli_sandbox::profile_for(CliKind::Codex, account_id)?;
                let spec = cli_sandbox::spec_for_codex_app_server(&profile, Vec::new());
                let program = bin()?;
                cli_sandbox::wrap_cli_command(
                    CliKind::Codex,
                    account_id,
                    &program,
                    [APP_SERVER_ARG],
                    &spec,
                )?
            }
            #[cfg(test)]
            Launch::Command { program, args } => {
                let mut cmd = Command::new(program);
                cmd.args(args);
                cmd
            }
        };
        Session::spawn_command(
            cmd,
            self.inner.log.as_deref(),
            self.inner.account.clone(),
            self.inner.events.clone(),
            self.inner.tagged_events.clone(),
            self.inner.global_events.clone(),
        )
    }

    #[cfg(test)]
    fn pid(&self) -> Option<u32> {
        self.live().map(|s| s.pid())
    }

    #[cfg(test)]
    fn current_is_dead(&self) -> bool {
        lock(&self.inner.current)
            .as_ref()
            .is_some_and(|s| s.is_dead())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Command as StdCommand;

    /// Tiến trình giả viết bằng python3: nói JSONL giống app-server, đúng thứ tự bắt tay.
    const FAKE_SERVER: &str = r#"
import json, os, signal, sys
ready = False
def send(obj):
    print(json.dumps(obj), flush=True)
def reply(i, result):
    send({"id": i, "result": result})
def fail(i, msg):
    send({"id": i, "error": {"code": -32000, "message": msg}})
while True:
    line = sys.stdin.readline()
    if not line:
        break
    try:
        msg = json.loads(line)
    except Exception:
        continue
    m = msg.get("method")
    i = msg.get("id")
    if m == "initialized":
        ready = True
        continue
    if m is None:
        continue
    if m == "initialize":
        reply(i, {"userAgent": "fake", "echoedClient": msg["params"]["clientInfo"]["name"]})
        continue
    if not ready:
        fail(i, "Not initialized")
        continue
    if m == "echo":
        reply(i, msg.get("params"))
    elif m == "pid":
        reply(i, {"pid": os.getpid()})
    elif m == "nope":
        fail(i, "không có method này")
    elif m == "die":
        os._exit(3)
    elif m == "emit":
        p = msg.get("params") or {}
        send({"method": p.get("method", "account/updated"), "params": p.get("params", {})})
        reply(i, {"emitted": True})
    elif m == "ignore_term":
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        reply(i, {"ignored": True, "pid": os.getpid()})
        # Giữ tiến trình sống ngay cả khi stdin đóng để kiểm chứng leo thang SIGKILL
        while True:
            signal.pause()
    elif m == "ask":
        send({"method": "turn/started", "params": {"threadId": "t1"}})
        send({"id": "srv-1", "method": "item/commandExecution/requestApproval", "params": {"itemId": "x"}})
        answer = sys.stdin.readline()
        resp = json.loads(answer)
        reply(i, {"answered": resp.get("result")})
    else:
        fail(i, "method lạ: " + str(m))
"#;

    /// Lệnh chạy tiến trình giả, hoặc `None` nếu máy không có python3 (test bị bỏ qua)
    fn fake_command() -> Option<(String, Vec<String>)> {
        let ok = StdCommand::new("python3")
            .arg("--version")
            .output()
            .is_ok_and(|o| o.status.success());
        ok.then(|| {
            (
                "python3".to_string(),
                vec!["-I".into(), "-c".into(), FAKE_SERVER.into()],
            )
        })
    }

    fn fake_client() -> Option<CodexClient> {
        let (program, args) = fake_command()?;
        let args: Vec<&str> = args.iter().map(String::as_str).collect();
        Some(CodexClient::with_command(program, &args))
    }

    fn fake_registry() -> Option<Registry> {
        let (program, args) = fake_command()?;
        let args: Vec<&str> = args.iter().map(String::as_str).collect();
        Some(Registry::new_for_test(program, &args))
    }

    const T: Duration = Duration::from_secs(5);

    #[tokio::test]
    async fn handshake_runs_before_first_request() {
        let Some(client) = fake_client() else {
            eprintln!("bỏ qua: không có python3");
            return;
        };
        // Nếu bắt tay chưa xong, tiến trình giả trả "Not initialized"
        let got = client.request("echo", json!({"x": 1}), T).await.unwrap();
        assert_eq!(got, json!({"x": 1}));
        assert!(client.pid().is_some());
        client.shutdown();
    }

    #[tokio::test]
    async fn concurrent_requests_get_their_own_responses() {
        let Some(client) = fake_client() else { return };
        let mut tasks = Vec::new();
        for n in 0..8 {
            let c = client.clone();
            tasks.push(tokio::spawn(async move {
                c.request("echo", json!({ "n": n }), T).await
            }));
        }
        for (n, task) in tasks.into_iter().enumerate() {
            let got = task.await.unwrap().unwrap();
            assert_eq!(got["n"], json!(n), "phản hồi phải khớp đúng request");
        }
        client.shutdown();
    }

    #[tokio::test]
    async fn error_response_is_returned_as_err() {
        let Some(client) = fake_client() else { return };
        let err = client.request("nope", json!({}), T).await.unwrap_err();
        assert!(err.contains("không có method này"), "{err}");
        client.shutdown();
    }

    #[tokio::test]
    async fn server_request_and_notification_reach_subscribers() {
        let Some(client) = fake_client() else { return };
        let mut events = client.subscribe();
        let c = client.clone();
        let asking = tokio::spawn(async move { c.request("ask", json!({}), T).await });

        let mut saw_notification = false;
        let (id, method) = loop {
            let ev = tokio::time::timeout(T, events.recv())
                .await
                .unwrap()
                .unwrap();
            match ev {
                CodexEvent::Notification { method, params } => {
                    assert_eq!(method, "turn/started");
                    assert_eq!(params["threadId"], "t1");
                    saw_notification = true;
                }
                CodexEvent::ServerRequest { id, method, .. } => break (id, method),
            }
        };
        assert!(saw_notification);
        assert_eq!(id, json!("srv-1"));
        assert_eq!(method, "item/commandExecution/requestApproval");

        client
            .respond(&id, &json!({ "decision": "accept" }))
            .unwrap();
        let result = asking.await.unwrap().unwrap();
        assert_eq!(result["answered"]["decision"], "accept");
        client.shutdown();
    }

    #[tokio::test]
    async fn dead_process_is_rebuilt_on_next_request() {
        let Some(client) = fake_client() else { return };
        let first = client.request("pid", json!({}), T).await.unwrap()["pid"]
            .as_u64()
            .unwrap();

        // Tiến trình tự thoát: request đang chờ phải nhận lỗi, không treo
        let err = client.request("die", json!({}), T).await.unwrap_err();
        assert!(err.contains("đã thoát") || err.contains("đã dừng"), "{err}");

        // Chờ luồng đọc/chờ đánh dấu tiến trình đã chết
        let deadline = std::time::Instant::now() + T;
        while !client.current_is_dead() && std::time::Instant::now() < deadline {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(
            client.current_is_dead(),
            "tiến trình chết phải được đánh dấu"
        );

        // Request kế tiếp tự dựng lại tiến trình mới và bắt tay lại
        let second = client.request("pid", json!({}), T).await.unwrap()["pid"]
            .as_u64()
            .unwrap();
        assert_ne!(first, second, "phải là tiến trình mới");
        client.shutdown();
    }

    #[tokio::test]
    async fn missing_binary_is_reported_not_panicked() {
        let client = CodexClient::with_command("muop-agent-khong-ton-tai-xyz", &["app-server"]);
        let err = client.request("echo", json!({}), T).await.unwrap_err();
        assert!(err.contains("Không chạy được"), "{err}");
    }

    #[test]
    fn client_for_none_and_main_aliases_return_shared_handle() {
        let s = shared();
        assert_eq!(s.account(), None);
        assert!(Arc::ptr_eq(&s.inner, &client_for(None).inner));
        assert!(Arc::ptr_eq(&s.inner, &client_for(Some("")).inner));
        assert!(Arc::ptr_eq(&s.inner, &client_for(Some("  ")).inner));
        assert!(Arc::ptr_eq(&s.inner, &client_for(Some("main")).inner));
        assert!(Arc::ptr_eq(&s.inner, &client_for(Some("MAIN")).inner));

        let sb = client_for(Some("sb-0123456789ab"));
        assert_eq!(sb.account(), Some("sb-0123456789ab"));
        assert!(!Arc::ptr_eq(&s.inner, &sb.inner));
        assert!(Arc::ptr_eq(
            &sb.inner,
            &client_for(Some("sb-0123456789ab")).inner
        ));
        // Gỡ entry test khỏi registry toàn cục mà không spawn tiến trình nào
        shutdown_account("sb-0123456789ab");
    }

    #[test]
    fn log_path_for_separates_accounts_and_rejects_invalid_ids() {
        let base = Path::new("/tmp/muop-codex-log-test");
        assert_eq!(
            log_path_in(base, None),
            Some(base.join("codex-app-server.log"))
        );
        assert_eq!(
            log_path_in(base, Some("main")),
            Some(base.join("codex-app-server.log"))
        );
        assert_eq!(
            log_path_in(base, Some("sb-0123456789ab")),
            Some(base.join("codex-app-server-sb-0123456789ab.log"))
        );
        assert_eq!(log_path_in(base, Some("../escape")), None);
        assert_eq!(log_path_in(base, Some("SB-UPPER")), None);
    }

    #[tokio::test]
    async fn registry_isolates_two_accounts_and_rebuilds_only_dead_account() {
        let Some(reg) = fake_registry() else { return };
        let main = reg.client_for(None);
        let a = reg.client_for(Some("sb-aaaaaaaaaaaa"));
        let b = reg.client_for(Some("sb-bbbbbbbbbbbb"));

        assert_eq!(main.account(), None);
        assert_eq!(a.account(), Some("sb-aaaaaaaaaaaa"));
        assert_eq!(b.account(), Some("sb-bbbbbbbbbbbb"));

        let pid_main = main.request("pid", json!({}), T).await.unwrap()["pid"]
            .as_u64()
            .unwrap();
        let pid_a1 = a.request("pid", json!({}), T).await.unwrap()["pid"]
            .as_u64()
            .unwrap();
        let pid_b1 = b.request("pid", json!({}), T).await.unwrap()["pid"]
            .as_u64()
            .unwrap();
        assert_ne!(
            pid_a1, pid_b1,
            "hai tài khoản sandbox phải có hai pid khác nhau"
        );
        assert_ne!(pid_main, pid_a1);
        assert_ne!(pid_main, pid_b1);
        assert!(reg.is_account_running(None));
        assert!(reg.is_account_running(Some("sb-aaaaaaaaaaaa")));
        assert!(reg.is_account_running(Some("sb-bbbbbbbbbbbb")));

        // Giết riêng tài khoản A: chỉ A bị dựng lại, Main và B giữ nguyên PID
        let _ = a.request("die", json!({}), T).await.unwrap_err();
        let deadline = std::time::Instant::now() + T;
        while !a.current_is_dead() && std::time::Instant::now() < deadline {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(a.current_is_dead());

        let pid_a2 = a.request("pid", json!({}), T).await.unwrap()["pid"]
            .as_u64()
            .unwrap();
        let pid_b2 = b.request("pid", json!({}), T).await.unwrap()["pid"]
            .as_u64()
            .unwrap();
        let pid_main2 = main.request("pid", json!({}), T).await.unwrap()["pid"]
            .as_u64()
            .unwrap();

        assert_ne!(
            pid_a1, pid_a2,
            "tài khoản chết phải được dựng lại tiến trình mới"
        );
        assert_eq!(pid_b1, pid_b2, "tài khoản còn lại không được bị ảnh hưởng");
        assert_eq!(pid_main, pid_main2, "Main không được bị ảnh hưởng");

        reg.shutdown_account("sb-aaaaaaaaaaaa");
        reg.shutdown_account("sb-bbbbbbbbbbbb");
        main.shutdown();
    }

    #[tokio::test]
    async fn shutdown_account_ignores_main_leaves_shared_alive_and_escalates_sigkill() {
        let Some(reg) = fake_registry() else { return };
        let main = reg.client_for(None);
        let stubborn = reg.client_for(Some("sb-cccccccccccc"));

        let pid_main = main.request("pid", json!({}), T).await.unwrap()["pid"]
            .as_u64()
            .unwrap();
        // Tài khoản sandbox bỏ qua SIGTERM → buộc shutdown_account phải leo thang SIGKILL
        let info = stubborn.request("ignore_term", json!({}), T).await.unwrap();
        let stubborn_pid = info["pid"].as_u64().unwrap() as libc::pid_t;
        assert!(process::pgid_alive(stubborn_pid));

        // Gọi shutdown_account với "main" hoặc "" không bao giờ được tắt Main
        reg.shutdown_account("main");
        reg.shutdown_account("");
        assert_eq!(
            main.request("pid", json!({}), T).await.unwrap()["pid"]
                .as_u64()
                .unwrap(),
            pid_main
        );

        // Tắt tài khoản sandbox: phải leo thang SIGKILL và dọn sạch nhóm tiến trình
        let escalated =
            reg.shutdown_account_with_grace("sb-cccccccccccc", Duration::from_millis(150));
        assert!(
            escalated,
            "tiến trình bỏ qua SIGTERM phải được leo thang SIGKILL"
        );
        assert!(
            !process::pgid_alive(stubborn_pid),
            "nhóm tiến trình phải chết hẳn sau SIGKILL"
        );
        assert!(!reg.is_account_running(Some("sb-cccccccccccc")));

        // Main vẫn sống và phục vụ bình thường cùng PID cũ
        assert_eq!(
            main.request("pid", json!({}), T).await.unwrap()["pid"]
                .as_u64()
                .unwrap(),
            pid_main
        );
        main.shutdown();
    }

    #[tokio::test]
    async fn events_are_tagged_with_account_and_main_does_not_receive_sandbox_events() {
        let Some(reg) = fake_registry() else { return };
        let main = reg.client_for(None);
        let a = reg.client_for(Some("sb-aaaaaaaaaaaa"));
        let b = reg.client_for(Some("sb-bbbbbbbbbbbb"));

        let mut main_rx = main.subscribe();
        let mut a_tagged_rx = a.subscribe_tagged();
        let mut all_rx = reg.subscribe_all();

        // Kích hoạt cả ba tiến trình
        a.request(
            "emit",
            json!({ "method": "account/updated", "params": { "src": "a" } }),
            T,
        )
        .await
        .unwrap();
        b.request(
            "emit",
            json!({ "method": "account/updated", "params": { "src": "b" } }),
            T,
        )
        .await
        .unwrap();
        main.request(
            "emit",
            json!({ "method": "account/updated", "params": { "src": "main" } }),
            T,
        )
        .await
        .unwrap();

        // Người nghe Main (subscribe cũ) CHỈ thấy sự kiện của Main, không thấy của A hay B
        let first_main = tokio::time::timeout(T, main_rx.recv())
            .await
            .unwrap()
            .unwrap();
        match first_main {
            CodexEvent::Notification { method, params } => {
                assert_eq!(method, "account/updated");
                assert_eq!(params["src"], "main");
            }
            other => panic!("chờ Notification của Main, được {other:?}"),
        }
        assert!(
            main_rx.try_recv().is_err(),
            "người nghe Main không được nhận sự kiện của sandbox"
        );

        // Người nghe gắn tài khoản trên client A chỉ thấy sự kiện có account = Some("sb-a...")
        let a_ev = tokio::time::timeout(T, a_tagged_rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(a_ev.account(), Some("sb-aaaaaaaaaaaa"));
        assert!(a_ev.matches_account(Some("sb-aaaaaaaaaaaa")));
        match a_ev.event {
            CodexEvent::Notification { params, .. } => assert_eq!(params["src"], "a"),
            other => panic!("chờ Notification của A, được {other:?}"),
        }

        // Kênh tổng subscribe_all nhận đủ cả ba sự kiện, mỗi sự kiện gắn đúng tài khoản nguồn
        let mut seen = Vec::new();
        for _ in 0..3 {
            let ev = tokio::time::timeout(T, all_rx.recv())
                .await
                .unwrap()
                .unwrap();
            let src = match &ev.event {
                CodexEvent::Notification { params, .. } => {
                    params["src"].as_str().unwrap_or_default().to_string()
                }
                _ => String::new(),
            };
            seen.push((ev.account, src));
        }
        assert!(seen.contains(&(Some("sb-aaaaaaaaaaaa".into()), "a".into())));
        assert!(seen.contains(&(Some("sb-bbbbbbbbbbbb".into()), "b".into())));
        assert!(seen.contains(&(None, "main".into())));

        reg.shutdown_account("sb-aaaaaaaaaaaa");
        reg.shutdown_account("sb-bbbbbbbbbbbb");
        main.shutdown();
    }

    #[test]
    fn sandbox_policy_for_covers_ask_and_full_across_main_and_sandbox() {
        // Main + Ask: giữ nguyên hành vi cũ
        let main_ask = sandbox_policy_for(None, CodexPermissionMode::Ask);
        assert_eq!(
            main_ask.thread_params,
            json!({
                "approvalPolicy": "on-request",
                "sandbox": "workspace-write",
            })
        );
        assert_eq!(
            main_ask.turn_params,
            json!({
                "approvalPolicy": "on-request",
                "sandboxPolicy": { "type": "workspaceWrite", "networkAccess": false },
            })
        );
        assert_eq!(
            sandbox_policy_for(Some("main"), CodexPermissionMode::Ask),
            main_ask
        );
        assert_eq!(
            sandbox_policy_for(Some(""), CodexPermissionMode::Ask),
            main_ask
        );

        // Main + Full: giữ nguyên hành vi cũ
        let main_full = sandbox_policy_for(None, CodexPermissionMode::Full);
        assert_eq!(
            main_full.thread_params,
            json!({
                "approvalPolicy": "never",
                "sandbox": "danger-full-access",
            })
        );
        assert_eq!(
            main_full.turn_params,
            json!({
                "approvalPolicy": "never",
                "sandboxPolicy": { "type": "dangerFullAccess" },
            })
        );

        // Sandbox + Ask: tắt sandbox lồng (danger-full-access + externalSandbox), giữ hỏi quyền + user reviewer
        let sb_ask = sandbox_policy_for(Some("sb-0123456789ab"), CodexPermissionMode::Ask);
        assert_eq!(
            sb_ask.thread_params,
            json!({
                "approvalPolicy": "on-request",
                "approvalsReviewer": "user",
                "sandbox": "danger-full-access",
            })
        );
        assert_eq!(
            sb_ask.turn_params,
            json!({
                "approvalPolicy": "on-request",
                "approvalsReviewer": "user",
                "sandboxPolicy": { "type": "externalSandbox", "networkAccess": "enabled" },
            })
        );

        // Sandbox + Full: approvalPolicy never như Main, sandboxPolicy externalSandbox
        let sb_full = sandbox_policy_for(Some("sb-0123456789ab"), CodexPermissionMode::Full);
        assert_eq!(
            sb_full.thread_params,
            json!({
                "approvalPolicy": "never",
                "sandbox": "danger-full-access",
            })
        );
        assert_eq!(
            sb_full.turn_params,
            json!({
                "approvalPolicy": "never",
                "sandboxPolicy": { "type": "externalSandbox", "networkAccess": "enabled" },
            })
        );
        assert!(sb_full.thread_params.get("approvalsReviewer").is_none());
        assert!(sb_full.turn_params.get("approvalsReviewer").is_none());

        assert_eq!(
            CodexPermissionMode::from_full_access(false),
            CodexPermissionMode::Ask
        );
        assert_eq!(
            CodexPermissionMode::from_full_access(true),
            CodexPermissionMode::Full
        );
        assert_eq!(
            CodexPermissionMode::from_str_lossy("full"),
            CodexPermissionMode::Full
        );
        assert_eq!(
            CodexPermissionMode::from_str_lossy("ask"),
            CodexPermissionMode::Ask
        );
    }

    /// Kiểm chứng kịch bản spike S2 §6.2: trong `bwrap` (`die_with_parent=false`) có tiến trình cháu
    /// gọi `setsid()`. `SIGTERM` đơn lẻ sẽ để sót `inner bwrap` + cháu; `Session::kill_with_grace`
    /// phải leo thang `SIGKILL` qua `killpg` và dọn sạch không còn tiến trình nào trong nhóm.
    #[cfg(target_os = "linux")]
    #[test]
    fn integration_bwrap_setsid_grandchild_is_cleaned_up_by_sigkill_escalation() {
        if cli_sandbox::bwrap_bin().is_err() || fake_command().is_none() {
            eprintln!("bỏ qua test bwrap setsid: thiếu bwrap hoặc python3");
            return;
        }
        let base = std::env::temp_dir().join(format!(
            "muop-codex-bwrap-kill-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        let host_home = paths::home_dir();
        let profile =
            cli_sandbox::profile_with_base_dir(CliKind::Codex, "sb-999999999999", &base, host_home)
                .unwrap();
        profile.ensure_dirs().unwrap();
        let spec = cli_sandbox::spec_for_codex_app_server(&profile, Vec::new());

        // Cháu gọi os.setsid() TRƯỚC khi báo ready để chắc chắn cháu đã tách pgid trước lúc killpg(SIGTERM).
        let py = r#"import json, os, time
if os.fork() == 0:
    os.setsid()
    print(json.dumps({"method": "ready", "params": {}}), flush=True)
    time.sleep(60)
else:
    time.sleep(60)
"#;
        let cmd = cli_sandbox::wrap_cli_command_for_profile(
            CliKind::Codex,
            &profile,
            "/usr/bin/python3",
            ["-c", py],
            &spec,
            &[],
        )
        .expect("dựng lệnh bwrap");

        let (ev_tx, mut ev_rx) = broadcast::channel(16);
        let (tag_tx, _) = broadcast::channel(16);
        let session = Session::spawn_command(
            cmd,
            None,
            Some("sb-999999999999".into()),
            ev_tx,
            tag_tx,
            None,
        )
        .expect("spawn bwrap");
        let pgid = session.pid() as libc::pid_t;

        // Chờ tiến trình bên trong bwrap khởi tạo xong cháu setsid
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        let mut ready = false;
        while std::time::Instant::now() < deadline {
            if let Ok(CodexEvent::Notification { method, .. }) = ev_rx.try_recv() {
                if method == "ready" {
                    ready = true;
                    break;
                }
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(ready, "tiến trình bwrap thử nghiệm không báo ready");

        let escalated = session.kill_with_grace(Duration::from_millis(200));
        assert!(
            escalated,
            "inner bwrap có cháu setsid phải leo thang SIGKILL (S2 §6.2)"
        );
        assert!(
            !process::pgid_alive(pgid),
            "nhóm tiến trình bwrap không được còn sống sau SIGKILL"
        );
        let _ = std::fs::remove_dir_all(&base);
    }

    /// Gọi thật `codex app-server` trên máy này. Chạy bằng `cargo test codex -- --ignored --nocapture`.
    #[tokio::test]
    #[ignore = "cần codex đã cài và đăng nhập trên máy"]
    async fn real_codex_model_list_and_account_read() {
        let client = shared();
        let models = client.model_list().await.expect("model/list");
        println!("model/list: {models}");
        assert!(
            models.get("data").is_some(),
            "model/list phải có trường data"
        );

        let account = client.account_read().await.expect("account/read");
        println!("account/read: {account}");

        match client.rate_limits_read().await {
            Ok(v) => println!("account/rateLimits/read: {v}"),
            Err(e) => println!("account/rateLimits/read lỗi: {e}"),
        }
        client.shutdown();
    }

    /// Giết tiến trình app-server thật (SIGKILL) rồi kiểm tra request sau tự dựng lại.
    #[tokio::test]
    #[ignore = "cần codex đã cài và đăng nhập trên máy"]
    async fn real_codex_rebuilds_after_kill() {
        let client = CodexClient::with_launch(Launch::Codex, None, None, None);
        client.model_list().await.expect("model/list lần đầu");
        let pid = client.pid().expect("tiến trình đang chạy");

        // SAFETY: gửi SIGKILL tới đúng PID app-server do chính test vừa tạo.
        unsafe {
            libc::kill(pid as libc::pid_t, libc::SIGKILL);
        }
        let deadline = std::time::Instant::now() + Duration::from_secs(5);
        while !client.current_is_dead() && std::time::Instant::now() < deadline {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert!(client.current_is_dead(), "phải nhận ra tiến trình đã chết");

        client
            .model_list()
            .await
            .expect("request sau khi chết phải tự dựng lại tiến trình");
        let new_pid = client.pid().expect("tiến trình mới");
        println!("pid cũ {pid}, pid mới {new_pid}");
        assert_ne!(pid, new_pid);
        client.shutdown();
    }
}
