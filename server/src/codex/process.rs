//! Một tiến trình `codex app-server` đang chạy và kênh JSONL trên stdin/stdout của nó.
//!
//! - stdin: ghi request, notification và phản hồi server-request (có khóa, mỗi dòng một JSON).
//! - stdout: đọc trên luồng riêng. Response được ghép với request theo id; notification và server-request
//!   đẩy vào kênh sự kiện chung (`broadcast`) để mọi người nghe đều thấy.
//! - stderr: ghi vào file log (không pipe, để tiến trình không bị nghẽn khi không ai đọc).
//!
//! stdout phải là pipe vì đây là kênh JSON-RPC. Khi server thoát, pipe đóng và app-server thoát theo.
//! Tiến trình chạy trong nhóm riêng (`process_group(0)`) để dừng cả cây tiến trình con khi cần.

use super::rpc::{self, CodexEvent, Incoming, RpcError};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::ffi::OsStr;
use std::fs::OpenOptions;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{ChildStdin, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread;
use std::time::Duration;
use tokio::sync::{broadcast, oneshot};

type PendingMap = HashMap<String, oneshot::Sender<Result<Value, RpcError>>>;

/// Khóa mutex không bao giờ làm hỏng luồng: nếu một luồng từng panic khi giữ khóa thì vẫn dùng dữ liệu hiện có.
fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

pub(super) struct Session {
    pid: u32,
    /// `None` sau khi tiến trình đã chết (đồng bộ với cờ `dead`)
    stdin: Mutex<Option<ChildStdin>>,
    pending: Arc<Mutex<PendingMap>>,
    dead: Arc<AtomicBool>,
    next_id: AtomicU64,
}

impl Session {
    /// Chạy `program args...` làm app-server. `log` nhận stderr (không có thì bỏ).
    /// Sự kiện từ stdout được gửi vào `events`.
    pub(super) fn spawn(
        program: &OsStr,
        args: &[String],
        log: Option<&Path>,
        events: broadcast::Sender<CodexEvent>,
    ) -> Result<Arc<Session>, String> {
        let stderr = match log.and_then(open_log) {
            Some(file) => Stdio::from(file),
            None => Stdio::null(),
        };
        let mut child = Command::new(program)
            .args(args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(stderr)
            // Nhóm tiến trình riêng: dừng app-server kéo theo mọi tiến trình con (lệnh shell, git...)
            .process_group(0)
            .spawn()
            .map_err(|e| format!("Không chạy được codex app-server: {e}"))?;

        let pid = child.id();
        let stdin = child
            .stdin
            .take()
            .ok_or("không ghi được stdin của codex app-server")?;
        let stdout = child
            .stdout
            .take()
            .ok_or("không đọc được stdout của codex app-server")?;

        let pending: Arc<Mutex<PendingMap>> = Arc::new(Mutex::new(HashMap::new()));
        let dead = Arc::new(AtomicBool::new(false));

        // Luồng đọc stdout: đến hết dòng (tiến trình thoát) thì đánh dấu chết
        {
            let pending = pending.clone();
            let dead = dead.clone();
            thread::Builder::new()
                .name("codex-app-server-stdout".into())
                .spawn(move || {
                    for line in BufReader::new(stdout).lines() {
                        let Ok(line) = line else { break };
                        match rpc::parse_line(&line) {
                            Some(Incoming::Response { key, result }) => {
                                let waiter = lock(&pending).remove(&key);
                                if let Some(tx) = waiter {
                                    let _ = tx.send(result);
                                }
                            }
                            Some(Incoming::Event(event)) => {
                                // Không có người nghe thì bỏ qua
                                let _ = events.send(event);
                            }
                            None => {}
                        }
                    }
                    dead.store(true, Ordering::SeqCst);
                    // Đóng các request đang chờ: người gọi nhận lỗi ngay thay vì chờ hết thời gian
                    lock(&pending).clear();
                })
                .map_err(|e| format!("Không tạo được luồng đọc codex app-server: {e}"))?;
        }

        // Luồng chờ: giữ `Child` để thu hồi tiến trình khi nó thoát (không để zombie)
        {
            let pending = pending.clone();
            let dead = dead.clone();
            thread::Builder::new()
                .name("codex-app-server-wait".into())
                .spawn(move || {
                    let _ = child.wait();
                    dead.store(true, Ordering::SeqCst);
                    lock(&pending).clear();
                })
                .map_err(|e| format!("Không tạo được luồng chờ codex app-server: {e}"))?;
        }

        Ok(Arc::new(Session {
            pid,
            stdin: Mutex::new(Some(stdin)),
            pending,
            dead,
            next_id: AtomicU64::new(0),
        }))
    }

    pub(super) fn pid(&self) -> u32 {
        self.pid
    }

    pub(super) fn is_dead(&self) -> bool {
        self.dead.load(Ordering::SeqCst)
    }

    /// Gửi request và chờ response cùng id. Hết `timeout` thì bỏ chờ (tiến trình không bị dừng).
    pub(super) async fn call(
        &self,
        method: &str,
        params: Value,
        timeout: Duration,
    ) -> Result<Value, String> {
        let id = self.next_id.fetch_add(1, Ordering::SeqCst) + 1;
        let key = rpc::id_key(&json!(id));
        let (tx, rx) = oneshot::channel();
        // Đăng ký trước khi ghi, để response đến nhanh không bị lỡ
        lock(&self.pending).insert(key.clone(), tx);
        if let Err(e) = self.write_line(&rpc::request_line(id, method, &params)) {
            lock(&self.pending).remove(&key);
            return Err(e);
        }
        match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(Ok(value))) => Ok(value),
            Ok(Ok(Err(e))) => Err(format!("{method}: {e}")),
            Ok(Err(_)) => Err(format!(
                "codex app-server đã thoát trước khi trả lời {method}"
            )),
            Err(_) => {
                lock(&self.pending).remove(&key);
                Err(format!(
                    "codex app-server không trả lời {method} trong {} giây",
                    timeout.as_secs()
                ))
            }
        }
    }

    /// Gửi notification (không chờ phản hồi), ví dụ `initialized`
    pub(super) fn notify(&self, method: &str) -> Result<(), String> {
        self.write_line(&rpc::notification_line(method))
    }

    /// Trả lời một server-request. `id` phải là đúng giá trị server đã gửi.
    pub(super) fn respond(&self, id: &Value, result: &Value) -> Result<(), String> {
        self.write_line(&rpc::response_line(id, result))
    }

    /// Dừng cả nhóm tiến trình (SIGTERM). Dùng khi tắt server.
    pub(super) fn kill(&self) {
        let Ok(pgid) = libc::pid_t::try_from(self.pid) else {
            return;
        };
        // SAFETY: killpg chỉ gửi tín hiệu tới nhóm tiến trình do chính server tạo (process_group(0) nên pgid = pid).
        unsafe {
            libc::killpg(pgid, libc::SIGTERM);
        }
    }

    fn write_line(&self, line: &str) -> Result<(), String> {
        if self.is_dead() {
            return Err("codex app-server đã dừng".into());
        }
        let mut guard = lock(&self.stdin);
        let Some(stdin) = guard.as_mut() else {
            return Err("codex app-server đã dừng".into());
        };
        let result = stdin
            .write_all(format!("{line}\n").as_bytes())
            .and_then(|_| stdin.flush());
        if let Err(e) = result {
            // Ghi lỗi nghĩa là pipe đã đóng: coi như tiến trình đã chết để lần sau dựng lại
            *guard = None;
            self.dead.store(true, Ordering::SeqCst);
            return Err(format!("Không gửi được yêu cầu tới codex app-server: {e}"));
        }
        Ok(())
    }
}

/// Mở (hoặc tạo) file log stderr của app-server. Lỗi thì trả `None`: không để log chặn việc chạy.
fn open_log(path: &Path) -> Option<std::fs::File> {
    if let Some(parent) = path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    OpenOptions::new().create(true).append(true).open(path).ok()
}
