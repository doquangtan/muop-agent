//! Hub agy dùng chung của server: một tiến trình `agy --hub`, được server spawn qua pipe (giống extension Antigravity).
//!
//! - Token CSRF đi qua env `ANTIGRAVITY_SERVER_CSRF_TOKEN`. Chỉ CLI cũ hơn 1.5.2 mới nhận `--csrf_token` trên dòng
//!   lệnh (điều kiện giống extension), để token không lộ trong `ps`.
//! - Heartbeat (RPC `Heartbeat`) mỗi [`HEARTBEAT_EVERY`]. Lỗi liên tiếp [`HEARTBEAT_MISS_LIMIT`] lần thì dựng lại.
//! - Server ghi pid và cổng hub vào `app_data_dir()`. Khi server khởi động lại sau khi bị kill, nó nhận lại đúng hub
//!   của mình (kiểm tra pid, dòng lệnh và `hub_<cổng>.json`), không nhận hub của IDE.
//! - Có HAI hub, mỗi hub một slot độc lập (xem [`Role`]):
//!   - hub lượt chat (`Role::Chat`): chỉ phục vụ lượt chat và câu hỏi đang chờ của lượt. Không bao giờ bị dừng vì
//!     quota hay tác vụ tài khoản khác; chỉ dừng khi server tắt, hub chết, hoặc đổi tài khoản lúc không còn lượt;
//!   - hub tài khoản (`Role::Account`): quota, email, xác minh, đăng nhập, context window, quyền. Dựng lại hub này
//!     (để làm mới số quota) không ảnh hưởng hub lượt chat.

use crate::agy_hub::HubClient;
use crate::chat::AGY_APP_DATA_ARG;
use crate::infra::paths;
use serde_json::{json, Value};
use std::io::Read;
use std::net::TcpListener;
use std::os::unix::process::CommandExt;
use std::panic::Location;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, MutexGuard};
use std::thread;
use std::time::{Duration, Instant};

/// Khoảng cách giữa hai lần heartbeat khi hub đang khỏe
pub const HEARTBEAT_EVERY: Duration = Duration::from_secs(15);
const HEARTBEAT_TIMEOUT: Duration = Duration::from_secs(3);
/// Số lần heartbeat lỗi liên tiếp trước khi dựng lại hub
pub const HEARTBEAT_MISS_LIMIT: u32 = 3;
/// Thời gian tối đa chờ hub trả lời heartbeat sau khi khởi động
const READY_TIMEOUT: Duration = Duration::from_secs(60);
/// Sau SIGTERM, chờ tối đa thời gian này rồi gửi SIGKILL
const STOP_GRACE: Duration = Duration::from_secs(2);
const LOG_FILE: &str = "agy-hub.log";
const LOG_MAX_BYTES: u64 = 5 * 1024 * 1024;
/// Số dòng stderr cuối giữ lại để báo lỗi khi hub không lên
const STDERR_KEEP: usize = 20;
/// CLI từ phiên bản này trở đi đọc token CSRF từ env, không cần `--csrf_token`
const ENV_TOKEN_SINCE: (u32, u32, u32) = (1, 5, 2);

struct Hub {
    /// `None` khi hub được nhận lại (không phải tiến trình con của lần chạy này)
    child: Option<Child>,
    pid: u32,
    client: HubClient,
    last_ok: Instant,
    misses: u32,
    /// Lúc hub này được khởi động bởi server. `None` khi hub được nhận lại (không biết lúc khởi động).
    started_at: Option<Instant>,
}

/// Vai trò của một hub. Mỗi vai trò có slot, tiến trình và file ghi nhớ riêng.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Role {
    /// Lượt chat agy (và câu hỏi đang chờ của lượt)
    Chat,
    /// Tài khoản: quota, email, xác minh, đăng nhập, context window, quyền
    Account,
}

impl Role {
    fn label(self) -> &'static str {
        match self {
            Role::Chat => "lượt chat",
            Role::Account => "tài khoản",
        }
    }

    fn state_file(self) -> &'static str {
        match self {
            Role::Chat => "agy-hub.json",
            Role::Account => "agy-account-hub.json",
        }
    }
}

/// Một slot giữ đúng một hub của một vai trò.
struct Slot {
    role: Role,
    state: Mutex<Option<Hub>>,
    /// Một luồng khởi động hoặc kiểm tra hub của slot này tại một thời điểm
    start: Mutex<()>,
    /// Hub lượt chat cần dựng lại (đổi tài khoản) nhưng đang có lượt/câu hỏi chờ: làm khi không còn lượt
    restart_pending: AtomicBool,
}

impl Slot {
    const fn new(role: Role) -> Self {
        Slot {
            role,
            state: Mutex::new(None),
            start: Mutex::new(()),
            restart_pending: AtomicBool::new(false),
        }
    }

    fn hub(&self) -> MutexGuard<'_, Option<Hub>> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }
}

static CHAT: Slot = Slot::new(Role::Chat);
static ACCOUNT: Slot = Slot::new(Role::Account);

/// Client của hub lượt chat, mở nếu chưa có. Chỉ lượt chat, câu hỏi và hủy lượt dùng hub này.
pub fn chat_client() -> Result<HubClient, String> {
    if CHAT.restart_pending.load(Ordering::SeqCst) && crate::chat::agy_active_turns() == 0 {
        CHAT.restart_pending.store(false, Ordering::SeqCst);
        shutdown_slot(&CHAT, Location::caller());
    }
    ensure(&CHAT)
}

/// Client của hub lượt chat đang chạy, không mở hub mới. `None` khi hub không còn sống.
pub fn chat_client_running() -> Option<HubClient> {
    check_running(&CHAT)
}

/// Client của hub tài khoản nếu đang chạy. Không mở hub mới.
pub fn account_client_running() -> Option<HubClient> {
    check_running(&ACCOUNT)
}

/// Client của hub tài khoản, mở nếu chưa có. Quota, đăng nhập, context window và quyền dùng hub này.
pub fn account_client() -> Result<HubClient, String> {
    ensure(&ACCOUNT)
}

/// Client của hub tài khoản, bảo đảm hub không sống quá `max_age`. Số quota mà hub trả về là số lúc nó khởi động,
/// nên làm mới quota thì dựng lại hub tài khoản (khởi động mất khoảng 1 giây). Hub lượt chat không bị động tới.
/// Không dựng lại khi đang đăng nhập (hub đang xử lý OAuth của đăng nhập).
pub fn account_fresh_client(max_age: Duration) -> Result<HubClient, String> {
    let stale = ACCOUNT
        .hub()
        .as_ref()
        .is_none_or(|h| h.started_at.is_none_or(|t| t.elapsed() > max_age));
    if stale && !crate::agy_auth::login_active() {
        shutdown_slot(&ACCOUNT, Location::caller());
    }
    ensure(&ACCOUNT)
}

/// Đổi tài khoản agy: hub lượt chat phải dựng lại để đọc tài khoản mới. Không dừng khi còn lượt hoặc câu hỏi chờ
/// trả lời; việc dựng lại chờ đến khi không còn lượt nào.
pub fn request_chat_restart() {
    CHAT.restart_pending.store(true, Ordering::SeqCst);
    if crate::chat::agy_active_turns() == 0 && CHAT.restart_pending.swap(false, Ordering::SeqCst) {
        shutdown_slot(&CHAT, Location::caller());
    }
}

/// Mở hub của slot (nhận lại hub cũ nếu còn sống, không thì khởi động mới) và giữ trong slot.
fn ensure(slot: &'static Slot) -> Result<HubClient, String> {
    let _start = slot.start.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(client) = check_running(slot) {
        return Ok(client);
    }
    let hub = match adopt_recorded(slot.role) {
        Some(hub) => {
            eprintln!(
                "agy_account: nhận lại hub {} (pid {})",
                slot.role.label(),
                hub.pid
            );
            hub
        }
        None => {
            reap_recorded(slot.role);
            start_new(slot.role)?
        }
    };
    let client = hub.client.clone();
    *slot.hub() = Some(hub);
    Ok(client)
}

/// Kiểm tra hub đang lưu trong slot: còn sống và heartbeat gần đây thì dùng lại; quá hạn thì heartbeat, lỗi nhiều lần
/// thì bỏ.
fn check_running(slot: &'static Slot) -> Option<HubClient> {
    let mut guard = slot.hub();
    let hub = guard.as_mut()?;
    if has_exited(hub) {
        eprintln!(
            "agy_account: hub {} đã thoát, sẽ dựng lại",
            slot.role.label()
        );
        *guard = None;
        return None;
    }
    if hub.last_ok.elapsed() < HEARTBEAT_EVERY {
        return Some(hub.client.clone());
    }
    match heartbeat(&hub.client) {
        Ok(()) => {
            hub.last_ok = Instant::now();
            hub.misses = 0;
            Some(hub.client.clone())
        }
        Err(e) => {
            hub.misses += 1;
            eprintln!(
                "agy_account: heartbeat hub {} lỗi ({}/{HEARTBEAT_MISS_LIMIT}): {e}",
                slot.role.label(),
                hub.misses
            );
            if hub.misses >= HEARTBEAT_MISS_LIMIT {
                if let Some(dead) = guard.take() {
                    stop_hub(dead);
                }
                return None;
            }
            Some(hub.client.clone())
        }
    }
}

fn has_exited(hub: &mut Hub) -> bool {
    match hub.child.as_mut() {
        Some(child) => matches!(child.try_wait(), Ok(Some(_)) | Err(_)),
        None => !pid_alive(hub.pid),
    }
}

fn heartbeat(client: &HubClient) -> Result<(), String> {
    client
        .call("Heartbeat", &json!({}), HEARTBEAT_TIMEOUT)
        .map(|_| ())
}

/// Khởi động hub mới và chờ nó trả lời heartbeat.
fn start_new(role: Role) -> Result<Hub, String> {
    let agy = crate::chat::agy_bin()?;
    let port = free_port()?;
    let token = random_token()?;
    let argv_token = agy_needs_argv_token(&agy);

    let mut args: Vec<String> = vec![
        "--hub".into(),
        format!("--hub-port={port}"),
        AGY_APP_DATA_ARG.into(),
    ];
    if argv_token {
        args.push(format!("--csrf_token={token}"));
    }
    // stdout/stderr ghi vào file log (không dùng pipe): hub phải sống qua việc server bị kill. Pipe đóng thì
    // agy (Go) ghi log sẽ nhận SIGPIPE và thoát, nên lần khởi động sau không nhận lại được hub.
    let log = open_log()?;
    let log_err = log
        .try_clone()
        .map_err(|e| format!("Không nhân được file log của hub: {e}"))?;
    let mut cmd = Command::new(&agy);
    cmd.args(&args)
        // Hub không cần terminal
        .stdin(Stdio::null())
        .stdout(Stdio::from(log))
        .stderr(Stdio::from(log_err))
        .env("AGY_ENABLE_HUB", "1")
        .env("ANTIGRAVITY_SERVER_CSRF_TOKEN", &token)
        // Đánh dấu do server tạo để lần khởi động sau tắt được hub còn sót (xem `agy_auth::host::cleanup_stale`)
        .env(crate::agy_auth::host::MARK_ENV, "1")
        .current_dir(paths::home_dir())
        // Nhóm tiến trình riêng (pgid = pid): dừng hub kéo theo mọi tiến trình con của nó
        .process_group(0);
    let mut child = cmd
        .spawn()
        .map_err(|e| format!("Không chạy được agy --hub: {e}"))?;
    let pid = child.id();
    record_state(role, pid, port);

    let client = HubClient::new(port, token);
    let deadline = Instant::now() + READY_TIMEOUT;
    loop {
        if heartbeat(&client).is_ok() {
            return Ok(Hub {
                child: Some(child),
                pid,
                client,
                last_ok: Instant::now(),
                misses: 0,
                started_at: Some(Instant::now()),
            });
        }
        let exited = matches!(child.try_wait(), Ok(Some(_)));
        if exited || Instant::now() >= deadline {
            let tail = log_tail();
            kill_group(pid, Some(&mut child));
            clear_state(role);
            return Err(if exited {
                format!("agy --hub thoát khi khởi động: {tail}")
            } else {
                "Hub agy không sẵn sàng".to_string()
            });
        }
        thread::sleep(Duration::from_secs(1));
    }
}

fn log_path() -> PathBuf {
    paths::app_data_dir().join(LOG_FILE)
}

/// File log của hub (nối tiếp). Quá [`LOG_MAX_BYTES`] thì cắt từ đầu khi bắt đầu một hub mới.
fn open_log() -> Result<std::fs::File, String> {
    let path = log_path();
    let _ = std::fs::create_dir_all(paths::app_data_dir());
    if std::fs::metadata(&path).is_ok_and(|m| m.len() > LOG_MAX_BYTES) {
        let _ = std::fs::remove_file(&path);
    }
    std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&path)
        .map_err(|e| format!("Không mở được file log của hub: {e}"))
}

/// Các dòng cuối của log hub, để báo lỗi khi hub không lên
fn log_tail() -> String {
    let Ok(raw) = std::fs::read_to_string(log_path()) else {
        return String::new();
    };
    let lines: Vec<&str> = raw.lines().collect();
    let start = lines.len().saturating_sub(STDERR_KEEP);
    lines[start..]
        .iter()
        .map(|l| l.chars().take(300).collect::<String>())
        .collect::<Vec<_>>()
        .join("\n")
}

/// Dừng cả hai hub (khi server tắt, tray Thoát, hoặc nút Dừng). Hub lượt chat cũng dừng: đây là lúc server thoát.
#[track_caller]
pub fn shutdown() {
    let at = Location::caller();
    shutdown_slot(&CHAT, at);
    shutdown_slot(&ACCOUNT, at);
}

/// Dừng hub tài khoản (đăng nhập/đăng xuất đổi tài khoản). Không đụng tới lượt chat.
#[track_caller]
pub fn shutdown_account() {
    shutdown_slot(&ACCOUNT, Location::caller());
}

/// Dừng hub trong slot và ghi vị trí gọi vào log để biết nhánh nào làm mất hub giữa lượt chat.
fn shutdown_slot(slot: &'static Slot, at: &Location<'_>) {
    let taken = slot.hub().take();
    if let Some(hub) = taken {
        eprintln!(
            "agy_account: dừng hub {} pid {} (gọi từ {at})",
            slot.role.label(),
            hub.pid
        );
        stop_hub(hub);
    }
    clear_state(slot.role);
}

fn stop_hub(mut hub: Hub) {
    kill_group(hub.pid, hub.child.as_mut());
}

/// Gửi SIGTERM tới nhóm tiến trình của hub, chờ thoát, rồi SIGKILL nếu còn sống.
fn kill_group(pid: u32, mut child: Option<&mut Child>) {
    let pgid = pid as libc::pid_t;
    // SAFETY: gửi tín hiệu tới nhóm tiến trình do server tạo ra (pgid = pid của hub)
    unsafe {
        libc::killpg(pgid, libc::SIGTERM);
    }
    let deadline = Instant::now() + STOP_GRACE;
    loop {
        let gone = match child.as_mut() {
            Some(c) => matches!(c.try_wait(), Ok(Some(_))),
            None => !pid_alive(pid),
        };
        if gone {
            break;
        }
        if Instant::now() >= deadline {
            // SAFETY: như trên
            unsafe {
                libc::killpg(pgid, libc::SIGKILL);
            }
            if let Some(c) = child.as_mut() {
                let _ = c.wait();
            }
            break;
        }
        thread::sleep(Duration::from_millis(100));
    }
}

fn pid_alive(pid: u32) -> bool {
    // SAFETY: kill với tín hiệu 0 chỉ kiểm tra tiến trình có tồn tại
    unsafe { libc::kill(pid as libc::pid_t, 0) == 0 }
}

// ---------------------------------------------------------------------------
// Ghi nhớ hub của server để nhận lại sau khi khởi động lại
// ---------------------------------------------------------------------------

fn state_path(role: Role) -> PathBuf {
    paths::app_data_dir().join(role.state_file())
}

fn record_state(role: Role, pid: u32, port: u16) {
    let value = json!({ "pid": pid, "port": port });
    let _ = std::fs::create_dir_all(paths::app_data_dir());
    let _ = std::fs::write(state_path(role), value.to_string());
}

fn clear_state(role: Role) {
    let _ = std::fs::remove_file(state_path(role));
}

/// Hub còn ghi trong file của vai trò nhưng không nhận lại được (không heartbeat, đổi pid...): dừng nó trước khi mở
/// hub mới. Nếu không, `record_state` ghi đè pid và hub cũ mất dấu nhưng vẫn chạy (đây là nguồn rò rỉ tiến trình).
fn reap_recorded(role: Role) {
    if let Some((pid, port)) = read_state(role) {
        if pid_alive(pid) && is_hub_command(pid, port) {
            eprintln!(
                "agy_account: dừng hub {} còn sót (pid {pid}) trước khi mở hub mới",
                role.label()
            );
            kill_group(pid, None);
        }
    }
    clear_state(role);
}

/// Nhận lại hub mà server đã mở ở lần chạy trước (nếu còn sống và đúng là hub của server).
fn adopt_recorded(role: Role) -> Option<Hub> {
    let (pid, port) = read_state(role)?;
    if !pid_alive(pid) || !is_hub_command(pid, port) {
        clear_state(role);
        return None;
    }
    // Token nằm trong file discovery của chính hub (`hub_<cổng>.json`), đối chiếu pid để chắc đó là hub này
    let daemon = paths::antigravity_dir()
        .join("daemon")
        .join(format!("hub_{port}.json"));
    let info: Value = serde_json::from_str(&std::fs::read_to_string(daemon).ok()?).ok()?;
    if info.get("pid").and_then(Value::as_u64) != Some(u64::from(pid)) {
        clear_state(role);
        return None;
    }
    let token = info.get("csrfToken")?.as_str()?.to_string();
    let client = HubClient::new(port, token);
    heartbeat(&client).ok()?;
    Some(Hub {
        child: None,
        pid,
        client,
        last_ok: Instant::now(),
        misses: 0,
        started_at: None,
    })
}

/// Pid của các hub mà lần chạy trước của server đã mở, nếu còn sống và đúng là hub. Dùng để không dọn nhầm
/// các hub đó khi khởi động (xem `agy_auth::host::cleanup_stale`).
pub fn recorded_pids() -> Vec<u32> {
    [Role::Chat, Role::Account]
        .into_iter()
        .filter_map(|role| {
            let (pid, port) = read_state(role)?;
            (pid_alive(pid) && is_hub_command(pid, port)).then_some(pid)
        })
        .collect()
}

/// Đọc pid và cổng đã ghi của hub theo vai trò
fn read_state(role: Role) -> Option<(u32, u16)> {
    let raw = std::fs::read_to_string(state_path(role)).ok()?;
    let v: Value = serde_json::from_str(&raw).ok()?;
    let pid = u32::try_from(v.get("pid")?.as_u64()?).ok()?;
    let port = u16::try_from(v.get("port")?.as_u64()?).ok()?;
    Some((pid, port))
}

/// Dòng lệnh của pid có đúng là `agy --hub --hub-port=<cổng>` không
fn is_hub_command(pid: u32, port: u16) -> bool {
    let Some(cmd) = process_command(pid) else {
        return false;
    };
    cmd.contains("--hub") && cmd.contains(&format!("--hub-port={port}"))
}

fn process_command(pid: u32) -> Option<String> {
    if crate::infra::platform::IS_LINUX {
        let raw = std::fs::read(format!("/proc/{pid}/cmdline")).ok()?;
        return Some(
            raw.split(|b| *b == 0)
                .map(|s| String::from_utf8_lossy(s).to_string())
                .collect::<Vec<_>>()
                .join(" "),
        );
    }
    let out = Command::new("ps")
        .args(["-o", "command=", "-p", &pid.to_string()])
        .output()
        .ok()?;
    Some(String::from_utf8_lossy(&out.stdout).trim().to_string())
}

// ---------------------------------------------------------------------------
// Tiện ích
// ---------------------------------------------------------------------------

/// Cổng TCP trống trên loopback (hub nghe trên đó)
fn free_port() -> Result<u16, String> {
    let listener =
        TcpListener::bind("127.0.0.1:0").map_err(|e| format!("Không chọn được cổng: {e}"))?;
    let port = listener
        .local_addr()
        .map_err(|e| format!("Không đọc được cổng: {e}"))?
        .port();
    Ok(port)
}

/// Token CSRF ngẫu nhiên (hex) cho RPC của hub
pub fn random_token() -> Result<String, String> {
    let mut bytes = [0u8; 16];
    std::fs::File::open("/dev/urandom")
        .and_then(|mut f| f.read_exact(&mut bytes))
        .map_err(|e| format!("Không đọc được bộ sinh số ngẫu nhiên: {e}"))?;
    Ok(bytes.iter().map(|b| format!("{b:02x}")).collect())
}

/// Phiên bản CLI có cần `--csrf_token` trên dòng lệnh không (CLI cũ hơn 1.5.2). Không đọc được phiên bản thì
/// coi là CLI mới: chỉ dùng env, giống extension.
fn agy_needs_argv_token(agy: &str) -> bool {
    let Ok(out) = Command::new(agy).arg("--version").output() else {
        return false;
    };
    let text = String::from_utf8_lossy(&out.stdout).to_string();
    parse_version(&text).is_some_and(|v| v < ENV_TOKEN_SINCE)
}

/// Lấy `x.y.z` đầu tiên trong chuỗi, ví dụ `1.5.27`
pub(crate) fn parse_version(text: &str) -> Option<(u32, u32, u32)> {
    let token = text
        .split_whitespace()
        .find(|t| t.chars().next().is_some_and(|c| c.is_ascii_digit()) && t.contains('.'))?;
    let mut parts = token
        .trim_matches(|c: char| !c.is_ascii_digit() && c != '.')
        .split('.')
        .map(|p| p.parse::<u32>().ok());
    Some((
        parts.next()??,
        parts.next()??,
        parts.next().flatten().unwrap_or(0),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn token_is_32_hex_chars() {
        let token = random_token().expect("đọc /dev/urandom");
        assert_eq!(token.len(), 32);
        assert!(token.chars().all(|c| c.is_ascii_hexdigit()));
        assert_ne!(token, random_token().unwrap());
    }

    #[test]
    fn free_port_is_a_real_port() {
        assert!(free_port().expect("chọn cổng") > 0);
    }

    #[test]
    fn version_is_parsed_from_cli_output() {
        assert_eq!(parse_version("1.5.27\n"), Some((1, 5, 27)));
        assert_eq!(parse_version("agy version 1.5.2"), Some((1, 5, 2)));
        assert_eq!(parse_version("no version here"), None);
    }

    #[test]
    fn old_cli_gets_argv_token_new_cli_does_not() {
        assert!(parse_version("1.5.1").is_some_and(|v| v < ENV_TOKEN_SINCE));
        assert!(!parse_version("1.5.2").is_some_and(|v| v < ENV_TOKEN_SINCE));
        assert!(!parse_version("1.5.27").is_some_and(|v| v < ENV_TOKEN_SINCE));
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn own_process_is_not_a_hub() {
        assert!(!is_hub_command(std::process::id(), 1));
        assert!(process_command(std::process::id()).is_some());
    }
}
