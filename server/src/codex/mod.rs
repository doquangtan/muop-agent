//! Client cho `codex app-server` (provider codex-cli).
//!
//! Giao thức giống extension OpenAI Codex: spawn `codex app-server`, gửi `initialize` (clientInfo +
//! capabilities) rồi notification `initialized`, sau đó gọi các method JSON-RPC như `thread/start`,
//! `turn/start`, `model/list`, `account/read`. Một tiến trình app-server dùng chung cho mọi thread.
//!
//! - Tiến trình được tạo khi có request đầu tiên, và dựng lại ở request sau nếu nó đã chết.
//! - Sự kiện (notification, server-request) đi qua [`CodexClient::subscribe`].
//! - Không có timeout nào kill tiến trình. Timeout chỉ áp cho một request RPC: hết giờ thì bỏ chờ.
//!
//! Schema tham chiếu sinh bằng `codex app-server generate-json-schema --out <thư mục>`.
//!
//! Module này chưa được gọi từ phần chat (đó là bước sau), nên các mục công khai chưa có chỗ dùng trong server.

#![allow(dead_code)]

mod process;
mod rpc;

pub use rpc::CodexEvent;

use crate::infra::paths;
use crate::infra::tools;
use process::Session;
use serde_json::{json, Value};
use std::ffi::OsString;
use std::path::PathBuf;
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

/// Cách khởi chạy app-server: `codex app-server`, hoặc một lệnh khác khi test.
enum Launch {
    Codex,
    #[cfg(test)]
    Command {
        program: OsString,
        args: Vec<String>,
    },
}

struct Inner {
    launch: Launch,
    log: Option<PathBuf>,
    /// Chỉ một luồng được dựng tiến trình tại một thời điểm
    gate: AsyncMutex<()>,
    /// Tiến trình hiện tại (có thể đã chết; `live()` mới là bản dùng được)
    current: Mutex<Option<Arc<Session>>>,
    events: broadcast::Sender<CodexEvent>,
}

/// Handle dùng chung tới app-server. Sao chép rẻ (Arc bên trong).
#[derive(Clone)]
pub struct CodexClient {
    inner: Arc<Inner>,
}

static SHARED: OnceLock<CodexClient> = OnceLock::new();

/// Client dùng chung cho cả server: một tiến trình app-server cho toàn bộ process.
pub fn shared() -> CodexClient {
    SHARED
        .get_or_init(|| CodexClient::with_launch(Launch::Codex, Some(log_path())))
        .clone()
}

fn log_path() -> PathBuf {
    paths::app_data_dir().join(LOG_FILE)
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

impl CodexClient {
    fn with_launch(launch: Launch, log: Option<PathBuf>) -> Self {
        let (events, _) = broadcast::channel(EVENT_CAPACITY);
        Self {
            inner: Arc::new(Inner {
                launch,
                log,
                gate: AsyncMutex::new(()),
                current: Mutex::new(None),
                events,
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
        )
    }

    /// Nhận sự kiện từ app-server: notification và server-request (cần `respond` để trả lời).
    pub fn subscribe(&self) -> broadcast::Receiver<CodexEvent> {
        self.inner.events.subscribe()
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

    /// Dừng tiến trình app-server hiện tại (khi tắt server)
    pub fn shutdown(&self) {
        if let Some(session) = lock(&self.inner.current).take() {
            session.kill();
        }
    }

    /// Tiến trình đang dùng được, hoặc `None` nếu chưa có / đã chết
    fn live(&self) -> Option<Arc<Session>> {
        lock(&self.inner.current)
            .as_ref()
            .filter(|s| !s.is_dead())
            .cloned()
    }

    /// Tiến trình đang sống; nếu chưa có hoặc đã chết thì dựng lại và bắt tay `initialize`.
    async fn session(&self) -> Result<Arc<Session>, String> {
        if let Some(session) = self.live() {
            return Ok(session);
        }
        let _gate = self.inner.gate.lock().await;
        // Luồng khác có thể vừa dựng xong khi mình chờ khóa
        if let Some(session) = self.live() {
            return Ok(session);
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
            session.kill();
            return Err(format!("Không bắt tay được với codex app-server: {e}"));
        }
        *lock(&self.inner.current) = Some(session.clone());
        Ok(session)
    }

    fn spawn(&self) -> Result<Arc<Session>, String> {
        let (program, args): (OsString, Vec<String>) = match &self.inner.launch {
            Launch::Codex => (OsString::from(bin()?), vec![APP_SERVER_ARG.to_string()]),
            #[cfg(test)]
            Launch::Command { program, args } => (program.clone(), args.clone()),
        };
        Session::spawn(
            &program,
            &args,
            self.inner.log.as_deref(),
            self.inner.events.clone(),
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
import json, os, sys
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
    }

    #[tokio::test]
    async fn error_response_is_returned_as_err() {
        let Some(client) = fake_client() else { return };
        let err = client.request("nope", json!({}), T).await.unwrap_err();
        assert!(err.contains("không có method này"), "{err}");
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
        let client = CodexClient::with_launch(Launch::Codex, None);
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
