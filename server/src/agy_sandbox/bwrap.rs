//! Dựng danh sách đối số và lệnh `bwrap` (bubblewrap) để chạy `agy` trong sandbox theo tài khoản.
//!
//! Các quyết định kỹ thuật bám theo bảng kiểm chứng ở `docs/handoff/8.31-agy-sandbox-bwrap.md`:
//! - Gắn `--ro-bind / /` làm gốc chỉ đọc (giữ `/usr`, `/etc`, `/sys`, `/opt`, `/run/systemd/resolve`
//!   cho DNS) rồi phủ `--dev /dev`, `--dev-bind-try /dev/shm /dev/shm`, `--proc /proc`, `--tmpfs /tmp`.
//! - Phủ `--tmpfs /run/user/<uid>` để chặn D-Bus (`/run/user/<uid>/bus`) và keyring host. Khi phiên
//!   D-Bus + keyring RIÊNG của tài khoản sẵn sàng (`keyring.rs`), bind socket bus của profile vào
//!   `/run/user/<uid>/bus` và đặt `DBUS_SESSION_BUS_ADDRESS` tương ứng (mọi lệnh, kể cả hub). Không bao
//!   giờ bind bus thật của host. Không dựng được phiên thì rơi về token trong file như trước.
//! - Gắn `--bind <profile.home_dir()> <host_home>` để tách biệt dữ liệu đăng nhập.
//!   Chỉ gắn lại các cây công cụ và cache đã duyệt trong HOME.
//! - Không dùng `--unshare-net` (mạng dùng chung cho `127.0.0.1:8787`, hub và OAuth).
//! - Không dùng `--new-session` (tạo session mới đổi pgid làm trượt `killpg` và hỏng TTY).
//! - Không đẩy bí mật (như `ANTIGRAVITY_SERVER_CSRF_TOKEN`) qua `--setenv` để tránh lộ trên
//!   `/proc/<pid>/cmdline`; dùng `Command::env_clear()` kèm danh sách env chọn lọc.

use super::profile::SandboxProfile;
use crate::infra::tools;
use std::collections::{BTreeMap, HashSet};
use std::ffi::OsStr;
use std::path::{Path, PathBuf};
use std::process::Command;

/// Tên công cụ `bwrap` dùng khi dò qua [`crate::infra::tools`].
pub const BWRAP_TOOL: &str = "bwrap";

/// Các cây toolchain chia sẻ đọc-ghi với host. Không mở cả .cache hoặc .config.
const DEFAULT_TOOLCHAIN_REL_DIRS: &[&str] = &[
    ".cargo",
    ".rustup",
    ".pub-cache",
    "flutter",
    ".nvm",
    "go",
    ".gradle",
    "Android",
    ".cache/pub",
    ".npm",
    ".config/flutter",
    ".dart-tool",
    ".dartServer",
    ".android",
];

const PRIVATE_HOME_PATHS: &[&str] = &[
    ".ssh",
    ".git-credentials",
    ".config/git",
    ".config/gh",
    ".gemini",
    ".claude",
    ".claude.json",
    ".codex",
];

const INHERITED_TOOLCHAIN_ENV: &[&str] = &[
    "PUB_CACHE",
    "FLUTTER_ROOT",
    "CARGO_HOME",
    "RUSTUP_HOME",
    "GOPATH",
    "GOROOT",
    "NVM_DIR",
    "NVM_BIN",
    "ANDROID_HOME",
    "ANDROID_SDK_ROOT",
    "JAVA_HOME",
    "GRADLE_USER_HOME",
    "XDG_CACHE_HOME",
    "XDG_CONFIG_HOME",
];

/// Biến môi trường an toàn được giữ từ host khi không chỉ định khác.
const INHERITED_SAFE_ENV: &[&str] = &[
    "LANG",
    "LC_ALL",
    "LC_CTYPE",
    "TERM",
    "COLORTERM",
    "TZ",
    "HTTP_PROXY",
    "HTTPS_PROXY",
    "NO_PROXY",
    "http_proxy",
    "https_proxy",
    "no_proxy",
];

/// Biến đánh dấu và biến hub luôn được giữ lại từ host (và cho phép `extra_env` ghi đè).
const INHERITED_HUB_ENV: &[&str] = &[crate::agy_auth::host::MARK_ENV, "AGY_ENABLE_HUB"];

/// Cấu hình gắn socket X11 cho trình duyệt có cửa sổ trong sandbox.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct X11Bind {
    pub display: String,
    pub xauthority: Option<PathBuf>,
}

/// Cấu hình gắn socket Wayland cho trình duyệt có cửa sổ trong sandbox.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WaylandBind {
    pub runtime_dir: PathBuf,
    pub display: String,
}

/// Đặc tả toàn bộ tài nguyên cần gắn vào sandbox `bwrap`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BindSpec {
    /// Gắn `--die-with-parent` (nên bật cho tiến trình theo lượt; tắt cho hub cần sống qua restart).
    pub die_with_parent: bool,
    /// UID của user trên host để phủ `--tmpfs /run/user/<uid>` chặn D-Bus/keyring.
    pub uid: Option<u32>,
    /// Danh sách thư mục project gắn đọc-ghi (`--bind`) ở đúng đường dẫn tuyệt đối.
    pub project_dirs: Vec<PathBuf>,
    /// Đường dẫn đọc-ghi bổ sung (`--bind-try`), ví dụ cache cần ghi khi build.
    pub extra_rw_binds: Vec<PathBuf>,
    /// Đường dẫn binary `agy` đã dò được, gắn chỉ đọc (`--ro-bind`) sang đúng đường dẫn đó.
    pub agy_bin: Option<PathBuf>,
    /// Đường dẫn binary CLI tổng quát (ví dụ `claude`, bản đã `canonicalize` của `codex`), gắn chỉ đọc
    /// (`--ro-bind`) sang đúng đường dẫn đó và đưa thư mục chứa nó vào `PATH`.
    pub cli_bin: Option<PathBuf>,
    /// Đường dẫn binary `muop-agent-server` (MCP), gắn chỉ đọc (`--ro-bind-try`) nếu ngoài project.
    pub mcp_server_bin: Option<PathBuf>,
    /// Gắn chỉ đọc `~/.gitconfig` để `git` trong sandbox nhận đúng danh tính commit.
    pub bind_gitconfig: bool,
    /// Các đường dẫn chỉ đọc bổ sung (`--ro-bind-try`), ví dụ thư mục PATH ngoài toolchain.
    pub ro_binds: Vec<PathBuf>,
    /// Các đường dẫn chỉ đọc bổ sung thêm (`--ro-bind-try`), ví dụ đích symlink của binary CLI.
    pub extra_ro_binds: Vec<PathBuf>,
    /// Biến môi trường bổ sung đưa vào `Command::env` qua `build_env` (không đưa lên `--setenv`/argv;
    /// caller `extra_env` có thể ghi đè; không bao giờ ghi đè `HOME`).
    pub extra_env: Vec<(String, String)>,
    /// Các biến đánh dấu KHÔNG BÍ MẬT đưa thêm vào `--setenv` trong argv (ví dụ `("MUOP_CLI_HOST", "1")`).
    /// Tuyệt đối không đặt token/secret vào đây vì argv hiển thị trên `/proc/<pid>/cmdline`.
    pub setenv_markers: Vec<(String, String)>,
    /// Kế thừa marker `MUOP_AGY_HOST`, `AGY_ENABLE_HUB` từ env host.
    /// Mặc định `true` để giữ nguyên hành vi agy; các CLI khác (Claude/Codex) đặt `false`.
    pub inherit_agy_env: bool,
    /// Gắn X11 (`/tmp/.X11-unix` + `XAUTHORITY`) khi cần mở trình duyệt có cửa sổ.
    pub x11: Option<X11Bind>,
    /// Gắn Wayland (`<XDG_RUNTIME_DIR>/<WAYLAND_DISPLAY>`) khi cần mở trình duyệt có cửa sổ.
    pub wayland: Option<WaylandBind>,
    /// Gắn socket `SSH_AUTH_SOCK` nếu caller bật chia sẻ ssh-agent.
    pub ssh_auth_sock: Option<PathBuf>,
    /// Thư mục làm việc ban đầu bên trong sandbox (`--chdir`).
    pub chdir: Option<PathBuf>,
    /// Cho phép `wrap_command_with_spec` tự dựng/nhận lại phiên D-Bus + keyring riêng của tài khoản
    /// (mặc định bật). Tắt thì không bind bus nào.
    pub use_keyring: bool,
    /// Socket bus RIÊNG của tài khoản trên host (`<profile>/run/bus`) cần bind vào
    /// `/run/user/<uid>/bus`. Thường do `wrap_command_with_spec` điền từ `keyring::ensure_session`;
    /// đường dẫn nằm ngoài thư mục profile bị bỏ qua (không bao giờ bind bus của host).
    pub dbus_session_socket: Option<PathBuf>,
    /// Thư mục uploads thật của server (tệp/ảnh đính kèm), gắn chỉ đọc vào đúng cùng đường dẫn.
    pub uploads_dir: Option<PathBuf>,
    /// Các thư mục PATH của server và công cụ đã dò, theo thứ tự ưu tiên.
    pub path_dirs: Vec<PathBuf>,
    /// Chia sẻ `~/.git-credentials` và `~/.config/git` chỉ đọc (tùy chọn theo tài khoản, mặc định tắt).
    pub share_git: bool,
    /// Chia sẻ `~/.ssh` chỉ đọc (và socket `SSH_AUTH_SOCK` nếu có) (tùy chọn theo tài khoản, mặc định tắt).
    pub share_ssh: bool,
}

impl Default for BindSpec {
    fn default() -> Self {
        Self {
            die_with_parent: true,
            uid: None,
            project_dirs: Vec::new(),
            extra_rw_binds: Vec::new(),
            agy_bin: None,
            cli_bin: None,
            mcp_server_bin: None,
            bind_gitconfig: true,
            ro_binds: Vec::new(),
            extra_ro_binds: Vec::new(),
            extra_env: Vec::new(),
            setenv_markers: Vec::new(),
            inherit_agy_env: true,
            x11: None,
            wayland: None,
            ssh_auth_sock: None,
            chdir: None,
            use_keyring: true,
            dbus_session_socket: None,
            uploads_dir: None,
            path_dirs: Vec::new(),
            share_git: false,
            share_ssh: false,
        }
    }
}

impl BindSpec {
    /// Dựng [`BindSpec`] từ môi trường host cho một tiến trình trong sandbox (có `--die-with-parent`).
    ///
    /// Nếu `project_dirs` rỗng, tự động lấy thư mục project đang cấu hình (nếu có).
    pub fn for_host(profile: &SandboxProfile, mut project_dirs: Vec<PathBuf>) -> Self {
        if project_dirs.is_empty() {
            if let Some(ws) = crate::setup::workspace_root() {
                project_dirs.push(ws);
            }
        }
        Self {
            die_with_parent: true,
            uid: current_uid(),
            project_dirs,
            agy_bin: crate::infra::tools::resolve("agy"),
            mcp_server_bin: std::env::current_exe().ok(),
            uploads_dir: Some(host_uploads_dir()),
            ..Self::default()
        }
        .with_host_tools(profile, None)
    }

    /// Cùng một danh sách PATH và mount cho hub, ACP, Claude và Codex.
    pub(crate) fn with_host_tools(mut self, profile: &SandboxProfile, cli: Option<&Path>) -> Self {
        let (mut dirs, shell) = tools::sandbox_search_dirs();
        if let Some(bin) = toolchain_env_path("NVM_BIN", profile.host_home()) {
            if tools::is_executable(&bin.join("node")) {
                dirs.push(bin);
            }
        }
        dirs.extend(host_path_dirs(std::env::var_os("PATH").as_deref(), |p| {
            p.is_dir()
        }));
        dirs.extend(shell);
        if let Some(parent) = cli.and_then(Path::parent) {
            dirs.push(parent.to_owned());
        }
        for (key, rel) in [
            ("CARGO_HOME", "bin"),
            ("GOPATH", "bin"),
            ("GOROOT", "bin"),
            ("FLUTTER_ROOT", "bin"),
            ("PUB_CACHE", "bin"),
            ("JAVA_HOME", "bin"),
            ("ANDROID_HOME", "platform-tools"),
            ("ANDROID_SDK_ROOT", "platform-tools"),
        ] {
            if let Some(root) = toolchain_env_path(key, profile.host_home()) {
                dirs.push(root.join(rel));
            }
        }
        let nvm = toolchain_env_path("NVM_DIR", profile.host_home())
            .unwrap_or_else(|| profile.host_home().join(".nvm"));
        self.extra_rw_binds = default_toolchain_rw_dirs(profile.host_home());
        self.path_dirs = tool_path_dirs(profile, dirs, &nvm);
        self.ro_binds = path_ro_binds(&self.path_dirs, profile.host_home(), &self.extra_rw_binds);
        self
    }

    /// Bật chia sẻ git/ssh theo cờ của tài khoản (chỉ bật thêm, không bao giờ tắt cờ caller đã bật).
    /// `ssh_auth_sock` là `SSH_AUTH_SOCK` của server, chỉ dùng khi `share_ssh` bật.
    pub fn apply_sharing(
        &mut self,
        share_git: bool,
        share_ssh: bool,
        ssh_auth_sock: Option<PathBuf>,
    ) {
        self.share_git |= share_git;
        if share_ssh {
            self.share_ssh = true;
            if self.ssh_auth_sock.is_none() {
                self.ssh_auth_sock =
                    ssh_auth_sock.filter(|p| !p.as_os_str().is_empty() && p.is_absolute());
            }
        }
    }

    /// Dựng [`BindSpec`] cho `agy --hub`: không dùng `--die-with-parent` để hub sống qua restart server.
    pub fn for_hub(profile: &SandboxProfile, project_dirs: Vec<PathBuf>) -> Self {
        let mut spec = Self::for_host(profile, project_dirs);
        spec.die_with_parent = false;
        spec
    }

    /// Bật gắn X11 từ `DISPLAY` và `XAUTHORITY` của host (nếu đang có).
    pub fn with_host_x11(mut self) -> Self {
        if let Ok(display) = std::env::var("DISPLAY") {
            let display = display.trim().to_string();
            if !display.is_empty() {
                let xauthority = std::env::var_os("XAUTHORITY")
                    .map(PathBuf::from)
                    .filter(|p| !p.as_os_str().is_empty() && p.is_absolute());
                self.x11 = Some(X11Bind {
                    display,
                    xauthority,
                });
            }
        }
        self
    }

    /// Bật gắn Wayland từ `XDG_RUNTIME_DIR` và `WAYLAND_DISPLAY` của host (nếu đang có).
    pub fn with_host_wayland(mut self) -> Self {
        let runtime_dir = std::env::var_os("XDG_RUNTIME_DIR")
            .map(PathBuf::from)
            .filter(|p| !p.as_os_str().is_empty() && p.is_absolute());
        let display = std::env::var("WAYLAND_DISPLAY")
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        if let (Some(runtime_dir), Some(display)) = (runtime_dir, display) {
            self.wayland = Some(WaylandBind {
                runtime_dir,
                display,
            });
        }
        self
    }

    /// Bật gắn `SSH_AUTH_SOCK` của host (nếu đang có).
    pub fn with_host_ssh_agent(mut self) -> Self {
        self.ssh_auth_sock = std::env::var_os("SSH_AUTH_SOCK")
            .map(PathBuf::from)
            .filter(|p| !p.as_os_str().is_empty() && p.is_absolute());
        self
    }
}

/// Danh sách ứng viên cố định, chưa cấp quyền ghi.
pub fn default_toolchain_dirs(host_home: &Path) -> Vec<PathBuf> {
    DEFAULT_TOOLCHAIN_REL_DIRS
        .iter()
        .map(|rel| host_home.join(rel))
        .collect()
}

/// Chỉ chia sẻ cây thật trong danh sách. Không theo symlink kể cả ở .cache hay
/// .config, vì có thể dẫn tới credential hoặc cả HOME. Cache thiếu dùng HOME riêng.
pub fn default_toolchain_rw_dirs(home: &Path) -> Vec<PathBuf> {
    let Ok(real_home) = home.canonicalize() else {
        return Vec::new();
    };
    if !home.is_absolute() || real_home.parent().is_none() {
        return Vec::new();
    }
    default_toolchain_dirs(home)
        .into_iter()
        .filter(|dir| {
            let rel = dir.strip_prefix(home).expect("đường dẫn tạo từ HOME");
            dir.is_dir()
                && dir
                    .canonicalize()
                    .is_ok_and(|real| real == real_home.join(rel))
        })
        .collect()
}

fn clean_path(path: &Path) -> bool {
    path.is_absolute()
        && !path
            .components()
            .any(|c| c == std::path::Component::ParentDir)
        && path
            .to_str()
            .is_some_and(|s| !s.contains(':') && !s.chars().any(char::is_control))
}

fn private_home_path(path: &Path, home: &Path) -> bool {
    path.strip_prefix(home).is_ok_and(|rel| {
        PRIVATE_HOME_PATHS
            .iter()
            .any(|p| rel.starts_with(p) || Path::new(p).starts_with(rel))
    })
}

/// Không để PATH hoặc một symlink trong bin gắn lại HOME, dữ liệu đăng nhập
/// hay một cây bên ngoài HOME bị che bởi symlink.
pub(crate) fn safe_home_tool(path: &Path, home: &Path) -> bool {
    if !clean_path(path) || !path.starts_with(home) || private_home_path(path, home) {
        return false;
    }
    match (home.canonicalize(), path.canonicalize()) {
        (Ok(root), Ok(real)) => real.starts_with(&root) && !private_home_path(&real, &root),
        _ => false,
    }
}

fn tool_path_dirs(profile: &SandboxProfile, mut dirs: Vec<PathBuf>, nvm: &Path) -> Vec<PathBuf> {
    let home = profile.host_home();
    dirs.extend(
        [
            ".local/bin",
            ".cargo/bin",
            "go/bin",
            "flutter/bin",
            ".pub-cache/bin",
            "Android/Sdk/platform-tools",
            ".npm-global/bin",
            ".local/share/pnpm",
        ]
        .map(|p| home.join(p)),
    );
    let eligible = |dir: &Path| {
        dir.is_dir()
            && is_safe_overlay_path(dir, profile)
            && (!dir.starts_with(home) || safe_home_tool(dir, home))
    };
    let mut seen = HashSet::new();
    dirs.retain(|dir| seen.insert(dir.clone()) && eligible(dir));
    // Cả khi hệ thống có node, bản nvm vẫn có thể cung cấp npm, npx, yarn.
    // Nếu shell đã chọn một bản nvm thì không trộn bin của bản khác.
    if eligible(nvm)
        && !dirs
            .iter()
            .any(|d| d.starts_with(nvm) && tools::is_executable(&d.join("node")))
    {
        if let Some(bin) = tools::nvm_default_bin(nvm).filter(|p| eligible(p)) {
            dirs.push(bin);
        }
    }
    dirs
}

/// Thư mục uploads thật của server (cùng nguồn với `chat::attachments`: `<app_data_dir>/uploads`).
pub fn host_uploads_dir() -> PathBuf {
    crate::infra::paths::app_data_dir().join("uploads")
}

/// Các thư mục trong `PATH` của server: giữ thứ tự, chỉ giữ đường dẫn tuyệt đối thỏa `exists`, bỏ trùng.
pub fn host_path_dirs(host_path: Option<&OsStr>, exists: impl Fn(&Path) -> bool) -> Vec<PathBuf> {
    let Some(raw) = host_path else {
        return Vec::new();
    };
    let mut out: Vec<PathBuf> = Vec::new();
    for dir in std::env::split_paths(raw) {
        if dir.as_os_str().is_empty() || !dir.is_absolute() || !exists(&dir) {
            continue;
        }
        if !out.contains(&dir) {
            out.push(dir);
        }
    }
    out
}

/// Số đích symlink tối đa được theo dõi cho mỗi thư mục `PATH` (tránh bind quá nhiều).
const MAX_SYMLINK_TARGETS_PER_DIR: usize = 64;

/// Các đường dẫn dưới `host_home` cần gắn chỉ đọc để `PATH` dùng được trong sandbox: chính thư mục
/// `PATH` nằm dưới `HOME` (không gắn cả `HOME`) và đích thật của symlink trong đó (ví dụ
/// `~/.local/bin/claude` trỏ vào `~/.local/share/claude/versions/...`), bỏ phần đã nằm trong `existing`.
pub fn path_ro_binds(
    path_dirs: &[PathBuf],
    host_home: &Path,
    existing: &[PathBuf],
) -> Vec<PathBuf> {
    let mut out: Vec<PathBuf> = Vec::new();
    let covered =
        |p: &Path, out: &[PathBuf]| existing.iter().chain(out.iter()).any(|e| p.starts_with(e));
    for dir in path_dirs {
        if !safe_home_tool(dir, host_home)
            || existing.iter().any(|rw| rw.starts_with(dir) && rw != dir)
        {
            continue;
        }
        if !covered(dir, &out) {
            out.push(dir.clone());
        }
        let Ok(entries) = std::fs::read_dir(dir) else {
            continue;
        };
        let mut followed = 0;
        for entry in entries.flatten() {
            if followed >= MAX_SYMLINK_TARGETS_PER_DIR {
                break;
            }
            let is_link = entry.file_type().map(|t| t.is_symlink()).unwrap_or(false);
            if !is_link {
                continue;
            }
            let Ok(real) = std::fs::canonicalize(entry.path()) else {
                continue;
            };
            followed += 1;
            if !covered(&real, &out) && real.is_file() && safe_home_tool(&real, host_home) {
                out.push(real);
            }
        }
    }
    out
}

#[cfg(target_os = "linux")]
pub fn current_uid() -> Option<u32> {
    // SAFETY: getuid không có điều kiện tiền đề và không bao giờ lỗi.
    Some(unsafe { libc::getuid() })
}

#[cfg(not(target_os = "linux"))]
pub fn current_uid() -> Option<u32> {
    None
}

/// Dò đường dẫn `bwrap` bằng [`crate::infra::tools`] (không hardcode đường dẫn cố định).
#[cfg(target_os = "linux")]
pub fn bwrap_bin() -> Result<PathBuf, String> {
    resolve_bwrap_from(crate::infra::tools::resolve(BWRAP_TOOL))
}

#[cfg(not(target_os = "linux"))]
pub fn bwrap_bin() -> Result<PathBuf, String> {
    Err(super::LINUX_ONLY_ERR.to_string())
}

fn resolve_bwrap_from(found: Option<PathBuf>) -> Result<PathBuf, String> {
    found.ok_or_else(|| "Không tìm thấy bwrap".to_string())
}

/// Chuyển đường dẫn thành chuỗi hợp lệ không rỗng và tuyệt đối.
fn valid_abs_str(path: &Path) -> Option<String> {
    if path.as_os_str().is_empty() || !path.is_absolute() {
        return None;
    }
    let s = path.to_string_lossy().into_owned();
    (!s.is_empty()).then_some(s)
}

/// Kiểm tra đường dẫn có an toàn để gắn đè lên `HOME` sandbox hay không:
/// chặn `/` , `host_home`, mọi thư mục cha của `host_home`, thư mục cha của `profile.home_dir()`,
/// và mọi đường dẫn nằm bên trong `profile.root_dir()` (tránh phá vỡ cô lập HOME hoặc lộ sandbox khác).
pub fn is_safe_overlay_path(path: &Path, profile: &SandboxProfile) -> bool {
    if !clean_path(path) || path == Path::new("/") {
        return false;
    }
    let host_home = profile.host_home();
    let sandbox_home = profile.home_dir();
    if host_home.starts_with(path) || sandbox_home.starts_with(path) {
        return false;
    }
    let profiles = profile.root_dir().parent().unwrap_or(profile.root_dir());
    if path.starts_with(profiles) {
        return false;
    }
    // Kiểm tra cả đích thật nếu đường dẫn đi qua symlink.
    if let Ok(real) = path.canonicalize() {
        if real != path
            && (host_home.starts_with(&real)
                || sandbox_home.starts_with(&real)
                || real.starts_with(profiles)
                || private_home_path(&real, host_home))
        {
            return false;
        }
    }
    true
}

/// Đích của socket bus riêng bên trong sandbox: `/run/user/<uid>/bus`.
fn sandbox_bus_dest(uid: u32) -> String {
    format!("/run/user/{uid}/bus")
}

/// Socket bus riêng cần bind (nguồn trên host, đích trong sandbox), nếu hợp lệ.
///
/// Chỉ nhận socket nằm TRONG thư mục profile (không bao giờ bus của host) và khi biết `uid`.
fn private_bus_bind(profile: &SandboxProfile, spec: &BindSpec) -> Option<(String, String)> {
    let sock = spec.dbus_session_socket.as_ref()?;
    let uid = spec.uid?;
    if !sock.starts_with(profile.root_dir()) {
        return None;
    }
    let src = valid_abs_str(sock)?;
    Some((src, sandbox_bus_dest(uid)))
}

/// Hàm thuần dựng mảng đối số truyền cho `bwrap` (không gồm tên binary `bwrap` và phần `-- <cmd>`).
///
/// Thứ tự cờ đảm bảo lớp sau phủ đúng lớp trước:
/// 1. Vòng đời & namespace (`--die-with-parent` nếu bật, `--unshare-pid/ipc/uts`, không `--unshare-net`,
///    không `--new-session`).
/// 2. Hệ thống tệp nền (`--ro-bind / /`, `--dev /dev`, `--dev-bind-try /dev/shm /dev/shm`,
///    `--proc /proc`, `--tmpfs /tmp`, `--tmpfs /run/user/<uid>`, rồi `--bind-try <profile>/run/bus
///    /run/user/<uid>/bus` khi có bus riêng).
/// 3. `HOME` riêng của sandbox (`--bind <profile.home_dir()> <host_home>`).
/// 4. Thư mục project đọc-ghi (`--bind`) và bind rw bổ sung (`--bind-try`).
/// 5. Binary `agy` chỉ đọc (`--ro-bind`), binary MCP (`--ro-bind-try`), `~/.gitconfig`. Toolchain đã gắn đọc-ghi ở bước 4.
/// 6. Socket X11 / Wayland / SSH agent tùy chọn (sau `--tmpfs /tmp` và `--tmpfs /run/user/<uid>`).
/// 7. `--setenv HOME <host_home>` và `--chdir <dir>` (nếu có).
pub fn build_argv(profile: &SandboxProfile, spec: &BindSpec) -> Vec<String> {
    let mut argv: Vec<String> = Vec::with_capacity(48);

    // 1. Vòng đời và namespace (giữ mạng dùng chung, không --new-session để không hỏng TTY/killpg)
    if spec.die_with_parent {
        argv.push("--die-with-parent".to_string());
    }
    argv.push("--unshare-pid".to_string());
    argv.push("--unshare-ipc".to_string());
    argv.push("--unshare-uts".to_string());

    // 2. Hệ thống tệp nền
    argv.extend(["--ro-bind", "/", "/"].into_iter().map(String::from));
    argv.extend(["--dev", "/dev"].into_iter().map(String::from));
    argv.extend(
        ["--dev-bind-try", "/dev/shm", "/dev/shm"]
            .into_iter()
            .map(String::from),
    );
    argv.extend(["--proc", "/proc"].into_iter().map(String::from));
    argv.extend(["--tmpfs", "/tmp"].into_iter().map(String::from));

    // Chặn /run/user/<uid> (D-Bus, keyring host) nhưng giữ nguyên /run/systemd/resolve cho DNS
    if let Some(uid) = spec.uid {
        argv.push("--tmpfs".to_string());
        argv.push(format!("/run/user/{uid}"));
    }

    // Bus D-Bus + keyring RIÊNG của tài khoản (chạy ngoài sandbox), đặt ngay sau tmpfs /run/user/<uid>.
    // `--bind-try`: socket biến mất thì bỏ qua thay vì làm hỏng cả lệnh.
    if let Some((src, dst)) = private_bus_bind(profile, spec) {
        argv.push("--bind-try".to_string());
        argv.push(src);
        argv.push(dst);
    }

    // 3. HOME riêng của tài khoản sandbox, gắn vào đúng đường dẫn HOME thật
    let profile_home = profile.home_dir();
    if let (Some(src), Some(dst)) = (
        valid_abs_str(&profile_home),
        valid_abs_str(profile.host_home()),
    ) {
        argv.push("--bind".to_string());
        argv.push(src);
        argv.push(dst);
    }

    // 4. Các thư mục project đọc-ghi ở đúng đường dẫn tuyệt đối (sau HOME để project dưới HOME vẫn gắn được)
    let mut bound_rw: Vec<PathBuf> = Vec::new();
    let mut seen_rw: HashSet<String> = HashSet::new();
    for dir in &spec.project_dirs {
        if !is_safe_overlay_path(dir, profile) || private_home_path(dir, profile.host_home()) {
            continue;
        }
        if let Some(s) = valid_abs_str(dir) {
            if seen_rw.insert(s.clone()) {
                argv.push("--bind".to_string());
                argv.push(s.clone());
                argv.push(s);
                bound_rw.push(dir.clone());
            }
        }
    }

    for dir in &spec.extra_rw_binds {
        if !is_safe_overlay_path(dir, profile) || private_home_path(dir, profile.host_home()) {
            continue;
        }
        if let Some(s) = valid_abs_str(dir) {
            if seen_rw.insert(s.clone()) {
                argv.push("--bind-try".to_string());
                argv.push(s.clone());
                argv.push(s);
                bound_rw.push(dir.clone());
            }
        }
    }

    // 5. Binary agy/CLI chỉ đọc sang đúng đường dẫn đã dò được
    let mut seen_ro: HashSet<String> = HashSet::new();
    for bin in [&spec.agy_bin, &spec.cli_bin].into_iter().flatten() {
        if is_safe_overlay_path(bin, profile) {
            if let Some(s) = valid_abs_str(bin) {
                if seen_ro.insert(s.clone()) {
                    argv.push("--ro-bind".to_string());
                    argv.push(s.clone());
                    argv.push(s);
                }
            }
        }
    }

    // Binary MCP server (chỉ ro-bind khi không nằm trong thư mục project đang gắn rw)
    if let Some(mcp_bin) = &spec.mcp_server_bin {
        let inside_rw = bound_rw.iter().any(|p| mcp_bin.starts_with(p));
        if !inside_rw && is_safe_overlay_path(mcp_bin, profile) {
            if let Some(s) = valid_abs_str(mcp_bin) {
                if seen_ro.insert(s.clone()) {
                    argv.push("--ro-bind-try".to_string());
                    argv.push(s.clone());
                    argv.push(s);
                }
            }
        }
    }

    // ~/.gitconfig chỉ đọc để git commit có tác giả
    let gitconfig = profile.host_home().join(".gitconfig");
    if spec.bind_gitconfig && is_safe_overlay_path(&gitconfig, profile) {
        if let Some(s) = valid_abs_str(&gitconfig) {
            if seen_ro.insert(s.clone()) {
                argv.push("--ro-bind-try".to_string());
                argv.push(s.clone());
                argv.push(s);
            }
        }
    }

    // Các thư mục PATH ngoài toolchain và đường dẫn chỉ đọc bổ sung
    for ro in spec.ro_binds.iter().chain(spec.extra_ro_binds.iter()) {
        if !is_safe_overlay_path(ro, profile) || private_home_path(ro, profile.host_home()) {
            continue;
        }
        if let Some(s) = valid_abs_str(ro) {
            if seen_ro.insert(s.clone()) {
                argv.push("--ro-bind-try".to_string());
                argv.push(s.clone());
                argv.push(s);
            }
        }
    }

    // Chia sẻ git/ssh TÙY CHỌN theo tài khoản (mặc định tắt), luôn chỉ đọc
    let host_home = profile.host_home();
    let mut shared: Vec<PathBuf> = Vec::new();
    if spec.share_git {
        shared.push(host_home.join(".git-credentials"));
        shared.push(host_home.join(".config/git"));
    }
    if spec.share_ssh {
        shared.push(host_home.join(".ssh"));
    }
    for p in shared {
        if let Some(s) = valid_abs_str(&p) {
            if seen_ro.insert(s.clone()) {
                argv.push("--ro-bind-try".to_string());
                argv.push(s.clone());
                argv.push(s);
            }
        }
    }

    // Uploads thật của server (tệp/ảnh đính kèm) chỉ đọc ở đúng cùng đường dẫn; HOME bị che nên cần gắn riêng
    if let Some(uploads) = &spec.uploads_dir {
        if is_safe_overlay_path(uploads, profile) {
            if let Some(s) = valid_abs_str(uploads) {
                if seen_ro.insert(s.clone()) {
                    argv.push("--ro-bind-try".to_string());
                    argv.push(s.clone());
                    argv.push(s);
                }
            }
        }
    }

    // 6. Socket X11 / Wayland / SSH agent tùy chọn (đặt sau tmpfs /tmp và /run/user/<uid>)
    if let Some(x11) = &spec.x11 {
        if !x11.display.trim().is_empty() {
            argv.extend(
                ["--ro-bind-try", "/tmp/.X11-unix", "/tmp/.X11-unix"]
                    .into_iter()
                    .map(String::from),
            );
            if let Some(xauth) = &x11.xauthority {
                if is_safe_overlay_path(xauth, profile) {
                    if let Some(s) = valid_abs_str(xauth) {
                        if seen_ro.insert(s.clone()) {
                            argv.push("--ro-bind-try".to_string());
                            argv.push(s.clone());
                            argv.push(s);
                        }
                    }
                }
            }
        }
    }

    if let Some(wl) = &spec.wayland {
        let disp = wl.display.trim();
        if !disp.is_empty() && !disp.contains('/') && wl.runtime_dir.is_absolute() {
            let sock = wl.runtime_dir.join(disp);
            if is_safe_overlay_path(&sock, profile) {
                if let Some(s) = valid_abs_str(&sock) {
                    if seen_ro.insert(s.clone()) {
                        argv.push("--ro-bind-try".to_string());
                        argv.push(s.clone());
                        argv.push(s);
                    }
                }
            }
        }
    }

    if let Some(sock) = &spec.ssh_auth_sock {
        if is_safe_overlay_path(sock, profile) {
            if let Some(s) = valid_abs_str(sock) {
                if seen_rw.insert(s.clone()) {
                    argv.push("--bind-try".to_string());
                    argv.push(s.clone());
                    argv.push(s);
                }
            }
        }
    }

    // 7. HOME trỏ về đường dẫn HOME thật trong sandbox, biến đánh dấu không bí mật và thư mục làm việc
    if let Some(home_str) = valid_abs_str(profile.host_home()) {
        argv.push("--setenv".to_string());
        argv.push("HOME".to_string());
        argv.push(home_str);
    }

    for (k, v) in &spec.setenv_markers {
        if k.is_empty() || k == "HOME" || secret_name(k) || v.is_empty() {
            continue;
        }
        argv.push("--setenv".to_string());
        argv.push(k.clone());
        argv.push(v.clone());
    }

    if let Some(chdir) = &spec.chdir {
        if let Some(s) = valid_abs_str(chdir) {
            argv.push("--chdir".to_string());
            argv.push(s);
        }
    }

    argv
}

/// Spec tự tạo vẫn có PATH hệ thống. Chỉ dùng thư mục thực sự tồn tại.
fn sandbox_path(host_home: &Path, spec: &BindSpec) -> String {
    let mut dirs = spec.path_dirs.clone();
    for bin in [&spec.agy_bin, &spec.cli_bin].into_iter().flatten() {
        if let Some(parent) = bin.parent() {
            dirs.push(parent.to_owned());
        }
    }
    dirs.extend(
        [
            "/usr/local/go/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/snap/bin",
        ]
        .map(PathBuf::from),
    );
    let mut seen = HashSet::new();
    dirs.retain(|p| {
        clean_path(p) && seen.insert(p.clone()) && p.is_dir() && !private_home_path(p, host_home)
    });
    std::env::join_paths(dirs)
        .unwrap_or_default()
        .to_string_lossy()
        .into_owned()
}

fn secret_name(key: &str) -> bool {
    let upper = key.to_ascii_uppercase();
    ["TOKEN", "KEY", "SECRET", "PASSWORD"]
        .iter()
        .any(|word| upper.contains(word))
        || ["ANTHROPIC_", "OPENAI_", "GOOGLE_", "AWS_"]
            .iter()
            .any(|prefix| upper.starts_with(prefix))
}

fn sensitive_value(value: &str) -> bool {
    let lower = value.to_ascii_lowercase();
    [
        "token",
        "secret",
        "password",
        "api_key",
        "api-key",
        "ghp_",
        "github_pat_",
        "sk-",
    ]
    .iter()
    .any(|word| lower.contains(word))
        || value.contains(['@', '?'])
        || value.chars().any(char::is_control)
}

/// Env không cấp thêm mount. Cho phép cả cache chưa tạo, nhưng kiểm tra
/// tổ tiên có thật để không đi qua symlink thoát HOME.
fn valid_toolchain_path(value: &str, home: &Path) -> bool {
    let path = Path::new(value);
    if !clean_path(path) || sensitive_value(value) || value.contains('=') {
        return false;
    }
    let under_home = path.starts_with(home);
    let system = |p: &Path| {
        ["/usr", "/opt", "/snap", "/bin", "/lib", "/etc"]
            .iter()
            .any(|root| p.starts_with(root))
    };
    if under_home {
        if path == home || (path != home.join(".config") && private_home_path(path, home)) {
            return false;
        }
    } else if !system(path) {
        return false;
    }
    for ancestor in path.ancestors() {
        if under_home && ancestor == home {
            return true;
        }
        match ancestor.symlink_metadata() {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
            Err(_) => return false,
            Ok(_) => {
                if !ancestor.is_dir() {
                    return false;
                }
                if under_home {
                    return ancestor == home.join(".config") && !ancestor.is_symlink()
                        || safe_home_tool(ancestor, home);
                }
                return ancestor.canonicalize().is_ok_and(|real| system(&real));
            }
        }
    }
    false
}

fn toolchain_env_path(key: &str, home: &Path) -> Option<PathBuf> {
    std::env::var(key)
        .ok()
        .filter(|v| valid_toolchain_path(v, home))
        .map(PathBuf::from)
}

fn allowed_toolchain_env(key: &str, value: &str, home: &Path) -> bool {
    if key == "GOFLAGS" {
        // Không cho truyền lệnh, đường dẫn hoặc đối số tùy ý qua GOFLAGS.
        return value.split_ascii_whitespace().all(|flag| {
            matches!(
                flag,
                "-mod=readonly"
                    | "-mod=vendor"
                    | "-mod=mod"
                    | "-trimpath"
                    | "-v"
                    | "-race"
                    | "-buildvcs=false"
            )
        });
    }
    INHERITED_TOOLCHAIN_ENV.contains(&key) && valid_toolchain_path(value, home)
}

/// Dựng tập biến môi trường sạch cho tiến trình `bwrap` (dùng với `Command::env_clear()`).
///
/// - `HOME` luôn trỏ về `profile.host_home()` (khớp điểm gắn bên trong sandbox).
/// - Đặt `XDG_CONFIG_HOME`, `XDG_CACHE_HOME`, `XDG_DATA_HOME` theo `HOME`.
/// - Chỉ kế thừa biến trong danh sách cho phép. Token CSRF riêng do hub tạo
///   phải được truyền tường minh, không bao giờ lấy từ môi trường host.
/// - Chặn rò `DBUS_SESSION_BUS_ADDRESS`, `XDG_SESSION_TYPE`, `WAYLAND_DISPLAY`, `DISPLAY` của host
///   khi không bật tương ứng trong `spec`.
pub fn build_env<E, K, V>(
    profile: &SandboxProfile,
    spec: &BindSpec,
    host_env: &[(String, String)],
    extra_env: E,
) -> BTreeMap<String, String>
where
    E: IntoIterator<Item = (K, V)>,
    K: AsRef<OsStr>,
    V: AsRef<OsStr>,
{
    let mut env = BTreeMap::new();
    let host_home = profile.host_home();
    let home_str = host_home.to_string_lossy().into_owned();

    env.insert("HOME".to_string(), home_str.clone());
    env.insert(
        "XDG_CONFIG_HOME".to_string(),
        host_home.join(".config").to_string_lossy().into_owned(),
    );
    env.insert(
        "XDG_CACHE_HOME".to_string(),
        host_home.join(".cache").to_string_lossy().into_owned(),
    );
    env.insert(
        "XDG_DATA_HOME".to_string(),
        host_home
            .join(".local/share")
            .to_string_lossy()
            .into_owned(),
    );
    env.insert("PATH".to_string(), sandbox_path(host_home, spec));
    env.insert("LANG".to_string(), "en_US.UTF-8".to_string());

    for (k, v) in host_env {
        if v.is_empty() {
            continue;
        }
        let keep = allowed_toolchain_env(k, v, host_home)
            || (INHERITED_SAFE_ENV.contains(&k.as_str()) && !sensitive_value(v))
            || (spec.inherit_agy_env && INHERITED_HUB_ENV.contains(&k.as_str()) && v == "1");
        if keep {
            env.insert(k.clone(), v.clone());
        }
    }

    if let Some(x11) = &spec.x11 {
        let disp = x11.display.trim();
        if !disp.is_empty() {
            env.insert("DISPLAY".to_string(), disp.to_string());
            if let Some(xauth) = &x11.xauthority {
                if let Some(s) = valid_abs_str(xauth) {
                    env.insert("XAUTHORITY".to_string(), s);
                }
            }
        }
    }

    if let Some(wl) = &spec.wayland {
        let disp = wl.display.trim();
        if !disp.is_empty() && !disp.contains('/') {
            if let Some(rt) = valid_abs_str(&wl.runtime_dir) {
                env.insert("XDG_RUNTIME_DIR".to_string(), rt);
                env.insert("WAYLAND_DISPLAY".to_string(), disp.to_string());
            }
        }
    }

    if let Some(sock) = &spec.ssh_auth_sock {
        if let Some(s) = valid_abs_str(sock) {
            env.insert("SSH_AUTH_SOCK".to_string(), s);
        }
    }

    for (k, v) in &spec.extra_env {
        if k.is_empty() || k == "HOME" || secret_name(k) {
            continue;
        }
        env.insert(k.clone(), v.clone());
    }

    for (k, v) in extra_env {
        let key = k.as_ref().to_string_lossy().into_owned();
        let hub_csrf = spec.inherit_agy_env && key == "ANTIGRAVITY_SERVER_CSRF_TOKEN";
        if key.is_empty() || key == "HOME" || (secret_name(&key) && !hub_csrf) {
            continue;
        }
        let val = v.as_ref().to_string_lossy().into_owned();
        env.insert(key, val);
    }

    // Bus riêng của tài khoản: luôn trỏ vào socket đã bind, extra_env không ghi đè được
    if private_bus_bind(profile, spec).is_some() {
        if let Some(uid) = spec.uid {
            env.insert(
                "DBUS_SESSION_BUS_ADDRESS".to_string(),
                format!("unix:path={}", sandbox_bus_dest(uid)),
            );
        }
    }

    // Luôn bảo đảm HOME khớp với đường dẫn gắn trong sandbox
    env.insert("HOME".to_string(), home_str);
    env
}

/// Bọc một lệnh chạy bên trong sandbox `bwrap` với [`BindSpec`] mặc định của host.
///
/// - Tự động gắn đọc-ghi project đang cấu hình (nếu có) và `cwd` (nếu `cwd` là đường dẫn project
///   an toàn, không phải `HOME` hay thư mục cha của `HOME`).
/// - Gắn chỉ đọc binary `agy` (dò qua `infra::tools`), binary MCP server, `~/.gitconfig`. Toolchain đã gắn đọc-ghi ở bước 4.
/// - Trả lỗi tiếng Việt nếu không phải Linux hoặc không tìm thấy `bwrap`.
#[cfg(target_os = "linux")]
pub fn wrap_command<S, I, E, K, V>(
    profile: &SandboxProfile,
    program: impl AsRef<OsStr>,
    args: I,
    cwd: impl AsRef<Path>,
    extra_env: E,
) -> Result<Command, String>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
    E: IntoIterator<Item = (K, V)>,
    K: AsRef<OsStr>,
    V: AsRef<OsStr>,
{
    let cwd = cwd.as_ref();
    let mut projects = Vec::new();
    if let Some(ws) = crate::setup::workspace_root() {
        projects.push(ws);
    }
    if is_safe_overlay_path(cwd, profile) && !projects.iter().any(|p| cwd.starts_with(p)) {
        projects.push(cwd.to_path_buf());
    }
    let spec = BindSpec::for_host(profile, projects);
    wrap_command_with_spec(profile, &spec, program, args, cwd, extra_env)
}

#[cfg(not(target_os = "linux"))]
pub fn wrap_command<S, I, E, K, V>(
    _profile: &SandboxProfile,
    _program: impl AsRef<OsStr>,
    _args: I,
    _cwd: impl AsRef<Path>,
    _extra_env: E,
) -> Result<Command, String>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
    E: IntoIterator<Item = (K, V)>,
    K: AsRef<OsStr>,
    V: AsRef<OsStr>,
{
    Err(super::LINUX_ONLY_ERR.to_string())
}

/// Cờ `(share_git, share_ssh)` của tài khoản trong store; thiếu bản ghi hoặc lỗi DB thì `(false, false)`.
fn account_sharing_flags(id: &str) -> (bool, bool) {
    match crate::infra::store::get_agy_sandbox_account(id) {
        Ok(Some(row)) => (row.share_git, row.share_ssh),
        _ => (false, false),
    }
}

/// Bọc một lệnh chạy bên trong sandbox `bwrap` với [`BindSpec`] do caller cấu hình.
#[cfg(target_os = "linux")]
pub fn wrap_command_with_spec<S, I, E, K, V>(
    profile: &SandboxProfile,
    spec: &BindSpec,
    program: impl AsRef<OsStr>,
    args: I,
    cwd: impl AsRef<Path>,
    extra_env: E,
) -> Result<Command, String>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
    E: IntoIterator<Item = (K, V)>,
    K: AsRef<OsStr>,
    V: AsRef<OsStr>,
{
    let program = program.as_ref();
    if program.is_empty() {
        return Err("Lệnh cần chạy trong sandbox không được để trống".to_string());
    }
    let bwrap = bwrap_bin()?;
    let mut effective_spec = spec.clone();
    // Phiên D-Bus + keyring riêng của tài khoản, dùng chung cho mọi lệnh agy của tài khoản (đăng nhập,
    // ACP, hub, lượt chat). Thiếu công cụ hoặc daemon không lên thì `None`: chạy như cũ (không keyring).
    if effective_spec.use_keyring && effective_spec.dbus_session_socket.is_none() {
        effective_spec.dbus_session_socket = super::keyring::bind_socket_for(profile);
    }
    // Cờ chia sẻ git/ssh đọc từ store theo id profile (chỉ có hiệu lực cho tiến trình khởi chạy sau đó)
    let (share_git, share_ssh) = account_sharing_flags(profile.id());
    effective_spec.apply_sharing(
        share_git,
        share_ssh,
        std::env::var_os("SSH_AUTH_SOCK").map(PathBuf::from),
    );
    if effective_spec.uploads_dir.is_none() {
        effective_spec.uploads_dir = Some(host_uploads_dir());
    }
    let cwd = cwd.as_ref();
    if effective_spec.chdir.is_none() {
        if !cwd.as_os_str().is_empty() && cwd.is_absolute() {
            effective_spec.chdir = Some(cwd.to_path_buf());
        } else {
            effective_spec.chdir = Some(profile.host_home().to_path_buf());
        }
    }

    let argv = build_argv(profile, &effective_spec);
    let host_env: Vec<(String, String)> = std::env::vars().collect();
    let env_map = build_env(profile, &effective_spec, &host_env, extra_env);

    let mut cmd = Command::new(&bwrap);
    cmd.env_clear();
    cmd.envs(env_map);
    cmd.args(&argv);
    cmd.arg("--");
    cmd.arg(program);
    cmd.args(args);
    Ok(cmd)
}

#[cfg(not(target_os = "linux"))]
pub fn wrap_command_with_spec<S, I, E, K, V>(
    _profile: &SandboxProfile,
    _spec: &BindSpec,
    _program: impl AsRef<OsStr>,
    _args: I,
    _cwd: impl AsRef<Path>,
    _extra_env: E,
) -> Result<Command, String>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
    E: IntoIterator<Item = (K, V)>,
    K: AsRef<OsStr>,
    V: AsRef<OsStr>,
{
    Err(super::LINUX_ONLY_ERR.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn test_profile() -> SandboxProfile {
        SandboxProfile::with_base_dir(
            "work-1",
            PathBuf::from("/home/tester/.local/share/muop-agent/agy-sandboxes"),
            PathBuf::from("/home/tester"),
        )
        .expect("profile hợp lệ")
    }

    fn find_seq(argv: &[String], needle: &[&str]) -> Option<usize> {
        argv.windows(needle.len())
            .position(|w| w.iter().zip(needle.iter()).all(|(a, b)| a == b))
    }

    #[test]
    fn build_argv_toolchain_rw_before_read_only_binaries_and_core_isolation() {
        let profile = test_profile();
        let spec = BindSpec {
            die_with_parent: true,
            uid: Some(1000),
            project_dirs: vec![PathBuf::from("/home/tester/projects/app")],
            agy_bin: Some(PathBuf::from("/home/tester/.local/bin/agy")),
            mcp_server_bin: Some(PathBuf::from("/usr/local/bin/muop-agent-server")),
            bind_gitconfig: true,
            extra_rw_binds: vec![PathBuf::from("/home/tester/.cargo")],
            chdir: Some(PathBuf::from("/home/tester/projects/app")),
            ..BindSpec::default()
        };

        let argv = build_argv(&profile, &spec);

        // Không có phần tử rỗng nào trong argv
        assert!(argv.iter().all(|a| !a.is_empty()), "argv có chuỗi rỗng");

        // Không dùng --unshare-net (mạng dùng chung) và không dùng --new-session (giữ TTY/killpg)
        assert!(!argv.iter().any(|a| a == "--unshare-net"));
        assert!(!argv.iter().any(|a| a == "--new-session"));

        let pos_die = find_seq(&argv, &["--die-with-parent"]).expect("--die-with-parent");
        let pos_pid = find_seq(&argv, &["--unshare-pid"]).expect("--unshare-pid");
        let pos_root = find_seq(&argv, &["--ro-bind", "/", "/"]).expect("--ro-bind / /");
        let pos_dev = find_seq(&argv, &["--dev", "/dev"]).expect("--dev /dev");
        let pos_proc = find_seq(&argv, &["--proc", "/proc"]).expect("--proc /proc");
        let pos_tmp = find_seq(&argv, &["--tmpfs", "/tmp"]).expect("--tmpfs /tmp");
        let pos_run_user =
            find_seq(&argv, &["--tmpfs", "/run/user/1000"]).expect("--tmpfs /run/user/1000");
        let home_src = profile.home_dir().to_string_lossy().into_owned();
        let pos_home =
            find_seq(&argv, &["--bind", &home_src, "/home/tester"]).expect("--bind profile home");
        let pos_proj = find_seq(
            &argv,
            &[
                "--bind",
                "/home/tester/projects/app",
                "/home/tester/projects/app",
            ],
        )
        .expect("--bind project");
        let pos_agy = find_seq(
            &argv,
            &[
                "--ro-bind",
                "/home/tester/.local/bin/agy",
                "/home/tester/.local/bin/agy",
            ],
        )
        .expect("--ro-bind agy");
        let pos_git = find_seq(
            &argv,
            &[
                "--ro-bind-try",
                "/home/tester/.gitconfig",
                "/home/tester/.gitconfig",
            ],
        )
        .expect("--ro-bind-try gitconfig");
        let pos_cargo = find_seq(
            &argv,
            &["--bind-try", "/home/tester/.cargo", "/home/tester/.cargo"],
        )
        .expect("--bind-try cargo");
        let pos_setenv_home =
            find_seq(&argv, &["--setenv", "HOME", "/home/tester"]).expect("--setenv HOME");
        let pos_chdir =
            find_seq(&argv, &["--chdir", "/home/tester/projects/app"]).expect("--chdir");

        assert!(pos_die < pos_pid);
        assert!(pos_pid < pos_root);
        assert!(pos_root < pos_dev);
        assert!(pos_dev < pos_proc);
        assert!(pos_proc < pos_tmp);
        assert!(pos_tmp < pos_run_user);
        assert!(pos_run_user < pos_home);
        assert!(pos_home < pos_proj);
        // Cargo cần ghi registry và file khóa. Chỉ binary CLI bị phủ ro sau đó.
        assert!(pos_proj < pos_cargo);
        assert!(pos_cargo < pos_agy);
        assert!(pos_agy < pos_git);
        assert!(pos_git < pos_setenv_home);
        assert!(pos_setenv_home < pos_chdir);
    }

    #[test]
    fn build_argv_omits_die_with_parent_for_hub() {
        let profile = test_profile();
        let spec = BindSpec {
            die_with_parent: false,
            uid: Some(1000),
            ..BindSpec::default()
        };
        let argv = build_argv(&profile, &spec);
        assert!(!argv.iter().any(|a| a == "--die-with-parent"));
        assert!(argv.iter().any(|a| a == "--unshare-pid"));
    }

    #[test]
    fn build_argv_filters_unsafe_empty_and_duplicate_project_paths() {
        let profile = test_profile();
        let spec = BindSpec {
            project_dirs: vec![
                PathBuf::new(),                                        // rỗng
                PathBuf::from("relative/path"),                        // tương đối
                PathBuf::from("/"),                                    // gốc
                PathBuf::from("/home"),                                // cha của HOME
                PathBuf::from("/home/tester"),                         // trùng HOME thật
                PathBuf::from("/home/tester/.local/share/muop-agent"), // cha của sandbox
                PathBuf::from("/home/tester/.local/share/muop-agent/agy-sandboxes/work-1/home"), // chính sandbox
                PathBuf::from("/work/repo-a"),             // hợp lệ
                PathBuf::from("/work/repo-a"),             // trùng lặp
                PathBuf::from("/home/tester/code/repo-b"), // hợp lệ dưới HOME
            ],
            mcp_server_bin: Some(PathBuf::from(
                "/work/repo-a/target/release/muop-agent-server",
            )),
            ..BindSpec::default()
        };

        let argv = build_argv(&profile, &spec);
        assert!(argv.iter().all(|a| !a.is_empty()));

        // Chỉ các project hợp lệ xuất hiện đúng 1 lần
        assert_eq!(
            argv.windows(3)
                .filter(|w| *w == ["--bind", "/work/repo-a", "/work/repo-a"])
                .count(),
            1
        );
        assert_eq!(
            argv.windows(3)
                .filter(|w| {
                    *w == [
                        "--bind",
                        "/home/tester/code/repo-b",
                        "/home/tester/code/repo-b",
                    ]
                })
                .count(),
            1
        );
        // Các đường dẫn nguy hiểm không bao giờ bị bind rw
        for forbidden in [
            "/",
            "/home",
            "/home/tester",
            "/home/tester/.local/share/muop-agent",
            "relative/path",
        ] {
            assert!(
                find_seq(&argv, &["--bind", forbidden, forbidden]).is_none(),
                "đường dẫn không an toàn bị gắn rw: {forbidden}"
            );
        }
        // Binary MCP nằm bên trong project rw nên không bị khóa ro đè lên
        assert!(find_seq(
            &argv,
            &[
                "--ro-bind-try",
                "/work/repo-a/target/release/muop-agent-server",
                "/work/repo-a/target/release/muop-agent-server"
            ]
        )
        .is_none());
    }

    #[test]
    fn build_argv_places_gui_and_ssh_sockets_after_tmpfs_and_never_binds_dbus() {
        let profile = test_profile();
        let spec = BindSpec {
            uid: Some(1000),
            x11: Some(X11Bind {
                display: ":0".to_string(),
                xauthority: Some(PathBuf::from("/run/user/1000/gdm/Xauthority")),
            }),
            wayland: Some(WaylandBind {
                runtime_dir: PathBuf::from("/run/user/1000"),
                display: "wayland-0".to_string(),
            }),
            ssh_auth_sock: Some(PathBuf::from("/run/user/1000/gcr/ssh")),
            ..BindSpec::default()
        };
        let argv = build_argv(&profile, &spec);
        let pos_tmp = find_seq(&argv, &["--tmpfs", "/tmp"]).expect("--tmpfs /tmp");
        let pos_run = find_seq(&argv, &["--tmpfs", "/run/user/1000"]).expect("--tmpfs /run/user");
        let pos_x11 = find_seq(
            &argv,
            &["--ro-bind-try", "/tmp/.X11-unix", "/tmp/.X11-unix"],
        )
        .expect("X11 socket");
        let pos_xauth = find_seq(
            &argv,
            &[
                "--ro-bind-try",
                "/run/user/1000/gdm/Xauthority",
                "/run/user/1000/gdm/Xauthority",
            ],
        )
        .expect("Xauthority");
        let pos_wl = find_seq(
            &argv,
            &[
                "--ro-bind-try",
                "/run/user/1000/wayland-0",
                "/run/user/1000/wayland-0",
            ],
        )
        .expect("wayland socket");
        let pos_ssh = find_seq(
            &argv,
            &[
                "--bind-try",
                "/run/user/1000/gcr/ssh",
                "/run/user/1000/gcr/ssh",
            ],
        )
        .expect("ssh socket");

        assert!(pos_tmp < pos_x11);
        assert!(pos_run < pos_xauth);
        assert!(pos_run < pos_wl);
        assert!(pos_run < pos_ssh);
        assert!(!argv.iter().any(|a| a.contains("/run/user/1000/bus")));
    }

    #[test]
    fn build_env_sets_home_xdg_preserves_hub_and_drops_host_leaks() {
        let profile = test_profile();
        let spec = BindSpec {
            extra_rw_binds: vec![PathBuf::from("/home/tester/.cargo")],
            ..BindSpec::default()
        };
        let host_env = vec![
            (
                "DBUS_SESSION_BUS_ADDRESS".into(),
                "unix:path=/run/user/1000/bus".into(),
            ),
            ("XDG_SESSION_TYPE".into(), "wayland".into()),
            ("WAYLAND_DISPLAY".into(), "wayland-0".into()),
            ("DISPLAY".into(), ":0".into()),
            ("MUOP_AGY_HOST".into(), "1".into()),
            ("AGY_ENABLE_HUB".into(), "1".into()),
            ("LANG".into(), "vi_VN.UTF-8".into()),
        ];

        let env = build_env(
            &profile,
            &spec,
            &host_env,
            [
                ("ANTIGRAVITY_SERVER_CSRF_TOKEN", "secret-csrf-123"),
                ("HOME", "/should-not-override"),
            ],
        );

        assert_eq!(env.get("HOME").map(String::as_str), Some("/home/tester"));
        assert_eq!(
            env.get("XDG_CONFIG_HOME").map(String::as_str),
            Some("/home/tester/.config")
        );
        assert_eq!(
            env.get("XDG_CACHE_HOME").map(String::as_str),
            Some("/home/tester/.cache")
        );
        assert_eq!(
            env.get("XDG_DATA_HOME").map(String::as_str),
            Some("/home/tester/.local/share")
        );
        assert_eq!(env.get("MUOP_AGY_HOST").map(String::as_str), Some("1"));
        assert_eq!(env.get("AGY_ENABLE_HUB").map(String::as_str), Some("1"));
        assert_eq!(
            env.get("ANTIGRAVITY_SERVER_CSRF_TOKEN").map(String::as_str),
            Some("secret-csrf-123")
        );
        assert_eq!(env.get("LANG").map(String::as_str), Some("vi_VN.UTF-8"));
        assert!(env
            .get("PATH")
            .is_some_and(|p| p.contains("/usr/bin") && !p.contains("/home/tester/.cargo/bin")));

        // Các biến rò của host bị chặn khi chưa bật trong spec
        assert!(!env.contains_key("DBUS_SESSION_BUS_ADDRESS"));
        assert!(!env.contains_key("XDG_SESSION_TYPE"));
        assert!(!env.contains_key("WAYLAND_DISPLAY"));
        assert!(!env.contains_key("DISPLAY"));

        // Bí mật không bao giờ nằm trong argv của bwrap
        let argv = build_argv(&profile, &spec);
        assert!(!argv.iter().any(|a| a.contains("secret-csrf-123")));
    }

    #[test]
    fn build_argv_binds_private_bus_after_run_user_tmpfs() {
        let profile = test_profile();
        let sock = profile.bus_socket();
        let sock_s = sock.to_string_lossy().into_owned();
        for die_with_parent in [true, false] {
            // false = BindSpec::for_hub: hub cũng phải có bus riêng
            let spec = BindSpec {
                die_with_parent,
                uid: Some(1000),
                dbus_session_socket: Some(sock.clone()),
                ..BindSpec::default()
            };
            let argv = build_argv(&profile, &spec);
            let pos_run = find_seq(&argv, &["--tmpfs", "/run/user/1000"]).expect("tmpfs run/user");
            let pos_bus = find_seq(&argv, &["--bind-try", &sock_s, "/run/user/1000/bus"])
                .expect("bind bus riêng");
            assert!(
                pos_run < pos_bus,
                "bus phải được bind SAU tmpfs /run/user/<uid>"
            );
            // Nguồn bind luôn nằm trong profile, không bao giờ là bus thật của host
            assert!(sock_s.starts_with(profile.root_dir().to_string_lossy().as_ref()));
            assert!(find_seq(
                &argv,
                &["--bind-try", "/run/user/1000/bus", "/run/user/1000/bus"]
            )
            .is_none());
            assert!(argv.iter().all(|a| !a.is_empty()));
        }
    }

    #[test]
    fn private_bus_ignored_without_uid_outside_profile_or_when_absent() {
        let profile = test_profile();
        let inside = profile.bus_socket();
        let cases = [
            // không biết uid: không có đích
            BindSpec {
                uid: None,
                dbus_session_socket: Some(inside.clone()),
                ..BindSpec::default()
            },
            // bus thật của host: bị từ chối
            BindSpec {
                uid: Some(1000),
                dbus_session_socket: Some(PathBuf::from("/run/user/1000/bus")),
                ..BindSpec::default()
            },
            // socket của tài khoản sandbox khác: bị từ chối
            BindSpec {
                uid: Some(1000),
                dbus_session_socket: Some(PathBuf::from(
                    "/home/tester/.local/share/muop-agent/agy-sandboxes/other/run/bus",
                )),
                ..BindSpec::default()
            },
            // không có bus (không keyring)
            BindSpec {
                uid: Some(1000),
                dbus_session_socket: None,
                ..BindSpec::default()
            },
        ];
        for spec in cases {
            let argv = build_argv(&profile, &spec);
            assert!(
                !argv.iter().any(|a| a.ends_with("/run/user/1000/bus")),
                "không được bind bus: {argv:?}"
            );
            let env = build_env(
                &profile,
                &spec,
                &[(
                    "DBUS_SESSION_BUS_ADDRESS".into(),
                    "unix:path=/run/user/1000/bus".into(),
                )],
                std::iter::empty::<(&str, &str)>(),
            );
            assert!(!env.contains_key("DBUS_SESSION_BUS_ADDRESS"), "{env:?}");
        }
    }

    #[test]
    fn build_env_points_dbus_address_at_private_bus_and_ignores_host_and_extra() {
        let profile = test_profile();
        let spec = BindSpec {
            uid: Some(1000),
            dbus_session_socket: Some(profile.bus_socket()),
            ..BindSpec::default()
        };
        let host_env = vec![(
            "DBUS_SESSION_BUS_ADDRESS".to_string(),
            "unix:path=/run/user/1000/bus-host".to_string(),
        )];
        let env = build_env(
            &profile,
            &spec,
            &host_env,
            [("DBUS_SESSION_BUS_ADDRESS", "unix:path=/evil")],
        );
        assert_eq!(
            env.get("DBUS_SESSION_BUS_ADDRESS").map(String::as_str),
            Some("unix:path=/run/user/1000/bus")
        );
    }

    #[test]
    fn default_spec_uses_keyring_and_hub_spec_too() {
        assert!(BindSpec::default().use_keyring);
        assert!(BindSpec::default().dbus_session_socket.is_none());
        let profile = test_profile();
        assert!(BindSpec::for_hub(&profile, Vec::new()).use_keyring);
        assert!(BindSpec::for_host(&profile, Vec::new()).use_keyring);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn missing_keyring_tools_fall_back_to_no_bus_without_breaking_wrap() {
        if bwrap_bin().is_err() {
            eprintln!("bỏ qua: không có bwrap trên máy");
            return;
        }
        // Profile chưa tạo trên đĩa: ensure_session trả Err, wrap vẫn dựng được lệnh, không có bus.
        let profile = SandboxProfile::with_base_dir(
            "kr-missing",
            std::env::temp_dir().join(format!("mkr-none-{}", uuid::Uuid::new_v4().simple())),
            PathBuf::from("/home/tester"),
        )
        .expect("profile hợp lệ");
        let spec = BindSpec {
            uid: current_uid(),
            ..BindSpec::default()
        };
        let cmd = wrap_command_with_spec(
            &profile,
            &spec,
            "/bin/true",
            std::iter::empty::<&str>(),
            "/tmp",
            std::iter::empty::<(&str, &str)>(),
        )
        .expect("thiếu keyring vẫn phải dựng được lệnh");
        let args: Vec<String> = cmd
            .get_args()
            .map(|a| a.to_string_lossy().into_owned())
            .collect();
        assert!(!args.iter().any(|a| a.ends_with("/bus")), "{args:?}");
        assert!(cmd.get_envs().all(|(k, _)| k != "DBUS_SESSION_BUS_ADDRESS"));
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn integration_private_bus_is_visible_inside_sandbox() {
        let keyring_tools = crate::agy_sandbox::keyring::KeyringTools::detect();
        if bwrap_bin().is_err() || keyring_tools.require().is_err() {
            eprintln!("bỏ qua: thiếu bwrap, dbus-daemon hoặc gnome-keyring-daemon");
            return;
        }
        // Profile nằm trong thư mục tạm và phiên được dừng ngay sau đó, nên cho phép dựng phiên thật
        crate::agy_sandbox::keyring::test_support::allow_real_sessions(true);
        let tag = uuid::Uuid::new_v4().simple().to_string();
        let tmp = std::env::temp_dir().join(format!("mkr-it-{}", &tag[..8]));
        let profile = SandboxProfile::with_base_dir(
            "it-bus",
            tmp.join(crate::agy_sandbox::SANDBOXES_DIR_NAME),
            crate::infra::paths::home_dir(),
        )
        .expect("tạo profile test");
        profile.ensure_dirs().expect("tạo thư mục sandbox");
        let uid = current_uid().expect("lấy uid");
        let spec = BindSpec {
            uid: Some(uid),
            bind_gitconfig: false,
            ..BindSpec::default()
        };
        let script = format!(
            "test -S /run/user/{uid}/bus && printf '%s' \"${{DBUS_SESSION_BUS_ADDRESS:-}}\""
        );
        let result = wrap_command_with_spec(
            &profile,
            &spec,
            "/bin/sh",
            ["-c", script.as_str()],
            // `/tmp` trong sandbox là tmpfs nên không chdir vào thư mục tạm của host
            "/",
            std::iter::empty::<(&str, &str)>(),
        )
        .map(|mut cmd| cmd.output());
        // Dọn daemon bằng pid đã ghi trước khi assert để không rò tiến trình khi test lỗi
        let session = crate::agy_sandbox::keyring::ensure_session(&profile);
        crate::agy_sandbox::keyring::stop_session(&profile);
        crate::agy_sandbox::keyring::test_support::allow_real_sessions(false);
        let _ = std::fs::remove_dir_all(&tmp);
        let output = result.expect("dựng lệnh").expect("chạy bwrap");
        let session = session.expect("phiên keyring riêng");
        assert!(
            output.status.success(),
            "socket bus không thấy trong sandbox: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert_eq!(
            String::from_utf8_lossy(&output.stdout),
            format!("unix:path=/run/user/{uid}/bus")
        );
        assert!(session.bus_socket.starts_with(profile.root_dir()));
    }

    #[test]
    fn missing_bwrap_returns_vietnamese_error() {
        let err = resolve_bwrap_from(None).expect_err("thiếu bwrap phải trả Err");
        assert_eq!(err, "Không tìm thấy bwrap");
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn integration_bwrap_isolates_home_and_shares_project() {
        if bwrap_bin().is_err() {
            eprintln!("bỏ qua test tích hợp: không có bwrap trên máy");
            return;
        }

        let unique = format!(
            "muop-sandbox-bwrap-it-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4()
        );
        let tmp = std::env::temp_dir().join(unique);
        let project_dir = tmp.join("project");
        std::fs::create_dir_all(&project_dir).expect("tạo thư mục project tạm");

        let host_home = crate::infra::paths::home_dir();
        let profile = SandboxProfile::with_base_dir(
            "it-acc",
            tmp.join(crate::agy_sandbox::SANDBOXES_DIR_NAME),
            host_home.clone(),
        )
        .expect("tạo profile test");
        profile.ensure_dirs().expect("tạo thư mục sandbox");

        let uid = current_uid().expect("lấy uid");
        let spec = BindSpec {
            die_with_parent: true,
            uid: Some(uid),
            project_dirs: vec![project_dir.clone()],
            bind_gitconfig: false,
            // Test này khẳng định KHÔNG có bus: tắt keyring (test riêng bên dưới kiểm bus riêng)
            use_keyring: false,
            ..BindSpec::default()
        };

        let script = format!(
            concat!(
                "set -eu\n",
                "printf '%s' \"$HOME\" > \"$HOME/seen-home.txt\"\n",
                "printf 'shared-ok' > '{proj}/from-sandbox.txt'\n",
                "if [ -e '/run/user/{uid}/bus' ]; then echo 'DBUS_LEAKED'; exit 9; fi\n",
                "printf '%s|%s' \"${{MUOP_AGY_HOST:-}}\" \"${{ANTIGRAVITY_SERVER_CSRF_TOKEN:-}}\"\n",
            ),
            proj = project_dir.to_string_lossy(),
            uid = uid,
        );

        let mut cmd = wrap_command_with_spec(
            &profile,
            &spec,
            "/bin/sh",
            ["-c", script.as_str()],
            &project_dir,
            [
                (crate::agy_auth::host::MARK_ENV, "1"),
                ("ANTIGRAVITY_SERVER_CSRF_TOKEN", "tok-it-999"),
            ],
        )
        .expect("dựng lệnh bwrap");

        let output = cmd.output().expect("chạy bwrap");
        assert!(
            output.status.success(),
            "bwrap thất bại (rc {:?}): stderr={}",
            output.status.code(),
            String::from_utf8_lossy(&output.stderr)
        );
        assert_eq!(String::from_utf8_lossy(&output.stdout), "1|tok-it-999");

        // File ghi vào $HOME bên trong sandbox phải nằm trong profile.home_dir(), không chạm HOME thật
        let seen_home =
            std::fs::read_to_string(profile.home_dir().join("seen-home.txt")).expect("đọc file");
        assert_eq!(seen_home, host_home.to_string_lossy());

        // File ghi vào thư mục project trong sandbox đọc được ngay từ host
        let proj_file =
            std::fs::read_to_string(project_dir.join("from-sandbox.txt")).expect("đọc project");
        assert_eq!(proj_file, "shared-ok");

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn uploads_dir_is_bound_read_only_at_same_path() {
        let profile = test_profile();
        let uploads = PathBuf::from("/home/tester/.local/share/muop-agent/uploads");
        let with = BindSpec {
            uploads_dir: Some(uploads.clone()),
            ..BindSpec::default()
        };
        let argv = build_argv(&profile, &with);
        let u = uploads.to_string_lossy().into_owned();
        let pos_up = find_seq(&argv, &["--ro-bind-try", &u, &u]).expect("uploads ro-bind");
        let home_src = profile.home_dir().to_string_lossy().into_owned();
        let pos_home = find_seq(&argv, &["--bind", &home_src, "/home/tester"]).unwrap();
        assert!(pos_home < pos_up, "uploads phải gắn SAU HOME riêng");
        // Không có uploads thì không gắn
        let argv = build_argv(&profile, &BindSpec::default());
        assert!(!argv.iter().any(|a| a.ends_with("/uploads")));
        // Không bao giờ gắn đè rw
        assert!(find_seq(&build_argv(&profile, &with), &["--bind", &u, &u]).is_none());
    }

    #[test]
    fn host_path_dirs_keep_order_existing_absolute_unique() {
        let raw = std::env::join_paths([
            "/home/tester/.nvm/v/bin",
            "/usr/bin",
            "rel/bin",
            "/missing/bin",
            "/home/tester/.local/bin",
            "/usr/bin",
        ])
        .unwrap();
        let dirs = host_path_dirs(Some(raw.as_os_str()), |p| !p.starts_with("/missing"));
        assert_eq!(
            dirs,
            vec![
                PathBuf::from("/home/tester/.nvm/v/bin"),
                PathBuf::from("/usr/bin"),
                PathBuf::from("/home/tester/.local/bin"),
            ]
        );
        assert!(host_path_dirs(None, |_| true).is_empty());
    }

    fn tool_profile() -> (PathBuf, SandboxProfile) {
        let base = std::env::temp_dir().join(format!("muop-tools-{}", uuid::Uuid::new_v4()));
        let home = base.join("host");
        std::fs::create_dir_all(&home).unwrap();
        let profile = SandboxProfile::with_base_dir("work-1", base.join("profiles"), home).unwrap();
        profile.ensure_dirs().unwrap();
        (base, profile)
    }

    #[test]
    fn toolchain_rw_keeps_credentials_private_even_with_path_links() {
        use std::os::unix::fs::symlink;
        let (base, profile) = tool_profile();
        let home = profile.host_home();
        let bin = home.join(".local/bin");
        std::fs::create_dir_all(&bin).unwrap();
        for dir in default_toolchain_dirs(home) {
            std::fs::create_dir_all(dir).unwrap();
        }
        let mut dirs = vec![bin.clone(), home.join(".config"), home.to_owned()];
        for (idx, rel) in PRIVATE_HOME_PATHS.iter().enumerate() {
            let private = home.join(rel);
            std::fs::create_dir_all(&private).unwrap();
            let file = private.join("auth");
            std::fs::write(&file, "private").unwrap();
            symlink(file, bin.join(idx.to_string())).unwrap();
            dirs.push(private);
        }
        symlink(home.join(".ssh"), home.join("linked-bin")).unwrap();
        dirs.push(home.join("linked-bin"));
        let rw = default_toolchain_rw_dirs(home);
        assert_eq!(rw, default_toolchain_dirs(home));
        let ro = path_ro_binds(&dirs, home, &rw);
        assert_eq!(ro, [bin]);
        let spec = BindSpec {
            project_dirs: PRIVATE_HOME_PATHS.iter().map(|p| home.join(p)).collect(),
            extra_rw_binds: rw,
            ro_binds: ro,
            ..BindSpec::default()
        };
        let argv = build_argv(&profile, &spec);
        for dir in default_toolchain_dirs(home) {
            let d = dir.to_str().unwrap();
            assert!(find_seq(&argv, &["--bind-try", d, d]).is_some());
            assert!(find_seq(&argv, &["--ro-bind-try", d, d]).is_none());
        }
        for rel in PRIVATE_HOME_PATHS {
            assert!(!argv
                .iter()
                .any(|arg| Path::new(arg).starts_with(home.join(rel))));
        }
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn toolchain_rejects_symlink_escape_and_private_alias() {
        use std::os::unix::fs::symlink;
        let (base, profile) = tool_profile();
        let home = profile.host_home();
        std::fs::create_dir_all(base.join("outside/pub")).unwrap();
        std::fs::create_dir_all(home.join(".ssh")).unwrap();
        symlink(base.join("outside"), home.join("flutter")).unwrap();
        symlink(base.join("outside"), home.join(".cache")).unwrap();
        symlink(home.join(".ssh"), home.join(".cargo")).unwrap();
        assert!(default_toolchain_rw_dirs(home).is_empty());
        assert!(!valid_toolchain_path(
            home.join("flutter/bin").to_str().unwrap(),
            home
        ));
        assert!(!is_safe_overlay_path(&home.join("a/../.ssh"), &profile));
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn path_env_uses_host_order_discovers_nvm_and_gh_only_when_present() {
        use std::os::unix::fs::PermissionsExt;
        let (base, profile) = tool_profile();
        let home = profile.host_home();
        let nvm = home.join(".nvm");
        let node = nvm.join("versions/node/v22.10.0/bin");
        let local = home.join(".local/bin");
        let outside = base.join("bin");
        let missing = tool_path_dirs(&profile, vec![local.clone()], &nvm);
        assert!(!missing.contains(&local) && !missing.contains(&node));
        assert!(tools::nvm_default_bin(&nvm).is_none());
        std::fs::create_dir_all(&outside).unwrap();
        for rel in [
            ".local/bin/gh",
            ".cargo/bin/cargo",
            "go/bin/go",
            "flutter/bin/flutter",
            ".pub-cache/bin/dart",
            "Android/Sdk/platform-tools/adb",
            ".nvm/versions/node/v22.9.0/bin/node",
            ".nvm/versions/node/v24.0.0/bin/node",
            ".nvm/versions/node/v22.10.0/bin/node",
            ".nvm/versions/node/v22.10.0/bin/npm",
        ] {
            let file = home.join(rel);
            std::fs::create_dir_all(file.parent().unwrap()).unwrap();
            std::fs::write(&file, "#!/bin/sh\n").unwrap();
            std::fs::set_permissions(file, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        std::fs::create_dir_all(nvm.join("alias")).unwrap();
        std::fs::write(nvm.join("alias/default"), "22\n").unwrap();
        assert_eq!(tools::nvm_default_bin(&nvm), Some(node.clone()));
        let dirs = tool_path_dirs(
            &profile,
            vec![local.clone(), outside.clone(), local.clone()],
            &nvm,
        );
        let rw = default_toolchain_rw_dirs(home);
        let ro = path_ro_binds(&dirs, home, &rw);
        assert_eq!(ro, [local.clone()]);
        let spec = BindSpec {
            path_dirs: dirs,
            extra_rw_binds: rw,
            ro_binds: ro,
            ..BindSpec::default()
        };
        let path = sandbox_path(home, &spec);
        let parts = std::env::split_paths(&path).collect::<Vec<_>>();
        assert_eq!(&parts[..2], &[local.clone(), outside]);
        assert_eq!(parts.iter().filter(|d| **d == local).count(), 1);
        assert!(parts.iter().all(|d| d.is_absolute() && d.is_dir()));
        for tool in ["node", "npm", "gh", "go", "flutter", "cargo", "adb", "dart"] {
            assert!(
                parts
                    .iter()
                    .any(|d| d.starts_with(home) && tools::is_executable(&d.join(tool))),
                "{tool}"
            );
        }
        let argv = build_argv(&profile, &spec);
        let bin = local.to_str().unwrap();
        assert!(find_seq(&argv, &["--ro-bind-try", bin, bin]).is_some());
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn toolchain_env_only_accepts_safe_paths_flags_and_names() {
        let profile = test_profile();
        let home = profile.host_home();
        let mut host = Vec::new();
        for key in INHERITED_TOOLCHAIN_ENV {
            host.push((key.to_string(), home.join("sdk").display().to_string()));
        }
        host.push(("GOFLAGS".into(), "-mod=readonly -trimpath".into()));
        let spec = BindSpec::default();
        let env = build_env(&profile, &spec, &host, std::iter::empty::<(&str, &str)>());
        for (k, v) in &host {
            assert_eq!(env.get(k), Some(v), "{k}");
        }
        let blocked = [
            ("GOFLAGS", "-toolexec=/bin/sh"),
            ("GOPATH", "relative"),
            ("NVM_BIN", "/tmp/bin"),
            ("JAVA_HOME", "/usr/../tmp"),
            ("FLUTTER_ROOT", "/opt/sdk?token=123"),
            ("PUB_CACHE", "/opt/ghp_example"),
            ("CARGO_HOME", "/home/tester/.ssh"),
            ("HTTPS_PROXY", "http://user:pass@proxy"),
            ("AGY_ACCESS_TOKEN", "x"),
            ("ANTIGRAVITY_API_KEY", "x"),
            ("ANTIGRAVITY_SERVER_CSRF_TOKEN", "x"),
            ("AGY_SECRET", "x"),
            ("AGY_PASSWORD", "x"),
            ("GITHUB_TOKEN", "x"),
            ("ANTHROPIC_AUTH", "x"),
            ("OPENAI_AUTH", "x"),
            ("GOOGLE_AUTH", "x"),
            ("AWS_PROFILE", "x"),
        ]
        .map(|(k, v)| (k.to_string(), v.to_string()));
        let env = build_env(&profile, &spec, &blocked, [("OTHER_TOKEN", "x")]);
        for (key, _) in blocked {
            assert!(!env.contains_key(&key), "{key}");
        }
        assert!(!env.contains_key("OTHER_TOKEN"));
        assert!(valid_toolchain_path("/usr/local/go", home));
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn integration_bwrap_writes_toolchain_cache_but_usr_is_read_only() {
        let Ok(bwrap) = bwrap_bin() else { return };
        let (base, profile) = tool_profile();
        let home = profile.host_home();
        let cache = home.join("flutter/bin/cache");
        std::fs::create_dir_all(&cache).unwrap();
        let spec = BindSpec {
            uid: current_uid(),
            chdir: Some(home.to_owned()),
            use_keyring: false,
            bind_gitconfig: false,
            ..BindSpec::default()
        }
        .with_host_tools(&profile, None);
        let output = Command::new(bwrap)
            .env_clear().envs(build_env(&profile, &spec, &[], std::iter::empty::<(&str, &str)>()))
            .args(build_argv(&profile, &spec))
            .args(["--", "/bin/sh", "-ec", r#"
                echo ok > "$HOME/flutter/bin/cache/stamp"
                if touch "/usr/.muop-write-$$" 2>/dev/null; then rm "/usr/.muop-write-$$"; exit 1; fi
                awk '$5 == "/" && $6 ~ /^ro(,|$)/ {ok=1} END {exit !ok}' /proc/self/mountinfo
            "#]).output().unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert_eq!(
            std::fs::read_to_string(cache.join("stamp")).unwrap(),
            "ok\n"
        );
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn path_ro_binds_follow_symlink_targets_under_home() {
        let base = std::env::temp_dir().join(format!(
            "muop-bwrap-path-{}-{}",
            std::process::id(),
            chrono::Utc::now().timestamp_nanos_opt().unwrap_or_default()
        ));
        let home = base.join("home");
        let bin = home.join(".local/bin");
        let versions = home.join(".local/share/claude/versions");
        std::fs::create_dir_all(&bin).unwrap();
        std::fs::create_dir_all(&versions).unwrap();
        std::fs::write(versions.join("2.0"), b"x").unwrap();
        std::os::unix::fs::symlink(versions.join("2.0"), bin.join("claude")).unwrap();
        let real_home = std::fs::canonicalize(&home).unwrap();
        let extra = path_ro_binds(&[real_home.join(".local/bin")], &real_home, &[]);
        assert_eq!(
            extra,
            vec![
                real_home.join(".local/bin"),
                real_home.join(".local/share/claude/versions/2.0")
            ]
        );
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn git_and_ssh_binds_are_off_by_default_and_read_only_when_on() {
        let profile = test_profile();
        let argv = build_argv(&profile, &BindSpec::default());
        for p in [
            "/home/tester/.git-credentials",
            "/home/tester/.config/git",
            "/home/tester/.ssh",
        ] {
            assert!(!argv.iter().any(|a| a == p), "{p} bị bind khi tắt");
        }

        let mut spec = BindSpec::default();
        spec.apply_sharing(
            true,
            false,
            Some(PathBuf::from("/run/user/1000/agent.sock")),
        );
        let argv = build_argv(&profile, &spec);
        for p in ["/home/tester/.git-credentials", "/home/tester/.config/git"] {
            assert!(find_seq(&argv, &["--ro-bind-try", p, p]).is_some());
        }
        assert!(!argv.iter().any(|a| a == "/home/tester/.ssh"));
        assert!(!argv.iter().any(|a| a == "/run/user/1000/agent.sock"));

        let mut spec = BindSpec::default();
        spec.apply_sharing(
            false,
            true,
            Some(PathBuf::from("/run/user/1000/agent.sock")),
        );
        let argv = build_argv(&profile, &spec);
        assert!(find_seq(
            &argv,
            &["--ro-bind-try", "/home/tester/.ssh", "/home/tester/.ssh"]
        )
        .is_some());
        assert!(find_seq(
            &argv,
            &[
                "--bind-try",
                "/run/user/1000/agent.sock",
                "/run/user/1000/agent.sock"
            ]
        )
        .is_some());
        assert!(!argv.iter().any(|a| a == "/home/tester/.git-credentials"));
        let env = build_env(&profile, &spec, &[], Vec::<(String, String)>::new());
        assert_eq!(
            env.get("SSH_AUTH_SOCK").map(String::as_str),
            Some("/run/user/1000/agent.sock")
        );

        // apply_sharing chỉ bật thêm, không tắt cờ caller đã bật
        let mut spec = BindSpec {
            share_git: true,
            ..BindSpec::default()
        };
        spec.apply_sharing(false, false, None);
        assert!(spec.share_git && !spec.share_ssh);
    }

    #[test]
    fn cli_extensions_do_not_leak_agy_env_or_put_extra_env_in_argv() {
        let profile = test_profile();
        let spec = BindSpec {
            cli_bin: Some(PathBuf::from("/home/tester/.nvm/v22/bin/claude")),
            extra_ro_binds: vec![PathBuf::from(
                "/home/tester/.local/share/claude/versions/2.1.327",
            )],
            extra_env: vec![
                ("MUOP_CLI_HOST".into(), "1".into()),
                ("ANTHROPIC_API_KEY".into(), "sk-ant-top-secret".into()),
                ("HOME".into(), "/evil".into()),
            ],
            setenv_markers: vec![("MUOP_CLI_HOST".into(), "1".into())],
            inherit_agy_env: false,
            use_keyring: false,
            ..BindSpec::default()
        };
        let argv = build_argv(&profile, &spec);
        assert!(find_seq(
            &argv,
            &[
                "--ro-bind",
                "/home/tester/.nvm/v22/bin/claude",
                "/home/tester/.nvm/v22/bin/claude",
            ]
        )
        .is_some());
        assert!(find_seq(
            &argv,
            &[
                "--ro-bind-try",
                "/home/tester/.local/share/claude/versions/2.1.327",
                "/home/tester/.local/share/claude/versions/2.1.327",
            ]
        )
        .is_some());
        assert!(find_seq(&argv, &["--setenv", "MUOP_CLI_HOST", "1"]).is_some());
        assert!(!argv.iter().any(|a| a.contains("sk-ant-top-secret")));
        assert!(!argv.iter().any(|a| a == "ANTHROPIC_API_KEY"));

        let host_env = vec![
            ("LANG".into(), "en_US.UTF-8".into()),
            ("MUOP_AGY_HOST".into(), "1".into()),
            ("AGY_ENABLE_HUB".into(), "1".into()),
            ("ANTIGRAVITY_SERVER_CSRF_TOKEN".into(), "agy-secret".into()),
            ("OPENAI_API_KEY".into(), "sk-host-openai".into()),
        ];
        let env = build_env(&profile, &spec, &host_env, [("CUSTOM", "val")]);
        assert_eq!(env.get("HOME").map(String::as_str), Some("/home/tester"));
        assert_eq!(env.get("MUOP_CLI_HOST").map(String::as_str), Some("1"));
        assert!(!env.contains_key("ANTHROPIC_API_KEY"));
        assert_eq!(env.get("CUSTOM").map(String::as_str), Some("val"));
        assert!(env
            .get("PATH")
            .is_some_and(|p| !p.contains("/home/tester/.nvm/v22/bin")));
        for blocked in [
            "MUOP_AGY_HOST",
            "AGY_ENABLE_HUB",
            "ANTIGRAVITY_SERVER_CSRF_TOKEN",
            "OPENAI_API_KEY",
        ] {
            assert!(
                !env.contains_key(blocked),
                "{blocked} không được rò sang CLI khác"
            );
        }
    }
}
