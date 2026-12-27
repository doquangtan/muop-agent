//! Phiên D-Bus + keyring riêng cho từng tài khoản `agy` chạy trong sandbox `bwrap`.
//!
//! Vì sao: `agy` ngoài sandbox (Main) lưu token OAuth trong keyring hệ thống qua D-Bus Secret Service,
//! nên hub của nó có "unified session". Trong sandbox ta chặn D-Bus của host (`--tmpfs /run/user/<uid>`),
//! agy rơi về file token và hub trả `token source is not a unified session`. Giải pháp: mỗi tài khoản
//! sandbox có MỘT bus riêng + MỘT `gnome-keyring-daemon` riêng, chạy NGOÀI sandbox, rồi bind socket bus
//! đó vào `/run/user/<uid>/bus` của mọi tiến trình agy của tài khoản (terminal đăng nhập, ACP, hub, lượt
//! chat; xem `bwrap.rs`). Token được ghi vào keyring nằm trong HOME riêng của tài khoản.
//!
//! Bố cục trên đĩa (đều dưới `<app_data_dir>/agy-sandboxes/<id>/`):
//! - `run/bus`: socket của `dbus-daemon --session` riêng (thư mục `run` quyền `0700`).
//! - `run/session.json`: pid hai daemon + địa chỉ bus, để nhận lại sau khi server restart.
//! - `run/dbus.log`, `run/keyring.log`: nhật ký daemon (ghi đè mỗi lần khởi động).
//! - `home/.local/share/keyrings/login.keyring`: keyring (mật khẩu rỗng, tạo bằng `--login`).
//!
//! Quy tắc an toàn:
//! - KHÔNG BAO GIỜ chạm D-Bus phiên của người dùng: daemon chạy với `env_clear()`, `HOME` và
//!   `XDG_RUNTIME_DIR` trỏ vào profile, `DBUS_SESSION_BUS_ADDRESS` là bus riêng.
//! - Chỉ dừng một pid khi `/proc/<pid>` đúng là daemon ta đã khởi động (tên lệnh và `starttime` ghi
//!   trong `session.json`), nên pid bị tái sử dụng không bao giờ bị giết nhầm.
//! - Thiếu `dbus-daemon`/`gnome-keyring-daemon`: trả lỗi tiếng Việt; caller (bwrap) rơi về hành vi cũ
//!   (không keyring, token trong file) chứ không làm hỏng đường ACP.
//! - Daemon sống qua restart server (như hub). Việc dừng do caller quyết định: [`stop_session`] khi xóa
//!   tài khoản, [`stop_all_sessions`] khi server tắt hẳn.

use super::profile::SandboxProfile;
use std::path::{Path, PathBuf};

/// Tên công cụ `dbus-daemon` dùng khi dò qua [`crate::infra::tools`].
pub const DBUS_TOOL: &str = "dbus-daemon";
/// Tên công cụ `gnome-keyring-daemon` dùng khi dò qua [`crate::infra::tools`].
pub const KEYRING_TOOL: &str = "gnome-keyring-daemon";
/// Tên file trạng thái trong `run/`.
pub const STATE_FILE: &str = "session.json";

/// Một phiên D-Bus + keyring đang chạy của một tài khoản sandbox.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KeyringSession {
    /// Socket bus trên host (`<profile>/run/bus`); bind vào `/run/user/<uid>/bus` trong sandbox.
    pub bus_socket: PathBuf,
    /// Địa chỉ bus trên host (`unix:path=...`, đã escape theo đặc tả D-Bus).
    pub address: String,
    /// Pid thật (trên host) của `dbus-daemon`.
    pub dbus_pid: u32,
    /// Pid thật (trên host) của `gnome-keyring-daemon`.
    pub keyring_pid: u32,
}

/// Đường dẫn hai công cụ cần có để dựng phiên (tách ra để test không phụ thuộc máy).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct KeyringTools {
    pub dbus_daemon: Option<PathBuf>,
    pub keyring_daemon: Option<PathBuf>,
}

impl KeyringTools {
    /// Dò hai công cụ bằng [`crate::infra::tools`] (không hardcode đường dẫn).
    pub fn detect() -> Self {
        Self {
            dbus_daemon: crate::infra::tools::resolve(DBUS_TOOL),
            keyring_daemon: crate::infra::tools::resolve(KEYRING_TOOL),
        }
    }

    /// Trả cả hai đường dẫn, hoặc lỗi tiếng Việt liệt kê công cụ còn thiếu.
    pub fn require(&self) -> Result<(PathBuf, PathBuf), String> {
        match (&self.dbus_daemon, &self.keyring_daemon) {
            (Some(d), Some(k)) => Ok((d.clone(), k.clone())),
            (d, k) => {
                let mut missing = Vec::new();
                if d.is_none() {
                    missing.push(DBUS_TOOL);
                }
                if k.is_none() {
                    missing.push(KEYRING_TOOL);
                }
                Err(format!("Không tìm thấy {}", missing.join(", ")))
            }
        }
    }
}

/// Escape một đường dẫn để đặt trong địa chỉ D-Bus `unix:path=...` (byte ngoài tập an toàn thành `%hh`).
pub fn dbus_escape(path: &str) -> String {
    let mut out = String::with_capacity(path.len());
    for b in path.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'/' | b'.' | b'\\') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02x}"));
        }
    }
    out
}

/// Địa chỉ bus trên host cho socket của profile.
pub fn bus_address(profile: &SandboxProfile) -> String {
    format!(
        "unix:path={}",
        dbus_escape(&profile.bus_socket().to_string_lossy())
    )
}

/// Đã có phiên chạy và nhận lại được cho tài khoản này chưa (không khởi động gì, không có tác dụng phụ).
pub fn keyring_ready(profile: &SandboxProfile) -> bool {
    imp::adopt(profile).is_some()
}

/// Bảo đảm tài khoản có phiên D-Bus + keyring riêng: nhận lại nếu đang chạy, nếu không thì khởi động.
///
/// Chạy NGOÀI sandbox. Có thể chặn tới vài giây ở lần khởi động đầu; lần sau chỉ kiểm `/proc`.
/// Lỗi (thiếu công cụ, daemon không lên) được trả về để caller rơi về chế độ không keyring.
pub fn ensure_session(profile: &SandboxProfile) -> Result<KeyringSession, String> {
    ensure_session_with(profile, &KeyringTools::detect())
}

/// Như [`ensure_session`] nhưng với công cụ do caller chỉ định (dùng cho test).
pub fn ensure_session_with(
    profile: &SandboxProfile,
    tools: &KeyringTools,
) -> Result<KeyringSession, String> {
    imp::ensure(profile, tools)
}

/// Socket bus cần bind cho profile nếu phiên sẵn sàng; lỗi chỉ được ghi log một lần rồi trả `None`.
pub fn bind_socket_for(profile: &SandboxProfile) -> Option<PathBuf> {
    // Bản test không dựng dbus-daemon/gnome-keyring thật: trước đây `cargo test agy_auth` tạo các profile
    // `t4-*` trong thư mục dữ liệu thật và để rò daemon. Test cần phiên thật thì tự gọi `ensure_session_with`.
    #[cfg(test)]
    if !test_support::real_sessions_allowed() {
        return None;
    }
    match ensure_session(profile) {
        Ok(session) => Some(session.bus_socket),
        Err(err) => {
            imp::warn_once(profile.id(), &err);
            None
        }
    }
}

#[cfg(test)]
pub(crate) mod test_support {
    use std::cell::Cell;

    thread_local! {
        static ALLOW_REAL_SESSIONS: Cell<bool> = const { Cell::new(false) };
    }

    /// `wrap_command` có được dựng phiên keyring thật trong luồng test hiện tại không (mặc định không).
    pub(crate) fn real_sessions_allowed() -> bool {
        ALLOW_REAL_SESSIONS.with(Cell::get)
    }

    /// Bật cho luồng hiện tại (chỉ dùng với profile trong thư mục tạm và phải dừng phiên khi xong).
    pub(crate) fn allow_real_sessions(allow: bool) {
        ALLOW_REAL_SESSIONS.with(|c| c.set(allow));
    }
}

/// Dừng phiên của một tài khoản (khi xóa tài khoản). An toàn khi gọi lúc chưa có phiên.
pub fn stop_session(profile: &SandboxProfile) {
    imp::stop(profile);
}

/// Dừng mọi phiên của mọi tài khoản sandbox (khi server tắt hẳn, KHÔNG gọi ở đường restart: hub agy
/// sống qua restart và vẫn cần bus này).
pub fn stop_all_sessions() {
    let root = super::profile::sandboxes_root();
    let Ok(entries) = std::fs::read_dir(&root) else {
        return;
    };
    for entry in entries.flatten() {
        let Some(id) = entry.file_name().to_str().map(str::to_owned) else {
            continue;
        };
        if let Ok(profile) = SandboxProfile::new(id) {
            imp::stop(&profile);
        }
    }
}

#[cfg(target_os = "linux")]
mod imp {
    use super::*;
    use serde::{Deserialize, Serialize};
    use std::collections::{HashMap, HashSet};
    use std::io::Write;
    use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
    use std::os::unix::net::UnixStream;
    use std::os::unix::process::CommandExt;
    use std::process::{Child, Command, Stdio};
    use std::sync::{Arc, Mutex, OnceLock};
    use std::time::{Duration, Instant};

    /// Giới hạn đường dẫn socket Unix là 108 byte (gồm NUL); chừa dư.
    const MAX_SOCKET_PATH: usize = 100;
    /// Thời gian chờ mỗi daemon sẵn sàng.
    const START_TIMEOUT: Duration = Duration::from_secs(8);
    /// Sau một lần khởi động lỗi, không thử lại trong khoảng này (tránh chặn mỗi lần `wrap_command`).
    const FAIL_BACKOFF: Duration = Duration::from_secs(30);
    /// Thời gian chờ daemon thoát sau SIGTERM trước khi SIGKILL.
    const STOP_GRACE: Duration = Duration::from_secs(3);
    const POLL: Duration = Duration::from_millis(25);

    /// Một tiến trình daemon do ta khởi động: pid + thời điểm khởi động (`starttime` trong
    /// `/proc/<pid>/stat`). Cặp này là duy nhất trong đời hệ thống nên pid bị tái sử dụng không bao giờ
    /// bị nhận nhầm. (Không dùng `/proc/<pid>/environ`: `gnome-keyring-daemon` đặt non-dumpable sau khi
    /// mở khóa nên file đó không đọc được.)
    #[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
    pub(super) struct Proc {
        pub(super) pid: u32,
        pub(super) start: u64,
    }

    #[derive(Debug, Serialize, Deserialize)]
    #[serde(rename_all = "camelCase")]
    pub(super) struct SessionState {
        pub(super) dbus: Proc,
        pub(super) keyring: Proc,
        pub(super) address: String,
        pub(super) bus_socket: String,
    }

    type Slot = Arc<Mutex<Option<(Instant, String)>>>;

    pub(super) fn slots() -> &'static Mutex<HashMap<String, Slot>> {
        static SLOTS: OnceLock<Mutex<HashMap<String, Slot>>> = OnceLock::new();
        SLOTS.get_or_init(|| Mutex::new(HashMap::new()))
    }

    fn slot_for(id: &str) -> Slot {
        let mut map = slots().lock().unwrap_or_else(|e| e.into_inner());
        map.entry(id.to_string()).or_default().clone()
    }

    pub(super) fn warn_once(id: &str, err: &str) {
        static SEEN: OnceLock<Mutex<HashSet<String>>> = OnceLock::new();
        let seen = SEEN.get_or_init(|| Mutex::new(HashSet::new()));
        let key = format!("{id}|{err}");
        let first = seen.lock().unwrap_or_else(|e| e.into_inner()).insert(key);
        if first {
            eprintln!(
                "[agy_sandbox] tài khoản {id}: không dựng được keyring riêng, chạy không keyring: {err}"
            );
        }
    }

    fn state_path(profile: &SandboxProfile) -> PathBuf {
        profile.run_dir().join(STATE_FILE)
    }

    fn read_state(profile: &SandboxProfile) -> Option<SessionState> {
        let raw = std::fs::read(state_path(profile)).ok()?;
        serde_json::from_slice(&raw).ok()
    }

    fn write_state(profile: &SandboxProfile, state: &SessionState) -> Result<(), String> {
        let path = state_path(profile);
        let tmp = path.with_extension("json.tmp");
        let body = serde_json::to_vec_pretty(state).map_err(|e| e.to_string())?;
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&tmp)
            .map_err(|e| format!("Không ghi được {}: {e}", tmp.to_string_lossy()))?;
        file.write_all(&body)
            .map_err(|e| format!("Không ghi được {}: {e}", tmp.to_string_lossy()))?;
        drop(file);
        std::fs::rename(&tmp, &path)
            .map_err(|e| format!("Không ghi được {}: {e}", path.to_string_lossy()))
    }

    /// Các tham số dòng lệnh của `pid` (rỗng/zombie/không tồn tại thì `None`).
    fn proc_cmdline(pid: u32) -> Option<Vec<String>> {
        let raw = std::fs::read(format!("/proc/{pid}/cmdline")).ok()?;
        if raw.is_empty() {
            return None;
        }
        Some(
            raw.split(|b| *b == 0)
                .filter(|s| !s.is_empty())
                .map(|s| String::from_utf8_lossy(s).into_owned())
                .collect(),
        )
    }

    /// `starttime` (trường 22 của `/proc/<pid>/stat`, tính bằng tick từ lúc boot).
    pub(super) fn proc_start(pid: u32) -> Option<u64> {
        let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
        // Tên lệnh (trường 2) nằm trong ngoặc và có thể chứa khoảng trắng: cắt sau ngoặc đóng cuối.
        let rest = stat.get(stat.rfind(')')? + 2..)?;
        // `rest` bắt đầu ở trường 3 (state), nên trường 22 là phần tử thứ 19.
        rest.split(' ').nth(19)?.parse().ok()
    }

    /// Ghi nhận tiến trình vừa spawn (đã exec xong khi `spawn()` trả về).
    fn capture(pid: u32) -> Result<Proc, String> {
        proc_start(pid)
            .map(|start| Proc { pid, start })
            .ok_or_else(|| format!("Tiến trình {pid} đã thoát ngay sau khi khởi động"))
    }

    /// `p` còn sống và đúng là tiến trình `exe_name` ta đã khởi động (tên lệnh + `starttime` khớp).
    pub(super) fn alive(p: Proc, exe_name: &str) -> bool {
        if p.pid == 0 || proc_start(p.pid) != Some(p.start) {
            return false;
        }
        proc_cmdline(p.pid)
            .and_then(|cmd| cmd.into_iter().next())
            .and_then(|a| Path::new(&a).file_name().map(|n| n == exe_name))
            .unwrap_or(false)
    }

    fn wait_until(timeout: Duration, mut f: impl FnMut() -> bool) -> bool {
        let end = Instant::now() + timeout;
        loop {
            if f() {
                return true;
            }
            if Instant::now() >= end {
                return false;
            }
            std::thread::sleep(POLL);
        }
    }

    /// SIGTERM, chờ, rồi SIGKILL nếu cần. Không làm gì khi `p` không còn là daemon ta đã khởi động.
    pub(super) fn terminate(p: Proc, exe_name: &str) {
        if !alive(p, exe_name) {
            return;
        }
        // SAFETY: kill chỉ gửi tín hiệu; (pid, starttime) đã được xác minh ở trên.
        unsafe { libc::kill(p.pid as i32, libc::SIGTERM) };
        if wait_until(STOP_GRACE, || !alive(p, exe_name)) {
            return;
        }
        if alive(p, exe_name) {
            // SAFETY: như trên.
            unsafe { libc::kill(p.pid as i32, libc::SIGKILL) };
            wait_until(Duration::from_secs(1), || !alive(p, exe_name));
        }
    }

    fn dbus_name() -> &'static str {
        DBUS_TOOL
    }

    /// Nhận lại phiên đang chạy: file trạng thái hợp lệ, hai daemon đúng (pid + starttime), socket bus còn.
    pub(super) fn adopt(profile: &SandboxProfile) -> Option<KeyringSession> {
        let state = read_state(profile)?;
        let bus = profile.bus_socket();
        if Path::new(&state.bus_socket) != bus {
            return None;
        }
        if !alive(state.dbus, dbus_name()) || !alive(state.keyring, KEYRING_TOOL) {
            return None;
        }
        if !bus.exists() {
            return None;
        }
        Some(KeyringSession {
            bus_socket: bus,
            address: state.address,
            dbus_pid: state.dbus.pid,
            keyring_pid: state.keyring.pid,
        })
    }

    pub(super) fn ensure(
        profile: &SandboxProfile,
        tools: &KeyringTools,
    ) -> Result<KeyringSession, String> {
        if !super::super::is_supported() {
            return Err(super::super::LINUX_ONLY_ERR.to_string());
        }
        if !profile.root_dir().is_dir() {
            return Err(format!(
                "Thư mục sandbox {} chưa được tạo",
                profile.root_dir().to_string_lossy()
            ));
        }
        let slot = slot_for(profile.id());
        let mut last_fail = slot.lock().unwrap_or_else(|e| e.into_inner());

        if let Some(session) = adopt(profile) {
            return Ok(session);
        }
        let (dbus_bin, keyring_bin) = tools.require()?;
        if let Some((at, msg)) = last_fail.as_ref() {
            if at.elapsed() < FAIL_BACKOFF {
                return Err(msg.clone());
            }
        }
        match start(profile, &dbus_bin, &keyring_bin) {
            Ok(session) => {
                *last_fail = None;
                Ok(session)
            }
            Err(err) => {
                *last_fail = Some((Instant::now(), err.clone()));
                Err(err)
            }
        }
    }

    fn start(
        profile: &SandboxProfile,
        dbus_bin: &Path,
        keyring_bin: &Path,
    ) -> Result<KeyringSession, String> {
        let bus = profile.bus_socket();
        if bus.as_os_str().len() > MAX_SOCKET_PATH {
            return Err(format!(
                "Đường dẫn socket D-Bus quá dài ({} byte, tối đa {MAX_SOCKET_PATH}): {}",
                bus.as_os_str().len(),
                bus.to_string_lossy()
            ));
        }
        profile.ensure_dirs()?;
        let run = profile.run_dir();
        std::fs::create_dir_all(&run)
            .map_err(|e| format!("Không tạo được thư mục {}: {e}", run.to_string_lossy()))?;
        std::fs::set_permissions(&run, std::fs::Permissions::from_mode(0o700)).map_err(|e| {
            format!(
                "Không đặt được quyền 0700 cho {}: {e}",
                run.to_string_lossy()
            )
        })?;

        let prior = read_state(profile);
        let reused_dbus = prior
            .as_ref()
            .filter(|p| alive(p.dbus, dbus_name()) && bus.exists())
            .map(|p| p.dbus);
        // Keyring cũ (nếu còn) luôn được dừng: hoặc nó đã chết, hoặc nó gắn với bus không còn dùng.
        if let Some(p) = &prior {
            terminate(p.keyring, KEYRING_TOOL);
            if reused_dbus.is_none() {
                terminate(p.dbus, dbus_name());
            }
        }
        let address = bus_address(profile);
        let dbus = match reused_dbus {
            Some(p) => p,
            None => {
                let _ = std::fs::remove_file(&bus);
                spawn_dbus(profile, dbus_bin, &address)?
            }
        };
        let keyring = match spawn_keyring(profile, keyring_bin, &address) {
            Ok(p) => p,
            Err(err) => {
                if reused_dbus.is_none() {
                    terminate(dbus, dbus_name());
                    let _ = std::fs::remove_file(&bus);
                }
                return Err(err);
            }
        };
        let state = SessionState {
            dbus,
            keyring,
            address: address.clone(),
            bus_socket: bus.to_string_lossy().into_owned(),
        };
        if let Err(err) = write_state(profile, &state) {
            terminate(keyring, KEYRING_TOOL);
            terminate(dbus, dbus_name());
            return Err(err);
        }
        Ok(KeyringSession {
            bus_socket: bus,
            address,
            dbus_pid: dbus.pid,
            keyring_pid: keyring.pid,
        })
    }

    /// Môi trường sạch cho daemon: mọi đường dẫn nằm trong profile, không biến nào của host.
    fn daemon_command(profile: &SandboxProfile, bin: &Path) -> Command {
        let home = profile.home_dir();
        let run = profile.run_dir();
        let mut path_dirs: Vec<PathBuf> = Vec::new();
        if let Some(parent) = bin.parent() {
            path_dirs.push(parent.to_path_buf());
        }
        for d in ["/usr/local/bin", "/usr/bin", "/bin"] {
            let d = PathBuf::from(d);
            if !path_dirs.contains(&d) {
                path_dirs.push(d);
            }
        }
        let mut cmd = Command::new(bin);
        cmd.env_clear();
        cmd.env("HOME", &home);
        cmd.env("XDG_RUNTIME_DIR", &run);
        cmd.env("XDG_DATA_HOME", home.join(".local/share"));
        cmd.env("XDG_CONFIG_HOME", home.join(".config"));
        cmd.env("XDG_CACHE_HOME", home.join(".cache"));
        // Không cho dbus-daemon kích hoạt dịch vụ của hệ thống (tránh khởi động keyring/dconf lạ).
        cmd.env("XDG_DATA_DIRS", run.join("nodata"));
        cmd.env("LANG", "C.UTF-8");
        if let Ok(p) = std::env::join_paths(path_dirs) {
            cmd.env("PATH", p);
        }
        // Daemon sống qua restart server và không dính TTY/tín hiệu của server.
        cmd.process_group(0);
        cmd
    }

    fn open_log(path: &Path) -> Result<std::fs::File, String> {
        std::fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(path)
            .map_err(|e| format!("Không mở được {}: {e}", path.to_string_lossy()))
    }

    fn log_tail(path: &Path) -> String {
        let raw = std::fs::read_to_string(path).unwrap_or_default();
        let trimmed = raw.trim();
        let start = trimmed
            .char_indices()
            .rev()
            .nth(399)
            .map(|(i, _)| i)
            .unwrap_or(0);
        trimmed[start..].replace('\n', " | ")
    }

    /// Thu hồi tiến trình con khi nó thoát (tránh zombie khi server còn chạy).
    fn reap(mut child: Child) {
        std::thread::spawn(move || {
            let _ = child.wait();
        });
    }

    fn spawn_with_logs(
        profile: &SandboxProfile,
        mut cmd: Command,
        log_name: &str,
        stdin: Stdio,
    ) -> Result<(Child, PathBuf), String> {
        let log_path = profile.run_dir().join(log_name);
        let log = open_log(&log_path)?;
        let log_err = log
            .try_clone()
            .map_err(|e| format!("Không nhân đôi {}: {e}", log_path.to_string_lossy()))?;
        cmd.stdin(stdin).stdout(log).stderr(log_err);
        let child = cmd.spawn().map_err(|e| {
            format!(
                "Không chạy được {}: {e}",
                cmd.get_program().to_string_lossy()
            )
        })?;
        Ok((child, log_path))
    }

    fn spawn_dbus(profile: &SandboxProfile, bin: &Path, address: &str) -> Result<Proc, String> {
        let mut cmd = daemon_command(profile, bin);
        cmd.args(["--session", "--nofork"]);
        cmd.arg(format!("--address={address}"));
        let (child, log_path) = spawn_with_logs(profile, cmd, "dbus.log", Stdio::null())?;
        let captured = capture(child.id());
        reap(child);
        let bus = profile.bus_socket();
        let proc = captured.map_err(|e| format!("dbus-daemon: {e}: {}", log_tail(&log_path)))?;
        let ok = wait_until(START_TIMEOUT, || {
            !alive(proc, dbus_name()) || UnixStream::connect(&bus).is_ok()
        });
        if !ok || !alive(proc, dbus_name()) || UnixStream::connect(&bus).is_err() {
            terminate(proc, dbus_name());
            let _ = std::fs::remove_file(&bus);
            return Err(format!(
                "dbus-daemon của tài khoản {} không khởi động được: {}",
                profile.id(),
                log_tail(&log_path)
            ));
        }
        Ok(proc)
    }

    /// Khởi động `gnome-keyring-daemon` và đưa collection `login` vào trạng thái mở khóa:
    /// 1. `--login --foreground`: đọc mật khẩu rỗng từ stdin, tạo/mở khóa keyring `login`. Chế độ này
    ///    CHƯA đăng ký `org.freedesktop.secrets` lên bus.
    /// 2. `--start --components=secrets`: khởi tạo daemon đang chạy, nó chiếm `org.freedesktop.secrets`
    ///    (không có bước này agy không thấy Secret Service, trừ khi nhờ D-Bus activation mà ta đã tắt).
    fn spawn_keyring(profile: &SandboxProfile, bin: &Path, address: &str) -> Result<Proc, String> {
        let mut cmd = daemon_command(profile, bin);
        cmd.env("DBUS_SESSION_BUS_ADDRESS", address);
        cmd.args(["--login", "--foreground", "--components=secrets"]);
        let (mut child, log_path) = spawn_with_logs(profile, cmd, "keyring.log", Stdio::piped())?;
        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(b"\n");
        }
        let captured = capture(child.id());
        reap(child);
        let proc =
            captured.map_err(|e| format!("gnome-keyring-daemon: {e}: {}", log_tail(&log_path)))?;

        let fail = |why: &str| {
            terminate(proc, KEYRING_TOOL);
            format!(
                "gnome-keyring-daemon của tài khoản {} {why}: {}",
                profile.id(),
                log_tail(&log_path)
            )
        };
        let control = profile.run_dir().join("keyring/control");
        let listening = wait_until(START_TIMEOUT, || {
            !alive(proc, KEYRING_TOOL) || UnixStream::connect(&control).is_ok()
        });
        if !listening || !alive(proc, KEYRING_TOOL) {
            return Err(fail("không khởi động được"));
        }
        if let Err(err) = initialize_secrets(profile, bin, address) {
            return Err(fail(&format!("không khởi tạo được Secret Service ({err})")));
        }
        let keyring_file = profile
            .home_dir()
            .join(".local/share/keyrings/login.keyring");
        let ready = wait_until(START_TIMEOUT, || {
            !alive(proc, KEYRING_TOOL) || (keyring_file.exists() && secrets_name_owned(address))
        });
        if !ready || !alive(proc, KEYRING_TOOL) || !secrets_name_owned(address) {
            return Err(fail("không sẵn sàng"));
        }
        Ok(proc)
    }

    /// Chạy `gnome-keyring-daemon --start --components=secrets` (lệnh ngắn, tự thoát) để daemon đang chạy
    /// chiếm `org.freedesktop.secrets`. Lệnh trợ giúp này là của riêng ta nên được phép dừng khi quá hạn.
    fn initialize_secrets(
        profile: &SandboxProfile,
        bin: &Path,
        address: &str,
    ) -> Result<(), String> {
        let mut cmd = daemon_command(profile, bin);
        cmd.env("DBUS_SESSION_BUS_ADDRESS", address);
        cmd.args(["--start", "--components=secrets"]);
        let (mut child, log_path) =
            spawn_with_logs(profile, cmd, "keyring-start.log", Stdio::null())?;
        let end = Instant::now() + START_TIMEOUT;
        loop {
            match child.try_wait() {
                Ok(Some(status)) if status.success() => return Ok(()),
                Ok(Some(status)) => {
                    return Err(format!("mã thoát {status}: {}", log_tail(&log_path)));
                }
                Ok(None) if Instant::now() >= end => {
                    let _ = child.kill();
                    let _ = child.wait();
                    return Err("quá thời gian chờ".to_string());
                }
                Ok(None) => std::thread::sleep(POLL),
                Err(e) => return Err(e.to_string()),
            }
        }
    }

    /// Dịch vụ `org.freedesktop.secrets` đã có chủ trên bus (kiểm bằng một lệnh gọi D-Bus thật).
    fn secrets_name_owned(address: &str) -> bool {
        let Ok(builder) = zbus::blocking::connection::Builder::address(address) else {
            return false;
        };
        let Ok(conn) = builder.build() else {
            return false;
        };
        let Ok(proxy) = zbus::blocking::fdo::DBusProxy::new(&conn) else {
            return false;
        };
        let Ok(name) = zbus::names::BusName::try_from("org.freedesktop.secrets") else {
            return false;
        };
        proxy.name_has_owner(name).unwrap_or(false)
    }

    pub(super) fn stop(profile: &SandboxProfile) {
        if let Some(state) = read_state(profile) {
            terminate(state.keyring, KEYRING_TOOL);
            terminate(state.dbus, dbus_name());
        }
        let _ = std::fs::remove_file(state_path(profile));
        let _ = std::fs::remove_file(profile.bus_socket());
        if let Ok(mut map) = slots().lock() {
            map.remove(profile.id());
        }
    }
}

#[cfg(not(target_os = "linux"))]
mod imp {
    use super::*;

    pub(super) fn adopt(_profile: &SandboxProfile) -> Option<KeyringSession> {
        None
    }

    pub(super) fn ensure(
        _profile: &SandboxProfile,
        _tools: &KeyringTools,
    ) -> Result<KeyringSession, String> {
        Err(super::super::LINUX_ONLY_ERR.to_string())
    }

    pub(super) fn warn_once(_id: &str, _err: &str) {}

    pub(super) fn stop(_profile: &SandboxProfile) {}
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::*;
    use std::os::unix::process::CommandExt;

    /// Thư mục tạm ngắn (socket Unix giới hạn 108 byte) và dọn bằng pid cụ thể khi xong.
    struct Fixture {
        base: PathBuf,
        profile: SandboxProfile,
    }

    impl Fixture {
        fn new(create_dirs: bool) -> Self {
            let tag = uuid::Uuid::new_v4().simple().to_string();
            let base = std::env::temp_dir().join(format!("mkr-{}", &tag[..8]));
            let profile = SandboxProfile::with_base_dir(
                "kr-test",
                base.join("agy-sandboxes"),
                PathBuf::from("/home/tester"),
            )
            .expect("profile hợp lệ");
            if create_dirs {
                profile.ensure_dirs().expect("tạo profile tạm");
            }
            Self { base, profile }
        }

        fn real_tools() -> Option<KeyringTools> {
            let tools = KeyringTools::detect();
            tools.require().ok().map(|_| tools)
        }
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            stop_session(&self.profile);
            let _ = std::fs::remove_dir_all(&self.base);
        }
    }

    fn pid_alive(pid: u32) -> bool {
        std::path::Path::new(&format!("/proc/{pid}")).exists()
            && std::fs::read(format!("/proc/{pid}/cmdline"))
                .map(|c| !c.is_empty())
                .unwrap_or(false)
    }

    /// Proc thật (pid + starttime hiện tại) của một tiến trình bất kỳ đang chạy.
    fn real_proc(pid: u32) -> imp::Proc {
        imp::Proc {
            pid,
            start: imp::proc_start(pid).expect("starttime"),
        }
    }

    fn write_fake_state(profile: &SandboxProfile, dbus: imp::Proc, keyring: imp::Proc) {
        let run = profile.run_dir();
        std::fs::create_dir_all(&run).unwrap();
        let body = serde_json::json!({
            "dbus": { "pid": dbus.pid, "start": dbus.start },
            "keyring": { "pid": keyring.pid, "start": keyring.start },
            "address": bus_address(profile),
            "busSocket": profile.bus_socket().to_string_lossy(),
        });
        std::fs::write(run.join(STATE_FILE), body.to_string()).unwrap();
    }

    #[test]
    fn dbus_escape_keeps_safe_bytes_and_escapes_the_rest() {
        assert_eq!(dbus_escape("/a/b-c_d.e"), "/a/b-c_d.e");
        assert_eq!(dbus_escape("/a b,c=d%"), "/a%20b%2cc%3dd%25");
        assert_eq!(dbus_escape("/tà"), "/t%c3%a0");
    }

    #[test]
    fn address_points_into_profile_run_dir() {
        let fx = Fixture::new(false);
        let addr = bus_address(&fx.profile);
        assert!(addr.starts_with("unix:path="));
        assert!(addr.ends_with("/agy-sandboxes/kr-test/run/bus"));
    }

    #[test]
    fn missing_tools_return_vietnamese_error_and_do_not_touch_disk() {
        let fx = Fixture::new(true);
        let both = ensure_session_with(&fx.profile, &KeyringTools::default())
            .expect_err("thiếu cả hai công cụ phải trả Err");
        assert_eq!(both, "Không tìm thấy dbus-daemon, gnome-keyring-daemon");

        let only_keyring = KeyringTools {
            dbus_daemon: Some(PathBuf::from("/usr/bin/dbus-daemon")),
            keyring_daemon: None,
        };
        let err = ensure_session_with(&fx.profile, &only_keyring).expect_err("thiếu keyring");
        assert_eq!(err, "Không tìm thấy gnome-keyring-daemon");

        assert!(
            !fx.profile.run_dir().exists(),
            "không được tạo run/ khi thiếu công cụ"
        );
        assert!(!keyring_ready(&fx.profile));
    }

    #[test]
    fn ensure_requires_existing_profile_dir() {
        let fx = Fixture::new(false);
        let tools = KeyringTools {
            dbus_daemon: Some(PathBuf::from("/bin/true")),
            keyring_daemon: Some(PathBuf::from("/bin/true")),
        };
        let err = ensure_session_with(&fx.profile, &tools).expect_err("profile chưa tạo");
        assert!(err.contains("chưa được tạo"), "{err}");
        assert!(!fx.base.exists());
    }

    #[test]
    fn overlong_socket_path_is_rejected_before_spawning() {
        let tag = "x".repeat(60);
        let base = std::env::temp_dir().join(format!("mkr-long-{tag}"));
        let profile = SandboxProfile::with_base_dir(
            "kr-long",
            base.join("agy-sandboxes"),
            PathBuf::from("/home/tester"),
        )
        .unwrap();
        profile.ensure_dirs().unwrap();
        let tools = KeyringTools {
            dbus_daemon: Some(PathBuf::from("/bin/true")),
            keyring_daemon: Some(PathBuf::from("/bin/true")),
        };
        let err = ensure_session_with(&profile, &tools).expect_err("đường dẫn quá dài");
        assert!(err.contains("quá dài"), "{err}");
        stop_session(&profile);
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn foreign_pids_are_never_adopted_or_killed() {
        let fx = Fixture::new(true);
        // Tiến trình không liên quan: chính test này và một `sleep`.
        let mut sleeper = std::process::Command::new("sleep")
            .arg("60")
            .process_group(0)
            .spawn()
            .expect("chạy sleep");
        write_fake_state(
            &fx.profile,
            real_proc(std::process::id()),
            real_proc(sleeper.id()),
        );
        assert!(
            !keyring_ready(&fx.profile),
            "pid lạ không được nhận là phiên"
        );

        stop_session(&fx.profile);
        assert!(
            sleeper.try_wait().expect("try_wait").is_none(),
            "stop_session đã giết một tiến trình không phải daemon của profile"
        );
        assert!(
            !fx.profile.run_dir().join(STATE_FILE).exists(),
            "file trạng thái phải được xóa"
        );
        let _ = sleeper.kill();
        let _ = sleeper.wait();
    }

    #[test]
    fn alive_requires_matching_name_and_starttime() {
        let mut sleeper = std::process::Command::new("sleep")
            .arg("60")
            .process_group(0)
            .spawn()
            .expect("chạy sleep");
        let good = real_proc(sleeper.id());
        assert!(imp::alive(good, "sleep"));
        // Sai tên lệnh: không phải daemon ta tìm
        assert!(!imp::alive(good, DBUS_TOOL));
        assert!(!imp::alive(good, KEYRING_TOOL));
        // Sai starttime (pid bị tái sử dụng bởi tiến trình khác): không nhận
        assert!(!imp::alive(
            imp::Proc {
                start: good.start + 1,
                ..good
            },
            "sleep"
        ));
        // terminate không động vào tiến trình sai tên
        imp::terminate(good, DBUS_TOOL);
        assert!(sleeper.try_wait().expect("try_wait").is_none());
        // Pid 0 và pid không tồn tại
        assert!(!imp::alive(imp::Proc { pid: 0, start: 1 }, "sleep"));
        let _ = sleeper.kill();
        let _ = sleeper.wait();
        assert!(!imp::alive(good, "sleep"), "tiến trình đã thoát");
    }

    #[test]
    fn real_session_lifecycle_adopt_restart_and_stop() {
        let Some(tools) = Fixture::real_tools() else {
            eprintln!("bỏ qua: máy không có dbus-daemon/gnome-keyring-daemon");
            return;
        };
        let fx = Fixture::new(true);
        assert!(!keyring_ready(&fx.profile));

        let first = ensure_session_with(&fx.profile, &tools).expect("dựng phiên");
        assert!(keyring_ready(&fx.profile));
        assert_eq!(first.bus_socket, fx.profile.bus_socket());
        assert!(first.bus_socket.exists());
        assert!(pid_alive(first.dbus_pid) && pid_alive(first.keyring_pid));
        // Keyring nằm trong HOME riêng của profile.
        assert!(fx
            .profile
            .home_dir()
            .join(".local/share/keyrings/login.keyring")
            .exists());
        // Quyền thư mục run là 0700.
        let mode = std::fs::metadata(fx.profile.run_dir())
            .unwrap()
            .permissions();
        assert_eq!(
            std::os::unix::fs::PermissionsExt::mode(&mode) & 0o777,
            0o700
        );

        // "Server restart": quên trạng thái trong bộ nhớ, phiên vẫn được nhận lại từ file + /proc.
        imp::slots().lock().unwrap().clear();
        let again = ensure_session_with(&fx.profile, &tools).expect("nhận lại phiên");
        assert_eq!(
            again, first,
            "phải nhận lại đúng daemon cũ, không khởi động mới"
        );

        // dbus-daemon chết: phiên được dựng lại cả hai.
        imp::terminate(real_proc(first.dbus_pid), DBUS_TOOL);
        assert!(!keyring_ready(&fx.profile));
        let rebuilt = ensure_session_with(&fx.profile, &tools).expect("dựng lại phiên");
        assert!(keyring_ready(&fx.profile));
        assert_ne!(rebuilt.dbus_pid, first.dbus_pid);
        assert!(!pid_alive(first.keyring_pid), "keyring cũ phải bị dừng");

        // Xóa tài khoản: dừng hẳn.
        stop_session(&fx.profile);
        assert!(!keyring_ready(&fx.profile));
        assert!(!pid_alive(rebuilt.dbus_pid) && !pid_alive(rebuilt.keyring_pid));
        assert!(!fx.profile.bus_socket().exists());
    }

    #[test]
    fn stop_session_without_session_is_noop() {
        let fx = Fixture::new(true);
        stop_session(&fx.profile);
        assert!(fx.profile.home_dir().exists());
    }
}
