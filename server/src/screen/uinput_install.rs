//! Kiểm tra trạng thái và cài đặt dịch vụ uinput mở khóa màn hình trên Linux (`muop-wake`).
//!
//! - `GET /api/screen/uinput-status`: đọc trạng thái thật từ hệ thống tệp (`/run/muop-wake-<uid>.sock`,
//!   `/usr/local/libexec/muop-wake`, `/etc/systemd/system/muop-wake@.service`) không phát phím giả,
//!   và trả về lệnh bash cài đặt phù hợp để người dùng sao chép hoặc chạy trong terminal.
//! - `muop-agent-server install-uinput`: lệnh CLI tự chứa (nhúng sẵn `muop-wake.c`, `.socket`,
//!   `@.service` lúc biên dịch) giúp máy cài qua `.deb`/OTA vẫn cài được bằng sudo mà không cần kho git.

use serde::{Deserialize, Serialize};
use std::io::Write;
use std::path::Path;
#[cfg(any(target_os = "linux", test))]
use std::path::PathBuf;
use std::process::{Command, Stdio};

#[cfg(target_os = "linux")]
const MUOP_WAKE_C: &str = include_str!("../../../packaging/gnome-wake/muop-wake.c");
#[cfg(target_os = "linux")]
const MUOP_WAKE_SOCKET: &str = include_str!("../../../packaging/gnome-wake/muop-wake.socket");
#[cfg(target_os = "linux")]
const MUOP_WAKE_SERVICE: &str = include_str!("../../../packaging/gnome-wake/muop-wake@.service");

#[cfg(target_os = "linux")]
const INSTALLED_BIN: &str = "/usr/local/libexec/muop-wake";
#[cfg(target_os = "linux")]
const INSTALLED_SERVICE: &str = "/etc/systemd/system/muop-wake@.service";
#[cfg(target_os = "linux")]
const SERVICE_DESC_MARKER: &str = "Description=Muop GNOME unlock uinput helper";
#[cfg(target_os = "linux")]
const SERVICE_RUNTIME_MARKER: &str = "RuntimeMaxSec=15";
const LINUX_ONLY: &str = "Chỉ hỗ trợ cài dịch vụ uinput trên Linux.";

#[cfg(target_os = "linux")]
const INSTALL_SCRIPT: &str = r#"
install -Dm755 "$1/muop-wake" /usr/local/libexec/muop-wake
install -m644 "$1/muop-wake.socket" "$1/muop-wake@.service" /etc/systemd/system/
systemctl daemon-reload
systemctl enable muop-wake.socket
systemctl restart muop-wake.socket
"#;

#[derive(Debug, PartialEq, Eq)]
pub enum SudoCommandError {
    WrongPassword(String),
    Failed(String),
}

pub fn is_sudo_wrong_password_stderr(stderr: &str) -> bool {
    stderr.lines().any(|line| {
        let line = line.trim().to_lowercase();
        let message = line
            .strip_prefix("sudo:")
            .or_else(|| line.strip_prefix("sudo-rs:"));
        if let Some(message) = message {
            return [
                "sorry, try again",
                "incorrect password",
                "incorrect authentication attempt",
                "authentication failure",
                "authentication failed",
                "interactive authentication is required",
                "password is required",
                "no password was provided",
                "xin lỗi, hãy thử lại",
                "mật khẩu không đúng",
                "mật khẩu không chính xác",
                "cần mật khẩu",
                "xác thực thất bại",
            ]
            .iter()
            .any(|pattern| message.contains(pattern));
        }
        [
            "sorry, try again",
            "incorrect password",
            "authentication failure",
            "authentication failed",
            "authentication failed, try again",
            "interactive authentication is required",
            "3 incorrect password attempts",
            "a password is required",
            "password is required",
            "xin lỗi, hãy thử lại",
            "mật khẩu không đúng",
            "mật khẩu không chính xác",
            "cần mật khẩu",
            "xác thực thất bại",
        ]
        .contains(&line.trim_end_matches('.'))
    })
}

/// Chạy script cố định của server, truyền tham số riêng khỏi mã shell.
pub fn run_sudo_bash(
    password: &str,
    script: &str,
    args: &[&str],
) -> Result<String, SudoCommandError> {
    use SudoCommandError::{Failed, WrongPassword};

    let tool = |name| {
        crate::infra::tools::locate_uncached(name)
            .ok_or_else(|| Failed(format!("Không tìm thấy công cụ {name}.")))
    };
    let bash = tool("bash")?;
    let is_root = unsafe { libc::geteuid() } == 0;
    let send_password = !is_root && !password.is_empty();
    if send_password && password.contains(['\r', '\n']) {
        return Err(WrongPassword(
            crate::update::apply::WRONG_PASSWORD_PHRASE.into(),
        ));
    }
    let mut command = if is_root {
        Command::new(&bash)
    } else {
        let mut sudo = Command::new(tool("sudo")?);
        if send_password {
            sudo.args(["-S", "-p", ""]);
        } else {
            sudo.arg("-n");
        }
        sudo.arg("--").arg(&bash);
        sudo
    };
    // Lệnh chạy sau sudo không được đọc stdin, kể cả khi sudo dùng phiên đã xác thực.
    let script = format!("exec </dev/null\n{script}");
    let mut child = command
        .env("LC_ALL", "C")
        .args(["-ec", &script, "bash"])
        .args(args)
        .stdin(if send_password {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| Failed(format!("Không chạy được lệnh hệ thống: {e}")))?;

    let write_result = child.stdin.take().map(|mut stdin| {
        stdin
            .write_all(password.as_bytes())
            .and_then(|()| stdin.write_all(b"\n"))
    });
    let output = child
        .wait_with_output()
        .map_err(|e| Failed(format!("Không nhận được kết quả lệnh hệ thống: {e}")))?;
    let stderr = String::from_utf8_lossy(&output.stderr);
    if output.status.success() {
        let stdout = String::from_utf8_lossy(&output.stdout);
        return Ok(sudo_output_without_password(&stdout, password));
    }
    if !is_root && is_sudo_wrong_password_stderr(&stderr) {
        return Err(WrongPassword(
            crate::update::apply::WRONG_PASSWORD_PHRASE.into(),
        ));
    }
    if !stderr.trim().is_empty() {
        return Err(Failed(sudo_output_without_password(
            stderr.trim(),
            password,
        )));
    }
    if let Some(Err(e)) = write_result {
        return Err(Failed(format!("Không gửi được mật khẩu cho sudo: {e}")));
    }
    Err(Failed(format!(
        "Lệnh hệ thống thất bại ({}).",
        output.status
    )))
}

fn sudo_output_without_password(output: &str, password: &str) -> String {
    if password.is_empty() {
        output.to_owned()
    } else {
        output.replace(password, "[REDACTED]")
    }
}

#[cfg(target_os = "linux")]
pub fn install_with_sudo_password(password: &str) -> Result<(), SudoCommandError> {
    use std::fs::{self, DirBuilder};
    use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
    use SudoCommandError::Failed;

    struct Cleanup(PathBuf);
    impl Drop for Cleanup {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    let uid = unsafe { libc::geteuid() };
    let tmp_dir = std::env::temp_dir().join(format!("muop-uinput-{}", uuid::Uuid::new_v4()));
    let failed = |step: &str, error: std::io::Error| Failed(format!("{step}: {error}"));
    DirBuilder::new()
        .mode(0o700)
        .create(&tmp_dir)
        .map_err(|e| failed("Không tạo được thư mục tạm", e))?;
    let _cleanup = Cleanup(tmp_dir.clone());
    let stage = tmp_dir
        .to_str()
        .ok_or_else(|| Failed("Đường dẫn thư mục tạm không hợp lệ.".into()))?;
    let build_dir = tmp_dir.join("build");
    DirBuilder::new()
        .mode(0o700)
        .create(&build_dir)
        .map_err(|e| failed("Không tạo được thư mục biên dịch", e))?;
    fs::write(build_dir.join("muop-wake.c"), MUOP_WAKE_C)
        .map_err(|e| failed("Không ghi được mã nguồn muop-wake.c", e))?;

    let cc = crate::infra::tools::locate_uncached("cc")
        .or_else(|| crate::infra::tools::locate_uncached("gcc"))
        .ok_or_else(|| Failed("Không tìm thấy trình biên dịch C (cc/gcc).".into()))?;
    let mut compiler = Command::new(cc);
    compiler.current_dir(&build_dir).env("TMPDIR", ".").args([
        "-Wall",
        "-Wextra",
        "-Werror",
        "-O2",
        "muop-wake.c",
        "-o",
        "muop-wake",
    ]);
    if uid == 0 {
        drop_compiler_privileges(&mut compiler, &build_dir).map_err(Failed)?;
    }
    let output = compiler
        .output()
        .map_err(|e| failed("Không chạy được trình biên dịch C", e))?;
    if !output.status.success() {
        return Err(Failed(
            "Biên dịch muop-wake.c thất bại (kiểm tra gói linux-libc-dev / build-essential)."
                .into(),
        ));
    }

    // Sao chép kết quả vào thư mục cài đặt riêng, không đi theo symlink.
    let mut binary = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(build_dir.join("muop-wake"))
        .map_err(|e| failed("Không lấy được binary muop-wake", e))?;
    if !binary.metadata().is_ok_and(|entry| entry.is_file()) {
        return Err(Failed(
            "Binary muop-wake không phải tệp thông thường.".into(),
        ));
    }
    let mut staged = fs::File::create(tmp_dir.join("muop-wake"))
        .map_err(|e| failed("Không tạo được binary muop-wake", e))?;
    std::io::copy(&mut binary, &mut staged)
        .map_err(|e| failed("Không sao chép được binary muop-wake", e))?;
    drop(staged);
    fs::write(
        tmp_dir.join("muop-wake.socket"),
        MUOP_WAKE_SOCKET.replace("@UID@", &uid.to_string()),
    )
    .map_err(|e| failed("Không ghi được muop-wake.socket", e))?;
    fs::write(tmp_dir.join("muop-wake@.service"), MUOP_WAKE_SERVICE)
        .map_err(|e| failed("Không ghi được muop-wake@.service", e))?;

    run_sudo_bash(password, INSTALL_SCRIPT, &[stage]).map(drop)
}

#[cfg(target_os = "linux")]
fn drop_compiler_privileges(compiler: &mut Command, build_dir: &Path) -> Result<(), String> {
    use std::fs::{self, Permissions};
    use std::os::unix::{
        fs::{chown, PermissionsExt},
        process::CommandExt,
    };

    let mut entry = std::mem::MaybeUninit::<libc::passwd>::uninit();
    let mut buffer = [0; 16384];
    let mut result = std::ptr::null_mut();
    let code = unsafe {
        libc::getpwnam_r(
            c"nobody".as_ptr(),
            entry.as_mut_ptr(),
            buffer.as_mut_ptr(),
            buffer.len(),
            &mut result,
        )
    };
    if code != 0 || result.is_null() {
        return Err("Không tìm thấy tài khoản nobody để biên dịch uinput.".into());
    }
    let entry = unsafe { entry.assume_init() };
    let (uid, gid) = (entry.pw_uid, entry.pw_gid);
    if uid == 0 || gid == 0 {
        return Err("Tài khoản nobody phải dùng UID và GID không đặc quyền.".into());
    }
    fs::set_permissions(build_dir.join("muop-wake.c"), Permissions::from_mode(0o444))
        .map_err(|e| format!("Không đặt được quyền đọc mã nguồn: {e}"))?;
    chown(build_dir, Some(uid), Some(gid))
        .map_err(|e| format!("Không đặt được quyền thư mục biên dịch: {e}"))?;
    // Command đổi cwd trước callback. Thư mục cha vẫn giữ quyền 0700 của root.
    unsafe {
        compiler.pre_exec(move || {
            if libc::setgroups(0, std::ptr::null()) != 0
                || libc::setgid(gid) != 0
                || libc::setuid(uid) != 0
            {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
    Ok(())
}

#[cfg(not(target_os = "linux"))]
pub fn install_with_sudo_password(_password: &str) -> Result<(), SudoCommandError> {
    Err(SudoCommandError::Failed(LINUX_ONLY.into()))
}

pub fn uninstall_with_sudo_password(password: &str) -> Result<(), SudoCommandError> {
    if !cfg!(target_os = "linux") {
        return Err(SudoCommandError::Failed(LINUX_ONLY.into()));
    }
    let script = r#"
systemctl disable --now muop-wake.socket 2>/dev/null || true
rm -f /etc/systemd/system/muop-wake.socket /etc/systemd/system/muop-wake@.service /usr/local/libexec/muop-wake
systemctl daemon-reload
"#;
    run_sudo_bash(password, script, &[]).map(drop)
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct UinputInstallStatus {
    pub ok: bool,
    pub supported: bool,
    /// `"ready"` | `"outdated"` | `"not_installed"` | `"unsupported"`
    pub state: String,
    #[serde(default)]
    pub socket_path: String,
    #[serde(default)]
    pub install_command: String,
    #[serde(default)]
    pub detail: String,
}

/// Bọc đường dẫn bằng dấu nháy đơn an toàn cho shell nếu chứa ký tự đặc biệt.
pub fn shell_quote_path(path: &Path) -> String {
    let raw = path.to_string_lossy();
    let safe = !raw.is_empty()
        && raw
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'/' | b'.' | b'_' | b'-' | b'+'));
    if safe {
        raw.into_owned()
    } else {
        format!("'{}'", raw.replace('\'', "'\\''"))
    }
}

/// Tìm `packaging/gnome-wake/install.sh` gần binary hiện tại (khi chạy từ kho nguồn),
/// nếu không có thì trả lệnh tự chứa `<muop-agent-server> install-uinput`.
pub fn resolve_install_command_from_exe(exe: Option<&Path>) -> String {
    if let Some(exe_path) = exe {
        let mut dir = exe_path.parent();
        for _ in 0..5 {
            let Some(cur) = dir else { break };
            let candidate = cur.join("packaging/gnome-wake/install.sh");
            if candidate.is_file() {
                return format!("bash {}", shell_quote_path(&candidate));
            }
            dir = cur.parent();
        }
        let standard = matches!(
            exe_path.to_str(),
            Some("/usr/bin/muop-agent-server" | "/usr/local/bin/muop-agent-server")
        );
        if standard {
            return "muop-agent-server install-uinput".to_string();
        }
        return format!("{} install-uinput", shell_quote_path(exe_path));
    }
    "muop-agent-server install-uinput".to_string()
}

#[cfg(target_os = "linux")]
pub fn inspect_uinput_status_at(
    socket_path: &Path,
    bin_path: &Path,
    service_path: &Path,
    install_command: String,
) -> UinputInstallStatus {
    let socket_str = socket_path.to_string_lossy().into_owned();
    if !socket_path.exists() || !bin_path.is_file() {
        return UinputInstallStatus {
            ok: true,
            supported: true,
            state: "not_installed".into(),
            socket_path: socket_str,
            install_command,
            detail: "Chưa cài dịch vụ uinput mở khóa màn hình (muop-wake.socket).".into(),
        };
    }

    // Kiểm tra unit systemd cài đồng thời với binary (không dò chuỗi trong ELF vì GCC -O2
    // gộp memcpy 12 byte thành lệnh nạp tức thì nên chuỗi không còn nguyên trong .rodata).
    let service_ok = std::fs::read_to_string(service_path)
        .map(|text| text.contains(SERVICE_DESC_MARKER) && text.contains(SERVICE_RUNTIME_MARKER))
        .unwrap_or(false);

    if service_ok {
        UinputInstallStatus {
            ok: true,
            supported: true,
            state: "ready".into(),
            socket_path: socket_str,
            install_command,
            detail: "Dịch vụ uinput mở khóa màn hình đã sẵn sàng.".into(),
        }
    } else {
        UinputInstallStatus {
            ok: true,
            supported: true,
            state: "outdated".into(),
            socket_path: socket_str,
            install_command,
            detail:
                "Dịch vụ uinput đang chạy bản cũ (chỉ đánh thức). Hãy cài lại để hỗ trợ nhập mật khẩu qua uinput."
                    .into(),
        }
    }
}

/// Kiểm tra trạng thái cài đặt dịch vụ uinput trên máy chủ hiện tại (không phát phím).
pub fn inspect_uinput_status() -> UinputInstallStatus {
    #[cfg(target_os = "linux")]
    {
        let uid = unsafe { libc::geteuid() };
        let socket_path = PathBuf::from(format!("/run/muop-wake-{uid}.sock"));
        let exe = std::env::current_exe().ok();
        let install_command = resolve_install_command_from_exe(exe.as_deref());
        inspect_uinput_status_at(
            &socket_path,
            Path::new(INSTALLED_BIN),
            Path::new(INSTALLED_SERVICE),
            install_command,
        )
    }
    #[cfg(not(target_os = "linux"))]
    {
        UinputInstallStatus {
            ok: true,
            supported: false,
            state: "unsupported".into(),
            socket_path: String::new(),
            install_command: String::new(),
            detail: String::new(),
        }
    }
}

/// Cài đặt dịch vụ uinput mở khóa màn hình trên máy Linux bằng tài khoản desktop hiện tại.
/// Người dùng tự nhập mật khẩu sudo khi `sudo` yêu cầu trong terminal.
#[cfg(target_os = "linux")]
pub fn run_cli_install() -> Result<(), String> {
    use std::os::unix::fs::FileTypeExt;
    use std::process::Command;

    let uid = unsafe { libc::geteuid() };
    if uid == 0 {
        return Err("Hãy chạy bằng tài khoản desktop (không chạy trực tiếp bằng root).".into());
    }
    let uinput_meta = std::fs::metadata("/dev/uinput")
        .map_err(|_| "Không tìm thấy thiết bị /dev/uinput trên máy này.".to_string())?;
    if !uinput_meta.file_type().is_char_device() {
        return Err("/dev/uinput không phải thiết bị ký tự hợp lệ.".into());
    }

    let cc = crate::infra::tools::locate_uncached("cc")
        .or_else(|| crate::infra::tools::locate_uncached("gcc"))
        .ok_or_else(|| "Không tìm thấy trình biên dịch C (cc/gcc).".to_string())?;
    let sudo = crate::infra::tools::locate_uncached("sudo")
        .ok_or_else(|| "Không tìm thấy công cụ sudo.".to_string())?;

    let tmp_dir = std::env::temp_dir().join(format!("muop-uinput-install-{}", std::process::id()));
    std::fs::create_dir_all(&tmp_dir).map_err(|e| format!("Không tạo được thư mục tạm: {e}"))?;
    struct Cleanup(PathBuf);
    impl Drop for Cleanup {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }
    let _cleanup = Cleanup(tmp_dir.clone());

    let src_path = tmp_dir.join("muop-wake.c");
    let bin_path = tmp_dir.join("muop-wake");
    let socket_path = tmp_dir.join("muop-wake.socket");
    let service_path = tmp_dir.join("muop-wake@.service");

    std::fs::write(&src_path, MUOP_WAKE_C)
        .map_err(|e| format!("Không ghi được mã nguồn muop-wake.c: {e}"))?;
    std::fs::write(
        &socket_path,
        MUOP_WAKE_SOCKET.replace("@UID@", &uid.to_string()),
    )
    .map_err(|e| format!("Không ghi được muop-wake.socket: {e}"))?;
    std::fs::write(&service_path, MUOP_WAKE_SERVICE)
        .map_err(|e| format!("Không ghi được muop-wake@.service: {e}"))?;

    println!("Đang biên dịch helper uinput (muop-wake)…");
    let compile_status = Command::new(&cc)
        .args(["-Wall", "-Wextra", "-Werror", "-O2"])
        .arg(&src_path)
        .arg("-o")
        .arg(&bin_path)
        .status()
        .map_err(|e| format!("Không chạy được trình biên dịch C: {e}"))?;
    if !compile_status.success() {
        return Err(
            "Biên dịch muop-wake.c thất bại (kiểm tra gói linux-libc-dev / build-essential)."
                .into(),
        );
    }

    println!("Đang cài đặt dịch vụ systemd (muop-wake.socket) bằng sudo…");
    let sudo_status = Command::new(&sudo)
        .args(["/bin/bash", "-ec", INSTALL_SCRIPT, "bash"])
        .arg(&tmp_dir)
        .status()
        .map_err(|e| format!("Không chạy được sudo: {e}"))?;
    if !sudo_status.success() {
        return Err("Cài đặt dịch vụ uinput bằng sudo không thành công.".into());
    }

    println!("✓ Đã cài đặt dịch vụ uinput mở khóa màn hình (muop-wake.socket).");
    Ok(())
}

#[cfg(not(target_os = "linux"))]
pub fn run_cli_install() -> Result<(), String> {
    Err(LINUX_ONLY.into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[test]
    fn classifies_sudo_password_errors_in_english_and_vietnamese() {
        for message in [
            "Sorry, try again.",
            "sudo: incorrect password",
            "sudo: PAM authentication failure",
            "sudo: 3 incorrect password attempts",
            "sudo: maximum 3 incorrect authentication attempts",
            "sudo: a password is required",
            "sudo: password is required",
            "sudo: interactive authentication is required",
            "Authentication failed, try again.",
            "sudo: no password was provided",
            "Xin lỗi, hãy thử lại.",
            "sudo: Mật khẩu không đúng",
            "sudo: Mật khẩu không chính xác",
            "sudo: Cần mật khẩu để tiếp tục",
            "sudo: Xác thực thất bại",
        ] {
            assert!(is_sudo_wrong_password_stderr(message), "{message}");
        }
    }

    #[test]
    fn sudo_password_classifier_ignores_other_command_errors() {
        for message in [
            "",
            "sudo: user is not in the sudoers file.",
            "sudo: unable to execute bash: Permission denied",
            "Failed to restart muop-wake.socket: Unit not found.",
            "Error: Connection activation failed: authentication failure",
            "nmcli: a password is required to connect to this Wi-Fi network",
        ] {
            assert!(!is_sudo_wrong_password_stderr(message), "{message}");
        }
    }

    fn unique_tmp(label: &str) -> PathBuf {
        static SEQ: AtomicUsize = AtomicUsize::new(0);
        let n = SEQ.fetch_add(1, Ordering::Relaxed);
        std::env::temp_dir().join(format!(
            "muop-uinput-test-{label}-{}-{n}",
            std::process::id()
        ))
    }

    #[test]
    fn shell_quote_path_handles_plain_and_spaced_paths() {
        assert_eq!(
            shell_quote_path(Path::new("/usr/local/bin/muop-agent-server")),
            "/usr/local/bin/muop-agent-server"
        );
        assert_eq!(
            shell_quote_path(Path::new("/home/my user/it's/install.sh")),
            "'/home/my user/it'\\''s/install.sh'"
        );
    }

    #[test]
    fn resolve_install_command_prefers_repo_script_then_cli_subcommand() {
        let dir = unique_tmp("resolve");
        let script = dir.join("packaging/gnome-wake/install.sh");
        let exe = dir.join("server/target/release/muop-agent-server");
        std::fs::create_dir_all(script.parent().unwrap()).unwrap();
        std::fs::create_dir_all(exe.parent().unwrap()).unwrap();
        std::fs::write(&script, "#!/bin/bash\n").unwrap();

        let cmd = resolve_install_command_from_exe(Some(&exe));
        assert_eq!(cmd, format!("bash {}", shell_quote_path(&script)));

        std::fs::remove_dir_all(&dir).unwrap();

        assert_eq!(
            resolve_install_command_from_exe(Some(Path::new("/usr/bin/muop-agent-server"))),
            "muop-agent-server install-uinput"
        );
        assert_eq!(
            resolve_install_command_from_exe(Some(Path::new("/opt/muop app/muop-agent-server"))),
            "'/opt/muop app/muop-agent-server' install-uinput"
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn inspect_uinput_status_distinguishes_not_installed_outdated_and_ready() {
        let dir = unique_tmp("inspect");
        std::fs::create_dir_all(&dir).unwrap();
        let sock = dir.join("muop-wake.sock");
        let bin = dir.join("muop-wake");
        let svc = dir.join("muop-wake@.service");

        // Chưa cài
        let s0 = inspect_uinput_status_at(&sock, &bin, &svc, "bash install.sh".into());
        assert_eq!(s0.state, "not_installed");
        assert!(s0.supported);
        assert_eq!(s0.install_command, "bash install.sh");

        // Bản cũ (chỉ đánh thức)
        std::fs::write(&sock, b"").unwrap();
        std::fs::write(&bin, b"binary").unwrap();
        std::fs::write(
            &svc,
            "Description=Muop GNOME wake (Shift only)\nRuntimeMaxSec=3\n",
        )
        .unwrap();
        let s1 = inspect_uinput_status_at(&sock, &bin, &svc, "bash install.sh".into());
        assert_eq!(s1.state, "outdated");

        // Mới đổi mô tả nhưng chưa nâng RuntimeMaxSec=15
        std::fs::write(
            &svc,
            "Description=Muop GNOME unlock uinput helper\nRuntimeMaxSec=3\n",
        )
        .unwrap();
        let s2 = inspect_uinput_status_at(&sock, &bin, &svc, "bash install.sh".into());
        assert_eq!(s2.state, "outdated");

        // Đầy đủ bản mới
        std::fs::write(&svc, MUOP_WAKE_SERVICE).unwrap();
        let s3 = inspect_uinput_status_at(&sock, &bin, &svc, "bash install.sh".into());
        assert_eq!(s3.state, "ready");

        std::fs::remove_dir_all(&dir).unwrap();
    }
}
