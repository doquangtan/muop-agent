//! Một tiến trình `codex app-server` đang chạy và kênh JSONL trên stdin/stdout của nó.
//!
//! - stdin: ghi request, notification và phản hồi server-request (có khóa, mỗi dòng một JSON).
//! - stdout: đọc trên luồng riêng. Response được ghép với request theo id; notification và server-request
//!   đẩy vào kênh sự kiện chung (`broadcast`) để mọi người nghe đều thấy.
//! - stderr: ghi vào file log (không pipe, để tiến trình không bị nghẽn khi không ai đọc).
//!
//! stdout phải là pipe vì đây là kênh JSON-RPC. Khi server thoát, pipe đóng và app-server thoát theo.
//! Tiến trình chạy trong nhóm riêng (`process_group(0)`) để dừng cả cây tiến trình con khi cần.

use super::rpc::{self, CodexAccountEvent, CodexEvent, Incoming, RpcError};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::fs::OpenOptions;
use std::io::{BufRead, BufReader, Write};
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{ChildStdin, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread;
use std::time::{Duration, Instant};
use tokio::sync::{broadcast, oneshot};

/// Thời gian chờ sau `SIGTERM` trước khi leo thang `SIGKILL` qua `killpg`.
///
/// Theo spike S2 §6.2, `inner bwrap` (PID 1 của PID namespace) bỏ qua `SIGTERM` khi có cháu tách
/// session (`setsid`); leo thang `SIGKILL` giết `inner bwrap` để kernel dọn sạch cả cây trong namespace.
pub(super) const KILL_GRACE: Duration = Duration::from_millis(1500);
const KILL_POLL: Duration = Duration::from_millis(25);
const KILL_AFTER_SIGKILL_WAIT: Duration = Duration::from_millis(500);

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
    /// Nhóm tiến trình `pgid == pid` đã không còn thành viên nào (tránh gửi tín hiệu nhầm PID tái sử dụng)
    group_gone: Arc<AtomicBool>,
    next_id: AtomicU64,
}

impl Session {
    /// Chạy `cmd` đã dựng sẵn (trực tiếp hoặc bọc `bwrap`) làm app-server.
    /// `log` nhận stderr (không có thì bỏ). Sự kiện từ stdout được phát lên kênh riêng của client
    /// (`events` và `tagged_events`) và kênh tổng (`global_events`, nếu có) kèm `account`.
    pub(super) fn spawn_command(
        mut cmd: Command,
        log: Option<&Path>,
        account: Option<String>,
        events: broadcast::Sender<CodexEvent>,
        tagged_events: broadcast::Sender<CodexAccountEvent>,
        global_events: Option<broadcast::Sender<CodexAccountEvent>>,
    ) -> Result<Arc<Session>, String> {
        let stderr = match log.and_then(open_log) {
            Some(file) => Stdio::from(file),
            None => Stdio::null(),
        };
        let mut child = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(stderr)
            // Nhóm tiến trình riêng: dừng app-server kéo theo mọi tiến trình con (bwrap, lệnh shell, git...)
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
        let group_gone = Arc::new(AtomicBool::new(false));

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
                                let _ = events.send(event.clone());
                                let tagged = CodexAccountEvent::new(account.clone(), event);
                                let _ = tagged_events.send(tagged.clone());
                                if let Some(ref global) = global_events {
                                    let _ = global.send(tagged);
                                }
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
            let group_gone = group_gone.clone();
            thread::Builder::new()
                .name("codex-app-server-wait".into())
                .spawn(move || {
                    let _ = child.wait();
                    dead.store(true, Ordering::SeqCst);
                    lock(&pending).clear();
                    // Chỉ đánh dấu nhóm đã sạch nếu không còn thành viên nào (inner bwrap có thể vẫn sống sau khi outer thoát)
                    if let Ok(pgid) = libc::pid_t::try_from(pid) {
                        if !pgid_alive(pgid) {
                            group_gone.store(true, Ordering::SeqCst);
                        }
                    }
                })
                .map_err(|e| format!("Không tạo được luồng chờ codex app-server: {e}"))?;
        }

        Ok(Arc::new(Session {
            pid,
            stdin: Mutex::new(Some(stdin)),
            pending,
            dead,
            group_gone,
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

    /// Dừng cả nhóm tiến trình: gửi `SIGTERM`, chờ tối đa [`KILL_GRACE`] rồi leo thang `SIGKILL`
    /// qua `killpg` nếu nhóm còn sống. Dùng khi tắt server, xóa tài khoản hoặc tái tạo phiên.
    pub(super) fn kill(&self) {
        let _ = self.kill_with_grace(KILL_GRACE);
    }

    /// Giống [`Self::kill`] với khoảng chờ `grace` tùy chỉnh. Trả về `true` nếu đã phải leo thang `SIGKILL`.
    pub(super) fn kill_with_grace(&self, grace: Duration) -> bool {
        *lock(&self.stdin) = None;
        self.dead.store(true, Ordering::SeqCst);
        lock(&self.pending).clear();

        if self.group_gone.load(Ordering::SeqCst) {
            return false;
        }
        let Ok(pgid) = libc::pid_t::try_from(self.pid) else {
            return false;
        };
        if pgid <= 0 {
            return false;
        }
        if !pgid_alive(pgid) {
            self.group_gone.store(true, Ordering::SeqCst);
            return false;
        }

        // SAFETY: killpg chỉ gửi tín hiệu tới nhóm tiến trình do chính server tạo (process_group(0) nên pgid = pid).
        unsafe {
            libc::killpg(pgid, libc::SIGTERM);
        }
        let deadline = Instant::now() + grace;
        while Instant::now() < deadline {
            if !pgid_alive(pgid) {
                self.group_gone.store(true, Ordering::SeqCst);
                return false;
            }
            thread::sleep(KILL_POLL);
        }

        if !pgid_alive(pgid) {
            self.group_gone.store(true, Ordering::SeqCst);
            return false;
        }

        // SAFETY: pgid vẫn thuộc nhóm tiến trình do chính server tạo (Linux giữ pgid đến khi mọi thành viên thoát).
        unsafe {
            libc::killpg(pgid, libc::SIGKILL);
        }
        let after_kill = Instant::now() + KILL_AFTER_SIGKILL_WAIT;
        while Instant::now() < after_kill {
            if !pgid_alive(pgid) {
                self.group_gone.store(true, Ordering::SeqCst);
                break;
            }
            thread::sleep(KILL_POLL);
        }
        true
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

/// Kiểm tra xem nhóm tiến trình `pgid` còn ít nhất một tiến trình nào đang tồn tại hay không.
pub(super) fn pgid_alive(pgid: libc::pid_t) -> bool {
    if pgid <= 0 {
        return false;
    }
    // SAFETY: killpg với tín hiệu 0 chỉ kiểm tra tồn tại, không gửi tín hiệu.
    let rc = unsafe { libc::killpg(pgid, 0) };
    if rc == 0 {
        return true;
    }
    matches!(
        std::io::Error::last_os_error().raw_os_error(),
        Some(libc::EPERM)
    )
}

/// Mở (hoặc tạo) file log stderr của app-server. Lỗi thì trả `None`: không để log chặn việc chạy.
fn open_log(path: &Path) -> Option<std::fs::File> {
    if let Some(parent) = path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    OpenOptions::new().create(true).append(true).open(path).ok()
}
