//! Kiểm tra trạng thái và cài đặt dịch vụ uinput mở khóa màn hình trên Linux (`muop-wake`).
//!
//! - `GET /api/screen/uinput-status`: đọc trạng thái thật từ hệ thống tệp (`/run/muop-wake-<uid>.sock`,
//!   `/usr/local/libexec/muop-wake`, `/etc/systemd/system/muop-wake@.service`) không phát phím giả,
//!   và trả về lệnh bash cài đặt phù hợp để người dùng sao chép hoặc chạy trong terminal.
//! - `muop-agent-server install-uinput`: lệnh CLI tự chứa (nhúng sẵn `muop-wake.c`, `.socket`,
//!   `@.service` lúc biên dịch) giúp máy cài qua `.deb`/OTA vẫn cài được bằng sudo mà không cần kho git.

use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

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
    let install_script = r#"
install -Dm755 "$1/muop-wake" /usr/local/libexec/muop-wake
install -m644 "$1/muop-wake.socket" "$1/muop-wake@.service" /etc/systemd/system/
systemctl daemon-reload
systemctl enable muop-wake.socket
systemctl restart muop-wake.socket
"#;
    let sudo_status = Command::new(&sudo)
        .args(["/bin/bash", "-ec", install_script, "bash"])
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
    Err("Chỉ hỗ trợ cài dịch vụ uinput trên Linux.".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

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
