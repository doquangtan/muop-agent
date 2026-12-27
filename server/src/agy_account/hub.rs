//! Hub agy dùng chung của server: một tiến trình `agy --hub` cho mỗi `(Role, AccountKey)`.
//!
//! - Tài khoản Main chạy `agy --hub` trực tiếp như cũ (`agy-hub.json`, `agy-account-hub.json`).
//! - Mỗi tài khoản sandbox chạy `agy --hub` bọc trong `bwrap` (`agy_sandbox::wrap_command_with_spec` với
//!   `BindSpec::for_hub`, không `--die-with-parent` để sống qua restart server), cổng trống riêng, token CSRF
//!   riêng (truyền qua env `ANTIGRAVITY_SERVER_CSRF_TOKEN`, không lộ trên `ps`), và file trạng thái riêng
//!   `agy-hub-<role>-<accountId>.json`.
//! - Heartbeat (RPC `Heartbeat`) mỗi [`HEARTBEAT_EVERY`]. Lỗi liên tiếp [`HEARTBEAT_MISS_LIMIT`] lần thì dựng lại.
//! - Server ghi pid và cổng hub vào `app_data_dir()`. Khi server khởi động lại sau khi bị kill, nó nhận lại đúng
//!   hub còn sống của từng tài khoản (kiểm tra pid, dòng lệnh, env tài khoản và `hub_<cổng>.json` trong thư mục
//!   `antigravity` của đúng tài khoản), không nhận hub của IDE.
//! - Có HAI vai trò độc lập cho mỗi tài khoản (xem [`Role`]):
//!   - hub lượt chat (`Role::Chat`): chỉ phục vụ lượt chat và câu hỏi đang chờ của lượt. Không bao giờ bị dừng vì
//!     quota hay tác vụ tài khoản khác; chỉ dừng khi server tắt, hub chết, tắt tài khoản, hoặc đổi tài khoản lúc
//!     không còn lượt;
//!   - hub tài khoản (`Role::Account`): quota, email, xác minh, đăng nhập, context window, quyền. Dựng lại hub này
//!     (để làm mới số quota — vì hub giữ quota cũ từ lúc khởi động) không ảnh hưởng hub lượt chat.

use super::AccountKey;
use crate::agy_hub::HubClient;
use crate::chat::AGY_APP_DATA_ARG;
use crate::infra::paths;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::io::Read;
use std::net::TcpListener;
use std::os::unix::process::CommandExt;
use std::panic::Location;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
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
    port: u16,
    client: HubClient,
    last_ok: Instant,
    misses: u32,
    /// Lúc hub này được khởi động bởi server. `None` khi hub được nhận lại (không biết lúc khởi động).
    started_at: Option<Instant>,
}

/// Vai trò của một hub. Mỗi `(Role, AccountKey)` có slot, tiến trình và file ghi nhớ riêng.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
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

    fn key_slug(self) -> &'static str {
        match self {
            Role::Chat => "chat",
            Role::Account => "account",
        }
    }

    fn state_file(self) -> &'static str {
        match self {
            Role::Chat => "agy-hub.json",
            Role::Account => "agy-account-hub.json",
        }
    }
}

/// Một slot giữ đúng một hub của một `(Role, AccountKey)`.
struct Slot {
    role: Role,
    account: AccountKey,
    state: Mutex<Option<Hub>>,
    /// Một luồng khởi động hoặc kiểm tra hub của slot này tại một thời điểm
    start: Mutex<()>,
    /// Hub lượt chat cần dựng lại (đổi tài khoản) nhưng đang có lượt/câu hỏi chờ: làm khi không còn lượt
    restart_pending: AtomicBool,
}

impl Slot {
    fn new(role: Role, account: AccountKey) -> Self {
        Slot {
            role,
            account,
            state: Mutex::new(None),
            start: Mutex::new(()),
            restart_pending: AtomicBool::new(false),
        }
    }

    fn hub(&self) -> MutexGuard<'_, Option<Hub>> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }
}

static SLOTS: OnceLock<Mutex<HashMap<(Role, AccountKey), Arc<Slot>>>> = OnceLock::new();

fn slots_map() -> MutexGuard<'static, HashMap<(Role, AccountKey), Arc<Slot>>> {
    SLOTS
        .get_or_init(|| Mutex::new(HashMap::new()))
        .lock()
        .unwrap_or_else(|e| e.into_inner())
}

fn slot_for(role: Role, account: &AccountKey) -> Arc<Slot> {
    let mut map = slots_map();
    map.entry((role, account.clone()))
        .or_insert_with(|| Arc::new(Slot::new(role, account.clone())))
        .clone()
}

fn existing_slot(role: Role, account: &AccountKey) -> Option<Arc<Slot>> {
    slots_map().get(&(role, account.clone())).cloned()
}

/// Các cổng đang được giữ bởi các slot đang chạy trong RAM (tránh cấp trùng cổng khi nhiều hub mở song song).
fn active_ports() -> HashSet<u16> {
    let slots: Vec<Arc<Slot>> = slots_map().values().cloned().collect();
    let mut used = HashSet::new();
    for slot in slots {
        if let Some(hub) = slot.hub().as_ref() {
            used.insert(hub.port);
        }
    }
    used
}

/// Client của hub lượt chat của `account`, mở nếu chưa có. Chỉ lượt chat, câu hỏi và hủy lượt dùng hub này.
#[track_caller]
pub fn chat_client_for(account: &AccountKey) -> Result<HubClient, String> {
    let slot = slot_for(Role::Chat, account);
    if slot.restart_pending.load(Ordering::SeqCst) && crate::chat::agy_active_turns() == 0 {
        slot.restart_pending.store(false, Ordering::SeqCst);
        shutdown_slot(&slot, Location::caller());
    }
    ensure(&slot)
}

/// Client của hub lượt chat của `account` đang chạy, không mở hub mới. `None` khi hub không còn sống.
pub fn chat_client_running_for(account: &AccountKey) -> Option<HubClient> {
    let slot = existing_slot(Role::Chat, account)?;
    check_running(&slot)
}

/// Client của hub tài khoản của `account` nếu đang chạy. Không mở hub mới.
pub fn account_client_running_for(account: &AccountKey) -> Option<HubClient> {
    let slot = existing_slot(Role::Account, account)?;
    check_running(&slot)
}

/// Có bất kỳ hub nào (Chat hoặc Account) của `account` đang chạy không. Không mở hub mới.
pub fn is_running_for(account: &AccountKey) -> bool {
    account_client_running_for(account).is_some() || chat_client_running_for(account).is_some()
}

/// Client của hub tài khoản của `account`, mở nếu chưa có. Quota, đăng nhập, context window và quyền dùng hub này.
pub fn account_client_for(account: &AccountKey) -> Result<HubClient, String> {
    let slot = slot_for(Role::Account, account);
    ensure(&slot)
}

/// Client của hub tài khoản của `account`, bảo đảm hub không sống quá `max_age`.
/// Số quota mà hub trả về là số lúc nó khởi động ("hub quota cũ"), nên làm mới quota phải dựng lại hub tài khoản
/// (khởi động mất khoảng 1 giây). Hub lượt chat không bị động tới.
/// Không dựng lại khi tài khoản đang trong phiên đăng nhập.
#[track_caller]
pub fn account_fresh_client_for(
    account: &AccountKey,
    max_age: Duration,
) -> Result<HubClient, String> {
    let slot = slot_for(Role::Account, account);
    let stale = slot
        .hub()
        .as_ref()
        .is_none_or(|h| h.started_at.is_none_or(|t| t.elapsed() > max_age));
    if stale && !crate::agy_auth::login_active_for(account) {
        shutdown_slot(&slot, Location::caller());
    }
    ensure(&slot)
}

/// Đổi đăng nhập của `account`: hub lượt chat phải dựng lại để đọc tài khoản mới.
/// Không dừng khi còn lượt hoặc câu hỏi chờ trả lời; việc dựng lại chờ đến khi không còn lượt nào.
#[track_caller]
pub fn request_chat_restart_for(account: &AccountKey) {
    let slot = slot_for(Role::Chat, account);
    slot.restart_pending.store(true, Ordering::SeqCst);
    if crate::chat::agy_active_turns() == 0 && slot.restart_pending.swap(false, Ordering::SeqCst) {
        shutdown_slot(&slot, Location::caller());
    }
}

/// Mở hub của slot (nhận lại hub cũ nếu còn sống, không thì khởi động mới) và giữ trong slot.
fn ensure(slot: &Slot) -> Result<HubClient, String> {
    let _start = slot.start.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(client) = check_running(slot) {
        return Ok(client);
    }
    let hub = match adopt_recorded(slot.role, &slot.account) {
        Some(hub) => {
            eprintln!(
                "agy_account: nhận lại hub {} [{}] (pid {})",
                slot.role.label(),
                slot.account,
                hub.pid
            );
            hub
        }
        None => {
            reap_recorded(slot.role, &slot.account);
            start_new(slot.role, &slot.account)?
        }
    };
    let client = hub.client.clone();
    *slot.hub() = Some(hub);
    Ok(client)
}

/// Kiểm tra hub đang lưu trong slot: còn sống và heartbeat gần đây thì dùng lại; quá hạn thì heartbeat, lỗi nhiều lần
/// thì bỏ.
fn check_running(slot: &Slot) -> Option<HubClient> {
    let mut guard = slot.hub();
    let hub = guard.as_mut()?;
    if has_exited(hub) {
        eprintln!(
            "agy_account: hub {} [{}] đã thoát, sẽ dựng lại",
            slot.role.label(),
            slot.account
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
                "agy_account: heartbeat hub {} [{}] lỗi ({}/{HEARTBEAT_MISS_LIMIT}): {e}",
                slot.role.label(),
                slot.account,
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

/// Khởi động hub mới cho `(role, account)` và chờ nó trả lời heartbeat.
fn start_new(role: Role, account: &AccountKey) -> Result<Hub, String> {
    let agy = crate::chat::agy_bin()?;
    let port = allocate_port()?;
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
    let log = open_log(account)?;
    let log_err = log
        .try_clone()
        .map_err(|e| format!("Không nhân được file log của hub: {e}"))?;

    let mut cmd = match account {
        AccountKey::Main => {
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
                .env(crate::agy_auth::host::ACCOUNT_ENV, AccountKey::MAIN_DB_ID)
                .current_dir(paths::home_dir())
                // Nhóm tiến trình riêng (pgid = pid): dừng hub kéo theo mọi tiến trình con của nó
                .process_group(0);
            cmd
        }
        AccountKey::Sandbox(id) => {
            let profile = crate::agy_sandbox::SandboxProfile::new(id)?;
            profile.ensure_dirs()?;
            // Dùng `BindSpec::for_hub` (không `--die-with-parent`) để hub sandbox sống qua restart server
            // và được nhận lại qua file trạng thái; dừng bằng `killpg` khi server SIGTERM.
            let mut spec = crate::agy_sandbox::BindSpec::for_hub(&profile, Vec::new());
            let agy_path = PathBuf::from(&agy);
            if agy_path.is_absolute() {
                if let Ok(real) = std::fs::canonicalize(&agy_path) {
                    if real != agy_path {
                        spec.ro_binds.push(real);
                    }
                }
                spec.agy_bin = Some(agy_path);
            }
            let extra_env = [
                ("AGY_ENABLE_HUB", "1"),
                ("ANTIGRAVITY_SERVER_CSRF_TOKEN", token.as_str()),
                (crate::agy_auth::host::MARK_ENV, "1"),
                (crate::agy_auth::host::ACCOUNT_ENV, id.as_str()),
            ];
            let mut cmd = crate::agy_sandbox::wrap_command_with_spec(
                &profile,
                &spec,
                &agy,
                &args,
                profile.host_home(),
                extra_env,
            )?;
            cmd.stdin(Stdio::null())
                .stdout(Stdio::from(log))
                .stderr(Stdio::from(log_err))
                .process_group(0);
            cmd
        }
    };

    let mut child = cmd
        .spawn()
        .map_err(|e| format!("Không chạy được agy --hub [{account}]: {e}"))?;
    let pid = child.id();
    record_state(role, account, pid, port);

    let client = HubClient::new(port, token);
    let deadline = Instant::now() + READY_TIMEOUT;
    loop {
        if heartbeat(&client).is_ok() {
            return Ok(Hub {
                child: Some(child),
                pid,
                port,
                client,
                last_ok: Instant::now(),
                misses: 0,
                started_at: Some(Instant::now()),
            });
        }
        let exited = matches!(child.try_wait(), Ok(Some(_)));
        if exited || Instant::now() >= deadline {
            let tail = log_tail(account);
            kill_group(pid, Some(&mut child));
            clear_state(role, account);
            return Err(if exited {
                format!("agy --hub [{account}] thoát khi khởi động: {tail}")
            } else {
                format!("Hub agy [{account}] không sẵn sàng")
            });
        }
        thread::sleep(Duration::from_secs(1));
    }
}

fn log_path(account: &AccountKey) -> PathBuf {
    match account {
        AccountKey::Main => paths::app_data_dir().join(LOG_FILE),
        AccountKey::Sandbox(id) => paths::app_data_dir().join(format!("agy-hub-{id}.log")),
    }
}

/// File log của hub (nối tiếp). Quá [`LOG_MAX_BYTES`] thì cắt từ đầu khi bắt đầu một hub mới.
fn open_log(account: &AccountKey) -> Result<std::fs::File, String> {
    let path = log_path(account);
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
fn log_tail(account: &AccountKey) -> String {
    let Ok(raw) = std::fs::read_to_string(log_path(account)) else {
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

/// Dừng toàn bộ hub (Main và mọi tài khoản sandbox) khi server tắt (SIGTERM/Ctrl+C, `/api/server/shutdown`,
/// tray Thoát). Cũng dọn các hub còn ghi trong file trạng thái trên đĩa nếu server chưa kịp nhận lại vào RAM.
#[track_caller]
pub fn shutdown() {
    let at = Location::caller();
    let slots: Vec<Arc<Slot>> = slots_map().values().cloned().collect();
    for slot in slots {
        shutdown_slot(&slot, at);
    }
    // Đóng luôn mọi hub còn ghi trên đĩa (Main lẫn sandbox) phòng trường hợp server vừa khởi động rồi tắt ngay
    for (role, account, _, _) in list_state_entries_in(&paths::app_data_dir()) {
        reap_recorded(role, &account);
    }
}

/// Dừng cả hai hub (Chat và Account) của một tài khoản cụ thể. Không đụng tới tài khoản khác.
#[track_caller]
pub fn shutdown_for(account: &AccountKey) {
    let at = Location::caller();
    for role in [Role::Chat, Role::Account] {
        if let Some(slot) = existing_slot(role, account) {
            shutdown_slot(&slot, at);
        } else {
            reap_recorded(role, account);
        }
    }
}

/// Dừng hub tài khoản của một `account` cụ thể. Không đụng tới hub lượt chat hay tài khoản khác.
#[track_caller]
pub fn shutdown_account_for(account: &AccountKey) {
    let at = Location::caller();
    if let Some(slot) = existing_slot(Role::Account, account) {
        shutdown_slot(&slot, at);
    } else {
        reap_recorded(Role::Account, account);
    }
}

/// Dừng hub trong slot và ghi vị trí gọi vào log để biết nhánh nào làm mất hub giữa lượt chat.
fn shutdown_slot(slot: &Slot, at: &Location<'_>) {
    let taken = slot.hub().take();
    if let Some(hub) = taken {
        eprintln!(
            "agy_account: dừng hub {} [{}] pid {} (gọi từ {at})",
            slot.role.label(),
            slot.account,
            hub.pid
        );
        stop_hub(hub);
    }
    clear_state(slot.role, &slot.account);
}

fn stop_hub(mut hub: Hub) {
    kill_group(hub.pid, hub.child.as_mut());
}

/// Gửi SIGTERM tới nhóm tiến trình của hub, chờ thoát, rồi SIGKILL nếu còn sống.
fn kill_group(pid: u32, mut child: Option<&mut Child>) {
    let pgid = pid as libc::pid_t;
    // SAFETY: gửi tín hiệu tới nhóm tiến trình do server tạo ra (pgid = pid của hub / outer bwrap)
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

/// Tên file trạng thái của một hub trong `app_data_dir()`.
/// - Main giữ nguyên tên cũ: `agy-hub.json` (Chat) và `agy-account-hub.json` (Account).
/// - Sandbox dùng tên riêng theo `<role>-<accountId>`: `agy-hub-chat-<id>.json`, `agy-hub-account-<id>.json`.
pub(crate) fn state_file_name(role: Role, account: &AccountKey) -> String {
    match account {
        AccountKey::Main => role.state_file().to_string(),
        AccountKey::Sandbox(id) => format!("agy-hub-{}-{id}.json", role.key_slug()),
    }
}

/// Giải ngược tên file trạng thái thành `(Role, AccountKey)`. Trả `None` cho các file khác trong `app_data_dir()`.
pub(crate) fn parse_state_file_name(name: &str) -> Option<(Role, AccountKey)> {
    if name == Role::Chat.state_file() {
        return Some((Role::Chat, AccountKey::Main));
    }
    if name == Role::Account.state_file() {
        return Some((Role::Account, AccountKey::Main));
    }
    let stem = name.strip_suffix(".json")?;
    if let Some(id) = stem.strip_prefix("agy-hub-chat-") {
        if crate::agy_sandbox::validate_id(id).is_ok() {
            return Some((Role::Chat, AccountKey::Sandbox(id.to_string())));
        }
    }
    if let Some(id) = stem.strip_prefix("agy-hub-account-") {
        if crate::agy_sandbox::validate_id(id).is_ok() {
            return Some((Role::Account, AccountKey::Sandbox(id.to_string())));
        }
    }
    None
}

fn state_path_in(dir: &Path, role: Role, account: &AccountKey) -> PathBuf {
    dir.join(state_file_name(role, account))
}

fn record_state_in(dir: &Path, role: Role, account: &AccountKey, pid: u32, port: u16) {
    let value = json!({
        "pid": pid,
        "port": port,
        "role": role.key_slug(),
        "accountId": account.db_id(),
    });
    let _ = std::fs::create_dir_all(dir);
    let _ = std::fs::write(state_path_in(dir, role, account), value.to_string());
}

fn record_state(role: Role, account: &AccountKey, pid: u32, port: u16) {
    record_state_in(&paths::app_data_dir(), role, account, pid, port);
}

fn clear_state_in(dir: &Path, role: Role, account: &AccountKey) {
    let _ = std::fs::remove_file(state_path_in(dir, role, account));
}

fn clear_state(role: Role, account: &AccountKey) {
    clear_state_in(&paths::app_data_dir(), role, account);
}

fn read_state_file(path: &Path) -> Option<(u32, u16)> {
    let raw = std::fs::read_to_string(path).ok()?;
    let v: Value = serde_json::from_str(&raw).ok()?;
    let pid = u32::try_from(v.get("pid")?.as_u64()?).ok()?;
    let port = u16::try_from(v.get("port")?.as_u64()?).ok()?;
    Some((pid, port))
}

/// Đọc pid và cổng đã ghi của hub theo `(role, account)` trong thư mục `dir`.
fn read_state_in(dir: &Path, role: Role, account: &AccountKey) -> Option<(u32, u16)> {
    read_state_file(&state_path_in(dir, role, account))
}

/// Đọc pid và cổng đã ghi của hub theo `(role, account)`.
fn read_state(role: Role, account: &AccountKey) -> Option<(u32, u16)> {
    read_state_in(&paths::app_data_dir(), role, account)
}

/// Liệt kê mọi bản ghi trạng thái hub (Main và sandbox) hiện có trong thư mục `dir`.
pub(crate) fn list_state_entries_in(dir: &Path) -> Vec<(Role, AccountKey, u32, u16)> {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for entry in entries.flatten() {
        let Some(name) = entry.file_name().to_str().map(str::to_string) else {
            continue;
        };
        let Some((role, account)) = parse_state_file_name(&name) else {
            continue;
        };
        let Some((pid, port)) = read_state_file(&entry.path()) else {
            continue;
        };
        out.push((role, account, pid, port));
    }
    out
}

/// Hub còn ghi trong file của `(role, account)` nhưng không nhận lại được (không heartbeat, đổi pid...): dừng nó
/// trước khi mở hub mới. Nếu không, `record_state` ghi đè pid và hub cũ mất dấu nhưng vẫn chạy.
fn reap_recorded(role: Role, account: &AccountKey) {
    if let Some((pid, port)) = read_state(role, account) {
        if pid_alive(pid) && is_hub_command_for(pid, port, account) {
            eprintln!(
                "agy_account: dừng hub {} [{account}] còn sót (pid {pid}) trước khi mở hub mới",
                role.label()
            );
            kill_group(pid, None);
        }
    }
    clear_state(role, account);
}

/// Kiểm tra JSON `hub_<port>.json` khi nhận lại hub sau restart và rút `csrfToken`.
/// - Tài khoản Main: đối chiếu `info.pid == host_pid` như trước.
/// - Tài khoản Sandbox: chạy trong `--unshare-pid` nên `info.pid` là PID bên trong PID namespace (ví dụ `2`),
///   khác với `host_pid` của outer `bwrap`; thay vào đó kiểm tra `httpPort == port` (nếu có) và xác thực bằng
///   `csrfToken` + `Heartbeat`.
pub(crate) fn extract_adopted_token(
    info: &Value,
    account: &AccountKey,
    host_pid: u32,
    port: u16,
) -> Option<String> {
    match account {
        AccountKey::Main => {
            if info.get("pid").and_then(Value::as_u64) != Some(u64::from(host_pid)) {
                return None;
            }
        }
        AccountKey::Sandbox(_) => {
            if let Some(http_port) = info.get("httpPort").and_then(Value::as_u64) {
                if http_port != u64::from(port) {
                    return None;
                }
            }
        }
    }
    info.get("csrfToken")
        .and_then(Value::as_str)
        .filter(|t| !t.is_empty())
        .map(str::to_string)
}

/// Nhận lại hub mà server đã mở ở lần chạy trước (nếu còn sống và đúng là hub của server và tài khoản này).
fn adopt_recorded(role: Role, account: &AccountKey) -> Option<Hub> {
    let (pid, port) = read_state(role, account)?;
    if !pid_alive(pid) || !is_hub_command_for(pid, port, account) {
        clear_state(role, account);
        return None;
    }
    // Token nằm trong file discovery của chính hub (`hub_<cổng>.json`) bên trong thư mục antigravity của tài khoản
    let daemon = account
        .antigravity_dir()
        .ok()?
        .join("daemon")
        .join(format!("hub_{port}.json"));
    let info: Value = serde_json::from_str(&std::fs::read_to_string(daemon).ok()?).ok()?;
    let Some(token) = extract_adopted_token(&info, account, pid, port) else {
        clear_state(role, account);
        return None;
    };
    let client = HubClient::new(port, token);
    heartbeat(&client).ok()?;
    Some(Hub {
        child: None,
        pid,
        port,
        client,
        last_ok: Instant::now(),
        misses: 0,
        started_at: None,
    })
}

/// Pid của mọi hub (Main và tất cả tài khoản sandbox) mà lần chạy trước của server đã mở, nếu còn sống và đúng
/// là hub. Dùng để không dọn nhầm các hub đó khi khởi động (xem `agy_auth::host::cleanup_stale`).
pub fn recorded_pids() -> Vec<u32> {
    list_state_entries_in(&paths::app_data_dir())
        .into_iter()
        .filter_map(|(_, account, pid, port)| {
            (pid_alive(pid) && is_hub_command_for(pid, port, &account)).then_some(pid)
        })
        .collect()
}

/// Pid của các hub đang ghi trong file trạng thái của đúng một tài khoản (`account`), nếu còn sống.
pub fn recorded_pids_for(account: &AccountKey) -> Vec<u32> {
    [Role::Chat, Role::Account]
        .into_iter()
        .filter_map(|role| {
            let (pid, port) = read_state(role, account)?;
            (pid_alive(pid) && is_hub_command_for(pid, port, account)).then_some(pid)
        })
        .collect()
}

/// Dòng lệnh của pid có đúng là `agy --hub --hub-port=<cổng>` và thuộc đúng tài khoản `account` không.
/// Với hub sandbox bọc `bwrap`, dòng lệnh outer `bwrap` kết thúc bằng `-- <agy> --hub --hub-port=<cổng> ...`
/// và `/proc/<pid>/environ` có `MUOP_AGY_ACCOUNT=<id>`.
fn is_hub_command_for(pid: u32, port: u16, account: &AccountKey) -> bool {
    let Some(cmd) = process_command(pid) else {
        return false;
    };
    if !(cmd.contains("--hub") && cmd.contains(&format!("--hub-port={port}"))) {
        return false;
    }
    if let Some(env_acc) = process_account_env(pid) {
        return env_acc == account.db_id();
    }
    true
}

#[cfg(test)]
fn is_hub_command(pid: u32, port: u16) -> bool {
    is_hub_command_for(pid, port, &AccountKey::Main)
}

fn process_account_env(pid: u32) -> Option<String> {
    if !crate::infra::platform::IS_LINUX {
        return None;
    }
    let raw = std::fs::read(format!("/proc/{pid}/environ")).ok()?;
    let (_, account) = crate::agy_auth::host::parse_proc_environ(&raw);
    account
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

/// Chọn cổng TCP trống trên loopback không trùng với các slot hub đang chạy trong server.
fn allocate_port() -> Result<u16, String> {
    let in_use = active_ports();
    for _ in 0..8 {
        let port = free_port()?;
        if !in_use.contains(&port) {
            return Ok(port);
        }
    }
    free_port()
}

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

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "muop-hub-test-{tag}-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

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

    #[test]
    fn state_file_names_are_unique_per_role_and_account_key() {
        assert_eq!(
            state_file_name(Role::Chat, &AccountKey::Main),
            "agy-hub.json"
        );
        assert_eq!(
            state_file_name(Role::Account, &AccountKey::Main),
            "agy-account-hub.json"
        );

        let sb1 = AccountKey::Sandbox("sb-alpha".into());
        let sb2 = AccountKey::Sandbox("sb-beta".into());
        assert_eq!(
            state_file_name(Role::Chat, &sb1),
            "agy-hub-chat-sb-alpha.json"
        );
        assert_eq!(
            state_file_name(Role::Account, &sb1),
            "agy-hub-account-sb-alpha.json"
        );
        assert_ne!(
            state_file_name(Role::Account, &sb1),
            state_file_name(Role::Account, &sb2)
        );

        // Giải ngược tên file khớp chính xác (Role, AccountKey)
        for (role, key) in [
            (Role::Chat, AccountKey::Main),
            (Role::Account, AccountKey::Main),
            (Role::Chat, sb1.clone()),
            (Role::Account, sb1),
            (Role::Chat, sb2.clone()),
            (Role::Account, sb2),
        ] {
            let name = state_file_name(role, &key);
            assert_eq!(parse_state_file_name(&name), Some((role, key)));
        }

        // Bỏ qua file lạ hoặc id không hợp lệ
        assert_eq!(parse_state_file_name("agy-hub.log"), None);
        assert_eq!(parse_state_file_name("agy-hub-chat-INVALID.json"), None);
        assert_eq!(parse_state_file_name("agy-hub-account-../x.json"), None);
    }

    #[test]
    fn state_files_store_and_clear_independently_by_account() {
        let dir = temp_dir("state");
        let sb1 = AccountKey::Sandbox("sb-one".into());
        let sb2 = AccountKey::Sandbox("sb-two".into());

        record_state_in(&dir, Role::Account, &AccountKey::Main, 1001, 41001);
        record_state_in(&dir, Role::Account, &sb1, 2001, 42001);
        record_state_in(&dir, Role::Chat, &sb1, 2002, 42002);
        record_state_in(&dir, Role::Account, &sb2, 3001, 43001);

        assert_eq!(
            read_state_in(&dir, Role::Account, &AccountKey::Main),
            Some((1001, 41001))
        );
        assert_eq!(
            read_state_in(&dir, Role::Account, &sb1),
            Some((2001, 42001))
        );
        assert_eq!(read_state_in(&dir, Role::Chat, &sb1), Some((2002, 42002)));
        assert_eq!(
            read_state_in(&dir, Role::Account, &sb2),
            Some((3001, 43001))
        );

        let entries = list_state_entries_in(&dir);
        assert_eq!(entries.len(), 4);

        // Xóa một slot của sb1 không ảnh hưởng slot khác hay sb2/Main
        clear_state_in(&dir, Role::Account, &sb1);
        assert_eq!(read_state_in(&dir, Role::Account, &sb1), None);
        assert_eq!(read_state_in(&dir, Role::Chat, &sb1), Some((2002, 42002)));
        assert_eq!(
            read_state_in(&dir, Role::Account, &sb2),
            Some((3001, 43001))
        );
        assert_eq!(
            read_state_in(&dir, Role::Account, &AccountKey::Main),
            Some((1001, 41001))
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn adopt_token_handles_sandbox_pid_namespace_and_main_pid_match() {
        let info = json!({
            "pid": 2,
            "httpPort": 45123,
            "csrfToken": "deadbeef1234",
        });
        let sb = AccountKey::Sandbox("sb-ns".into());
        // Sandbox: pid trong namespace (2) khác host pid (99123) vẫn nhận nếu cổng khớp
        assert_eq!(
            extract_adopted_token(&info, &sb, 99123, 45123),
            Some("deadbeef1234".to_string())
        );
        // Sai cổng thì từ chối
        assert_eq!(extract_adopted_token(&info, &sb, 99123, 49999), None);

        // Main: bắt buộc khớp đúng pid
        assert_eq!(
            extract_adopted_token(&info, &AccountKey::Main, 99123, 45123),
            None
        );
        assert_eq!(
            extract_adopted_token(&info, &AccountKey::Main, 2, 45123),
            Some("deadbeef1234".to_string())
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn own_process_is_not_a_hub() {
        assert!(!is_hub_command(std::process::id(), 1));
        assert!(process_command(std::process::id()).is_some());
    }
}
