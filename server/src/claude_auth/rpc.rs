//! Đăng nhập Claude Code CLI qua kênh điều khiển (control protocol), giống extension Claude Code.
//!
//! Luồng: `initialize` → `claude_authenticate {loginWithClaudeAi: true}` trả `manualUrl` (link OAuth) → người dùng
//! mở link và dán mã dạng `code#state` → `claude_oauth_callback {authorizationCode, state}`.
//! Song song, `claude_oauth_wait_for_completion` chờ đến khi CLI đăng nhập xong. Không đọc màn hình TUI.
//! Lỗi khi bắt đầu thì `login.rs` (terminal PTY cũ) vẫn là đường dự phòng.

use super::{login, publish};
use crate::infra::paths;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Write};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex, MutexGuard};
use std::thread;
use std::time::Duration;

/// Thời gian chờ mỗi yêu cầu ngắn (khởi tạo, lấy link, gửi mã)
const REQUEST_TIMEOUT: Duration = Duration::from_secs(60);
/// Thời gian tối đa chờ người dùng hoàn tất đăng nhập
const LOGIN_TTL: Duration = Duration::from_secs(20 * 60);

static NEXT_ID: AtomicU64 = AtomicU64::new(1);

/// Kênh điều khiển của một phiên đăng nhập: stdin để ghi yêu cầu, bảng chờ trả lời theo request_id
struct Shared {
    stdin: Mutex<Option<ChildStdin>>,
    pending: Mutex<HashMap<String, mpsc::Sender<Result<Value, String>>>>,
}

/// Phiên đăng nhập đang chờ
struct Active {
    id: u64,
    shared: Arc<Shared>,
    child: Child,
    url: String,
}

static ACTIVE: Mutex<Option<Active>> = Mutex::new(None);

fn active_lock() -> MutexGuard<'static, Option<Active>> {
    ACTIVE.lock().unwrap_or_else(|e| e.into_inner())
}

/// Có phiên đăng nhập qua kênh điều khiển đang chờ không
pub(super) fn active() -> bool {
    active_lock().is_some()
}

/// Link đăng nhập của phiên đang chờ
pub(super) fn url() -> Option<String> {
    active_lock()
        .as_ref()
        .map(|a| a.url.clone())
        .filter(|u| !u.is_empty())
}

impl Shared {
    /// Gửi một `control_request` và chờ `control_response` cùng `request_id`
    fn request(&self, subtype: &str, fields: Value, timeout: Duration) -> Result<Value, String> {
        let id = format!("claude-login-{}", NEXT_ID.fetch_add(1, Ordering::SeqCst));
        let mut request = json!({ "subtype": subtype });
        if let (Some(obj), Some(extra)) = (request.as_object_mut(), fields.as_object()) {
            for (k, v) in extra {
                obj.insert(k.clone(), v.clone());
            }
        }
        let line = json!({
            "type": "control_request",
            "request_id": id,
            "request": request,
        })
        .to_string();
        let (tx, rx) = mpsc::channel();
        if let Ok(mut pending) = self.pending.lock() {
            pending.insert(id.clone(), tx);
        }
        let written = match self.stdin.lock() {
            Ok(mut guard) => match guard.as_mut() {
                Some(pipe) => pipe
                    .write_all(format!("{line}\n").as_bytes())
                    .and_then(|_| pipe.flush())
                    .map_err(|e| format!("Không gửi được yêu cầu tới Claude CLI: {e}")),
                None => Err("Phiên đăng nhập Claude đã đóng".to_string()),
            },
            Err(_) => Err("Không khóa được kênh Claude CLI".to_string()),
        };
        if let Err(e) = written {
            self.forget(&id);
            return Err(e);
        }
        match rx.recv_timeout(timeout) {
            Ok(result) => result,
            Err(_) => {
                self.forget(&id);
                Err("Claude CLI không trả lời kịp".to_string())
            }
        }
    }

    fn forget(&self, id: &str) {
        if let Ok(mut pending) = self.pending.lock() {
            pending.remove(id);
        }
    }

    /// Đóng stdin để CLI thoát khi không cần nữa
    fn close_stdin(&self) {
        if let Ok(mut guard) = self.stdin.lock() {
            guard.take();
        }
    }
}

/// Đọc stdout của CLI: chuyển mỗi `control_response` tới người đang chờ. Hết luồng thì báo lỗi cho mọi yêu cầu chờ.
fn read_loop(shared: Arc<Shared>, stdout: ChildStdout) {
    for line in BufReader::new(stdout).lines().map_while(Result::ok) {
        let Ok(v) = serde_json::from_str::<Value>(line.trim()) else {
            continue;
        };
        if v.get("type").and_then(Value::as_str) != Some("control_response") {
            continue;
        }
        let Some(resp) = v.get("response") else {
            continue;
        };
        let Some(id) = resp.get("request_id").and_then(Value::as_str) else {
            continue;
        };
        let result = if resp.get("subtype").and_then(Value::as_str) == Some("success") {
            Ok(resp.get("response").cloned().unwrap_or(Value::Null))
        } else {
            Err(resp
                .get("error")
                .and_then(Value::as_str)
                .unwrap_or("lỗi không rõ")
                .to_string())
        };
        let tx = shared.pending.lock().ok().and_then(|mut p| p.remove(id));
        if let Some(tx) = tx {
            let _ = tx.send(result);
        }
    }
    if let Ok(mut pending) = shared.pending.lock() {
        for (_, tx) in pending.drain() {
            let _ = tx.send(Err("Claude CLI đã thoát".to_string()));
        }
    }
}

/// Bắt đầu đăng nhập và trả về link OAuth. Nếu đang có phiên thì trả lại link của phiên đó.
pub(super) fn start() -> Result<String, String> {
    if let Some(url) = url() {
        return Ok(url);
    }
    let bin = crate::claude::code::claude_bin()?;
    let mut child = Command::new(&bin)
        .args([
            "--input-format",
            "stream-json",
            "--output-format",
            "stream-json",
            "--verbose",
            "--no-session-persistence",
        ])
        // Thư mục dữ liệu của server, không phải project
        .current_dir(paths::app_data_dir())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("Không chạy được Claude Code CLI: {e}"))?;
    let (Some(stdin), Some(stdout)) = (child.stdin.take(), child.stdout.take()) else {
        let _ = child.kill();
        return Err("Không mở được kênh điều khiển của Claude CLI".to_string());
    };
    let shared = Arc::new(Shared {
        stdin: Mutex::new(Some(stdin)),
        pending: Mutex::new(HashMap::new()),
    });
    {
        let reader = Arc::clone(&shared);
        thread::spawn(move || read_loop(reader, stdout));
    }
    let auth = shared
        .request("initialize", json!({}), REQUEST_TIMEOUT)
        .and_then(|_| {
            shared.request(
                "claude_authenticate",
                json!({ "loginWithClaudeAi": true }),
                REQUEST_TIMEOUT,
            )
        });
    let auth = match auth {
        Ok(v) => v,
        Err(e) => {
            let _ = child.kill();
            let _ = child.wait();
            return Err(e);
        }
    };
    let url = ["manualUrl", "automaticUrl"]
        .iter()
        .find_map(|k| {
            auth.get(*k)
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
        })
        .map(str::to_string);
    let Some(url) = url else {
        let _ = child.kill();
        let _ = child.wait();
        return Err("Claude CLI không trả link đăng nhập".to_string());
    };
    let id = NEXT_ID.fetch_add(1, Ordering::SeqCst);
    *active_lock() = Some(Active {
        id,
        shared: Arc::clone(&shared),
        child,
        url: url.clone(),
    });
    thread::spawn(move || wait_completion(id, shared));
    Ok(url)
}

/// Chờ CLI báo đăng nhập xong (hoặc hết giờ / bị hủy), rồi cập nhật trạng thái
fn wait_completion(id: u64, shared: Arc<Shared>) {
    let result = shared.request("claude_oauth_wait_for_completion", json!({}), LOGIN_TTL);
    let taken = {
        let mut slot = active_lock();
        if slot.as_ref().is_some_and(|a| a.id == id) {
            slot.take()
        } else {
            None
        }
    };
    // Đã bị hủy hoặc đã thay bằng phiên khác: không cập nhật gì
    let Some(mut active) = taken else {
        return;
    };
    shared.close_stdin();
    let _ = active.child.kill();
    let _ = active.child.wait();
    match result {
        Ok(_) => {
            let info = login::cli_auth_status().unwrap_or_default();
            if info.logged_in {
                // Đăng nhập xong: lấy danh sách model từ API và lưu vào DB để UI dùng sau này
                crate::claude::code::save_claude_model_ids_from_api();
                publish(
                    "logged_in",
                    true,
                    &info.email,
                    &info.subscription_type,
                    "",
                    "",
                );
            } else {
                publish(
                    "failed",
                    false,
                    "",
                    "",
                    "",
                    "Chưa đăng nhập được. Hãy bấm đăng nhập để lấy link mới.",
                );
            }
        }
        Err(e) => publish(
            "failed",
            false,
            "",
            "",
            "",
            &format!("{e} Hãy bấm đăng nhập để lấy link mới."),
        ),
    }
}

/// Gửi mã xác thực người dùng dán vào (dạng `code#state`, hoặc chỉ `code`)
pub(super) fn submit(raw: &str) -> Result<(), String> {
    let raw = raw.trim();
    if raw.is_empty() {
        return Err("Thiếu mã xác thực.".to_string());
    }
    let (code, state) = raw.split_once('#').unwrap_or((raw, ""));
    let (shared, url) = {
        let slot = active_lock();
        let active = slot
            .as_ref()
            .ok_or("Chưa có phiên đăng nhập đang chờ. Hãy bấm đăng nhập để lấy link mới.")?;
        (Arc::clone(&active.shared), active.url.clone())
    };
    shared.request(
        "claude_oauth_callback",
        json!({ "authorizationCode": code, "state": state }),
        REQUEST_TIMEOUT,
    )?;
    publish("verifying", false, "", "", &url, "");
    Ok(())
}

/// Hủy phiên đăng nhập đang chờ: đóng CLI. Không có thì không làm gì.
pub(super) fn cancel() {
    let taken = active_lock().take();
    if let Some(mut active) = taken {
        active.shared.close_stdin();
        let _ = active.child.kill();
        let _ = active.child.wait();
        publish("cancelled", false, "", "", "", "");
    }
}
