//! Áp dụng bản cập nhật OTA tách rời khỏi cây tiến trình server (systemd-run / launchctl),
//! quản lý mật khẩu sudo qua file 0600 và đối soát kết quả sau khởi động lại.

use std::fs::{self, OpenOptions};
use std::io::Write;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use serde::{Deserialize, Serialize};

use crate::chat::AppState;
use crate::delegation::lock::is_locking_status;
use crate::infra::store;
use crate::update::state::{DownloadedAsset, InstalledComponents, UpdateKnobs, UpdateStatus};

pub const LINUX_INSTALLED_APPLY_SCRIPT: &str = "/usr/lib/muop-agent/update/apply.sh";
pub const MACOS_INSTALLED_APPLY_SCRIPT: &str =
    "/Library/Application Support/MuopAgent/update/apply.sh";

const EMBEDDED_APPLY_LINUX: &str = include_str!("../../../packaging/update/apply-linux.sh");
const EMBEDDED_APPLY_MACOS: &str = include_str!("../../../packaging/update/apply-macos.sh");

pub const RESULT_FILE_NAME: &str = "apply-result.json";
pub const LOG_FILE_NAME: &str = "apply.log";
pub const WRONG_PASSWORD_PHRASE: &str = "Mật khẩu không đúng";

/// Body của `POST /api/update/apply`.
#[derive(Debug, Clone, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ApplyRequest {
    #[serde(default)]
    pub password: Option<String>,
    #[serde(default)]
    pub save_password: bool,
    #[serde(default)]
    pub force: bool,
}

/// Phản hồi của `POST /api/update/apply`.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ApplyResponse {
    pub ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub needs_password: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub password_kind: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub blocked_reason: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    pub status: UpdateStatus,
}

/// Nội dung JSON do `apply.sh` ghi vào `--result-file`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ApplyResultFile {
    pub status: String,
    #[serde(default)]
    pub version: String,
    #[serde(default)]
    pub error: String,
    #[serde(default)]
    pub finished_at: String,
}

/// Nguồn script `apply.sh` sẽ được sao chép vào `updates/<ver>/apply.sh`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ApplyScriptSource {
    File(PathBuf),
    Embedded(&'static str),
}

/// Kết quả kiểm tra mật khẩu trước khi chạy `apply.sh`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PasswordPlan {
    NeedsPassword,
    Ready {
        password: String,
        save_to_db: bool,
        used_saved: bool,
    },
}

/// Tham số dựng lệnh tách rời để chạy `apply.sh`.
#[derive(Debug, Clone)]
pub struct ApplyInvocation {
    pub unit_suffix: String,
    pub script_copy: PathBuf,
    pub result_file: PathBuf,
    pub log_file: PathBuf,
    pub prev_dir: PathBuf,
    pub target_version: String,
    pub base_url: String,
    pub health_url: String,
    pub password_file: PathBuf,
    pub server_deb: Option<PathBuf>,
    pub ui_deb: Option<PathBuf>,
    pub macos_pkg: Option<PathBuf>,
    pub components: InstalledComponents,
}

/// Tính lý do chặn cập nhật từ số lượt chat và số kế hoạch PM đang chạy (hàm thuần).
pub fn format_blocked_reason(active_chat_turns: usize, active_pm_plans: usize) -> Option<String> {
    match (active_chat_turns, active_pm_plans) {
        (0, 0) => None,
        (t, 0) => Some(format!(
            "Đang có {t} lượt chat đang chạy. Hãy đợi hoàn tất hoặc chọn cập nhật bắt buộc."
        )),
        (0, p) => Some(format!(
            "Đang có {p} kế hoạch PM đang chạy. Hãy đợi hoàn tất hoặc chọn cập nhật bắt buộc."
        )),
        (t, p) => Some(format!(
            "Đang có {t} lượt chat và {p} kế hoạch PM đang chạy. Hãy đợi hoàn tất hoặc chọn cập nhật bắt buộc."
        )),
    }
}

/// Thu thập số lượt chat đang chạy và số kế hoạch PM đang ở trạng thái khóa.
/// Gọi trong `spawn_blocking` vì đọc SQLite (`active_pm_plans`).
pub fn collect_blocked_reason(state: &AppState) -> Option<String> {
    let active_streams = state
        .active_streams
        .lock()
        .map(|m| m.values().filter(|s| s.is_running).count())
        .unwrap_or(0);
    let running_pids = state.running_pids.lock().map(|m| m.len()).unwrap_or(0);
    let active_turns = active_streams.max(running_pids);

    let active_plans = store::active_pm_plans()
        .into_iter()
        .filter(|p| is_locking_status(&p.status))
        .count();

    format_blocked_reason(active_turns, active_plans)
}

/// Kiểm tra máy hiện tại có cần mật khẩu sudo hay không (root hoặc `sudo -n true` -> không cần).
pub fn needs_sudo_password() -> bool {
    // SAFETY: geteuid luôn an toàn, không có tác dụng phụ.
    if unsafe { libc::geteuid() } == 0 {
        return false;
    }
    !Command::new("sudo")
        .args(["-n", "true"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
}

/// Quyết định mật khẩu dùng để gọi `apply.sh` (hàm thuần để test).
pub fn resolve_password_plan(
    typed_password: Option<&str>,
    save_password: bool,
    saved_password: &str,
    sudo_needs_password: bool,
) -> PasswordPlan {
    if let Some(pw) = typed_password.filter(|s| !s.is_empty()) {
        return PasswordPlan::Ready {
            password: pw.to_string(),
            save_to_db: save_password,
            used_saved: save_password,
        };
    }
    if !saved_password.is_empty() {
        return PasswordPlan::Ready {
            password: saved_password.to_string(),
            save_to_db: false,
            used_saved: true,
        };
    }
    if sudo_needs_password {
        PasswordPlan::NeedsPassword
    } else {
        PasswordPlan::Ready {
            password: String::new(),
            save_to_db: false,
            used_saved: false,
        }
    }
}

/// Đọc mật khẩu đã lưu của dòng "Máy này" trong bảng `ssh_hosts`.
pub fn load_local_sudo_password() -> (Option<i64>, String) {
    let Some(host_id) = crate::setup::ssh::ensure_local_host() else {
        return (None, String::new());
    };
    let pw = store::get_ssh_host(host_id)
        .map(|row| row.password)
        .unwrap_or_default();
    (Some(host_id), pw)
}

/// Lưu mật khẩu vào dòng "Máy này" (chỉ gọi khi `savePassword == true`).
pub fn save_local_sudo_password(host_id: Option<i64>, password: &str) -> Result<(), String> {
    let id = host_id
        .or_else(crate::setup::ssh::ensure_local_host)
        .ok_or_else(|| "Không tìm thấy mục 'Máy này' để lưu mật khẩu.".to_string())?;
    if !store::set_ssh_password(id, password) {
        return Err("Không lưu được mật khẩu vào cơ sở dữ liệu.".to_string());
    }
    Ok(())
}

/// Xóa mật khẩu đã lưu của dòng "Máy này" khi sudo báo sai mật khẩu.
pub fn clear_local_sudo_password() {
    if let Some(id) = crate::setup::ssh::local_host_id() {
        let _ = store::set_ssh_password(id, "");
    }
}

/// Tạo file mật khẩu quyền 0600 (tạo nguyên tử ngay với mode 0600, không bao giờ world-readable).
pub fn write_password_file(updates_root: &Path, password: &str) -> Result<PathBuf, String> {
    fs::create_dir_all(updates_root).map_err(|e| format!("Không tạo được thư mục updates: {e}"))?;
    let path = updates_root.join(format!(".pw-{}", uuid::Uuid::new_v4()));
    let mut file = OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(&path)
        .map_err(|e| format!("Không tạo được tệp mật khẩu tạm: {e}"))?;
    let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o600));
    if !password.is_empty() {
        file.write_all(password.as_bytes())
            .and_then(|_| file.write_all(b"\n"))
            .map_err(|e| {
                let _ = fs::remove_file(&path);
                format!("Không ghi được tệp mật khẩu tạm: {e}")
            })?;
    }
    file.flush().map_err(|e| {
        let _ = fs::remove_file(&path);
        format!("Không hoàn tất ghi tệp mật khẩu tạm: {e}")
    })?;
    Ok(path)
}

/// Chọn nguồn `apply.sh`: ưu tiên núm cô lập, tiếp tới script gói hệ thống, sau cùng là bản nhúng.
pub fn resolve_apply_script(platform_name: &str, knobs: &UpdateKnobs) -> ApplyScriptSource {
    if knobs.isolated {
        if let Some(ref custom) = knobs.apply_script {
            return ApplyScriptSource::File(custom.clone());
        }
    }
    let system_path = match platform_name {
        "macos" => Path::new(MACOS_INSTALLED_APPLY_SCRIPT),
        _ => Path::new(LINUX_INSTALLED_APPLY_SCRIPT),
    };
    if system_path.is_file() {
        return ApplyScriptSource::File(system_path.to_path_buf());
    }
    match platform_name {
        "macos" => ApplyScriptSource::Embedded(EMBEDDED_APPLY_MACOS),
        _ => ApplyScriptSource::Embedded(EMBEDDED_APPLY_LINUX),
    }
}

/// Sao chép script cài đặt vào `updates/<ver>/apply.sh` với quyền thực thi 0700.
pub fn stage_apply_script(
    version_dir: &Path,
    source: &ApplyScriptSource,
) -> Result<PathBuf, String> {
    fs::create_dir_all(version_dir).map_err(|e| format!("Không tạo được thư mục cài đặt: {e}"))?;
    let dst = version_dir.join("apply.sh");
    match source {
        ApplyScriptSource::File(src) => {
            fs::copy(src, &dst).map_err(|e| {
                format!(
                    "Không sao chép được script cài đặt từ '{}': {e}",
                    src.display()
                )
            })?;
        }
        ApplyScriptSource::Embedded(content) => {
            fs::write(&dst, content)
                .map_err(|e| format!("Không ghi được script cài đặt tạm: {e}"))?;
        }
    }
    fs::set_permissions(&dst, fs::Permissions::from_mode(0o700))
        .map_err(|e| format!("Không đặt được quyền thực thi cho script cài đặt: {e}"))?;
    Ok(dst)
}

/// Ánh xạ danh sách gói đã tải sang các đường dẫn `--server`, `--ui`, `--pkg`.
pub fn map_downloaded_paths(
    updates_root: &Path,
    version: &str,
    assets: &[DownloadedAsset],
) -> (Option<PathBuf>, Option<PathBuf>, Option<PathBuf>) {
    let dir = updates_root.join(version);
    let mut server_deb = None;
    let mut ui_deb = None;
    let mut macos_pkg = None;
    for a in assets {
        let p = dir.join(&a.file);
        match a.key.as_str() {
            "linux-amd64-server" => server_deb = Some(p),
            "linux-amd64-ui" => ui_deb = Some(p),
            "macos-arm64-pkg" => macos_pkg = Some(p),
            _ => {}
        }
    }
    (server_deb, ui_deb, macos_pkg)
}

/// Dựng danh sách cờ truyền cho `apply.sh` (TUYỆT ĐỐI không chứa mật khẩu).
pub fn build_script_args(inv: &ApplyInvocation) -> Vec<String> {
    let mut args = vec![
        "--result-file".to_string(),
        inv.result_file.to_string_lossy().into_owned(),
        "--log-file".to_string(),
        inv.log_file.to_string_lossy().into_owned(),
        "--prev-dir".to_string(),
        inv.prev_dir.to_string_lossy().into_owned(),
        "--target-version".to_string(),
        inv.target_version.clone(),
        "--base-url".to_string(),
        inv.base_url.clone(),
        "--health-url".to_string(),
        inv.health_url.clone(),
        "--password-file".to_string(),
        inv.password_file.to_string_lossy().into_owned(),
    ];
    if let Some(ref p) = inv.server_deb {
        args.push("--server".to_string());
        args.push(p.to_string_lossy().into_owned());
    }
    if let Some(ref p) = inv.ui_deb {
        args.push("--ui".to_string());
        args.push(p.to_string_lossy().into_owned());
    }
    if let Some(ref p) = inv.macos_pkg {
        args.push("--pkg".to_string());
        args.push(p.to_string_lossy().into_owned());
    }
    let csv = inv.components.as_csv();
    if !csv.is_empty() {
        args.push("--components".to_string());
        args.push(csv);
    }
    args
}

/// Dựng lệnh tách rời theo nền tảng (`systemd-run --user` trên Linux, `launchctl submit` trên macOS).
pub fn build_detached_command(platform_name: &str, inv: &ApplyInvocation) -> (String, Vec<String>) {
    let script_args = build_script_args(inv);
    match platform_name {
        "macos" => {
            let log = inv.log_file.to_string_lossy().into_owned();
            let mut args = vec![
                "submit".to_string(),
                "-l".to_string(),
                "vn.muop.agent-update".to_string(),
                "-o".to_string(),
                log.clone(),
                "-e".to_string(),
                log,
                "--".to_string(),
                "/bin/sh".to_string(),
                inv.script_copy.to_string_lossy().into_owned(),
            ];
            args.extend(script_args);
            ("launchctl".to_string(), args)
        }
        _ => {
            let mut args = vec![
                "--user".to_string(),
                "--collect".to_string(),
                format!("--unit=muop-agent-update-{}", inv.unit_suffix),
                "sh".to_string(),
                inv.script_copy.to_string_lossy().into_owned(),
            ];
            args.extend(script_args);
            ("systemd-run".to_string(), args)
        }
    }
}

/// Khởi chạy `apply.sh` tách rời khỏi cây tiến trình của server.
/// Nếu `systemd-run`/`launchctl` không khả dụng (môi trường test/container không có bus),
/// rơi về `setsid` tách session để tiến trình con vẫn sống độc lập.
pub fn spawn_detached(platform_name: &str, inv: &ApplyInvocation) -> Result<(), String> {
    if platform_name == "macos" {
        // Xóa nhãn job cũ nếu còn lưu từ lần cập nhật trước để launchctl submit không báo trùng.
        let _ = Command::new("launchctl")
            .args(["remove", "vn.muop.agent-update"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    }

    let (prog, args) = build_detached_command(platform_name, inv);
    let primary = Command::new(&prog)
        .args(&args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .output();

    match primary {
        Ok(out) if out.status.success() => return Ok(()),
        Ok(out) => {
            let detail = String::from_utf8_lossy(&out.stderr).trim().to_string();
            tracing::warn!(
                "Không thể chạy tách rời qua {prog} ({detail}); chuyển sang setsid dự phòng"
            );
        }
        Err(e) => {
            tracing::warn!("Không tìm thấy {prog} ({e}); chuyển sang setsid dự phòng");
        }
    }

    spawn_setsid_fallback(inv)
}

fn spawn_setsid_fallback(inv: &ApplyInvocation) -> Result<(), String> {
    let mut cmd = Command::new("/bin/sh");
    cmd.arg(&inv.script_copy)
        .args(build_script_args(inv))
        .stdin(Stdio::null());

    if let Some(parent) = inv.log_file.parent() {
        let _ = fs::create_dir_all(parent);
    }
    match OpenOptions::new()
        .create(true)
        .append(true)
        .open(&inv.log_file)
    {
        Ok(log_out) => {
            if let Ok(log_err) = log_out.try_clone() {
                cmd.stdout(Stdio::from(log_out))
                    .stderr(Stdio::from(log_err));
            } else {
                cmd.stdout(Stdio::null()).stderr(Stdio::null());
            }
        }
        Err(_) => {
            cmd.stdout(Stdio::null()).stderr(Stdio::null());
        }
    }

    // SAFETY: setsid() là async-signal-safe và chỉ tách tiến trình con sang session mới.
    unsafe {
        cmd.pre_exec(|| {
            libc::setsid();
            Ok(())
        });
    }

    cmd.spawn()
        .map(|_| ())
        .map_err(|e| format!("Không thể khởi chạy script cài đặt bản cập nhật: {e}"))
}

/// Đọc và phân tích tệp kết quả JSON do `apply.sh` ghi ra.
pub fn read_result_file(path: &Path) -> Option<ApplyResultFile> {
    let raw = fs::read_to_string(path).ok()?;
    serde_json::from_str::<ApplyResultFile>(&raw).ok()
}

/// Kiểm tra thông báo lỗi có phải lỗi sai mật khẩu sudo hay không.
pub fn is_wrong_password_error(error: &str) -> bool {
    error
        .to_ascii_lowercase()
        .contains(&WRONG_PASSWORD_PHRASE.to_ascii_lowercase())
}

/// Chuyển thư mục gói vừa cài thành công (`updates/<version>`) thành `updates/current/` để làm bản rollback sau này.
pub fn promote_to_current(updates_root: &Path, version: &str) -> Result<(), String> {
    let src = updates_root.join(version);
    if !src.is_dir() {
        return Ok(());
    }
    let current = updates_root.join("current");
    let backup = updates_root.join(".current-old");
    if backup.exists() {
        let _ = fs::remove_dir_all(&backup);
    }
    if current.exists() {
        fs::rename(&current, &backup)
            .map_err(|e| format!("Không dọn được thư mục current cũ: {e}"))?;
    }
    if let Err(e) = fs::rename(&src, &current) {
        // Phục hồi thư mục current cũ nếu đổi tên thất bại
        if backup.exists() {
            let _ = fs::rename(&backup, &current);
        }
        return Err(format!("Không chuyển được gói vừa cài sang current/: {e}"));
    }
    let _ = fs::remove_dir_all(&backup);
    // Không giữ lại bản sao apply.sh trong current/
    let _ = fs::remove_file(current.join("apply.sh"));
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    struct TempDir(PathBuf);
    impl TempDir {
        fn new(prefix: &str) -> Self {
            let dir = std::env::temp_dir().join(format!("{prefix}-{}", uuid::Uuid::new_v4()));
            fs::create_dir_all(&dir).unwrap();
            Self(dir)
        }
    }
    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn blocking_conditions_produce_clear_vietnamese_reasons() {
        assert_eq!(format_blocked_reason(0, 0), None);
        let r1 = format_blocked_reason(2, 0).unwrap();
        assert!(r1.contains("2 lượt chat"), "{r1}");
        let r2 = format_blocked_reason(0, 1).unwrap();
        assert!(r2.contains("1 kế hoạch PM"), "{r2}");
        let r3 = format_blocked_reason(1, 3).unwrap();
        assert!(
            r3.contains("1 lượt chat") && r3.contains("3 kế hoạch PM"),
            "{r3}"
        );
    }

    #[test]
    fn password_plan_handles_saved_typed_and_nopass() {
        assert_eq!(
            resolve_password_plan(None, false, "", true),
            PasswordPlan::NeedsPassword
        );
        assert_eq!(
            resolve_password_plan(Some(""), false, "", true),
            PasswordPlan::NeedsPassword
        );
        assert_eq!(
            resolve_password_plan(None, false, "", false),
            PasswordPlan::Ready {
                password: String::new(),
                save_to_db: false,
                used_saved: false,
            }
        );
        assert_eq!(
            resolve_password_plan(None, false, "saved-pw", true),
            PasswordPlan::Ready {
                password: "saved-pw".to_string(),
                save_to_db: false,
                used_saved: true,
            }
        );
        assert_eq!(
            resolve_password_plan(Some("typed-pw"), false, "saved-pw", true),
            PasswordPlan::Ready {
                password: "typed-pw".to_string(),
                save_to_db: false,
                used_saved: false,
            }
        );
        assert_eq!(
            resolve_password_plan(Some("typed-pw"), true, "", true),
            PasswordPlan::Ready {
                password: "typed-pw".to_string(),
                save_to_db: true,
                used_saved: true,
            }
        );
    }

    #[test]
    fn detached_command_matches_contract_and_never_leaks_password_in_argv() {
        let tmp = TempDir::new("muop-upd-argv");
        let secret = "SuperSecretSudoPass_9988!";
        let pw_file = write_password_file(&tmp.0, secret).unwrap();

        // Kiểm tra quyền file mật khẩu phải đúng 0600
        let mode = fs::metadata(&pw_file).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o600);
        assert_eq!(fs::read_to_string(&pw_file).unwrap().trim(), secret);

        let inv_linux = ApplyInvocation {
            unit_suffix: "1700000000".to_string(),
            script_copy: tmp.0.join("1.2.0-1/apply.sh"),
            result_file: tmp.0.join("apply-result.json"),
            log_file: tmp.0.join("apply.log"),
            prev_dir: tmp.0.join("current"),
            target_version: "1.2.0-1".to_string(),
            base_url: "https://dl.muop.vn".to_string(),
            health_url: "http://127.0.0.1:8787/api/ping".to_string(),
            password_file: pw_file.clone(),
            server_deb: Some(tmp.0.join("1.2.0-1/muop-agent-server_1.2.0-1_amd64.deb")),
            ui_deb: Some(tmp.0.join("1.2.0-1/muop-agent-ui_1.2.0-1_amd64.deb")),
            macos_pkg: None,
            components: InstalledComponents {
                server: true,
                ui: true,
            },
        };

        let (prog, args) = build_detached_command("linux", &inv_linux);
        assert_eq!(prog, "systemd-run");
        assert_eq!(args[0], "--user");
        assert_eq!(args[1], "--collect");
        assert_eq!(args[2], "--unit=muop-agent-update-1700000000");
        assert_eq!(args[3], "sh");
        assert!(args.contains(&"--password-file".to_string()));
        assert!(args.contains(&"--server".to_string()));
        assert!(args.contains(&"--ui".to_string()));
        assert!(args.contains(&"--components".to_string()));
        assert!(args.contains(&"server,ui".to_string()));
        assert!(
            !prog.contains(secret) && args.iter().all(|a| !a.contains(secret)),
            "Mật khẩu tuyệt đối không được xuất hiện trong argv!"
        );

        let inv_macos = ApplyInvocation {
            server_deb: None,
            ui_deb: None,
            macos_pkg: Some(tmp.0.join("1.2.0-1/muop-agent-macos-1.2.0-1.pkg")),
            ..inv_linux
        };
        let (prog_mac, args_mac) = build_detached_command("macos", &inv_macos);
        assert_eq!(prog_mac, "launchctl");
        assert_eq!(args_mac[0], "submit");
        assert_eq!(args_mac[1], "-l");
        assert_eq!(args_mac[2], "vn.muop.agent-update");
        assert!(args_mac.contains(&"--pkg".to_string()));
        assert!(
            !prog_mac.contains(secret) && args_mac.iter().all(|a| !a.contains(secret)),
            "Mật khẩu tuyệt đối không được xuất hiện trong argv macOS!"
        );
    }

    #[test]
    fn promote_to_current_replaces_old_current_and_strips_apply_sh() {
        let tmp = TempDir::new("muop-upd-promote");
        fs::create_dir_all(tmp.0.join("current")).unwrap();
        fs::write(tmp.0.join("current/old.deb"), b"old").unwrap();
        fs::create_dir_all(tmp.0.join("1.2.0-1")).unwrap();
        fs::write(tmp.0.join("1.2.0-1/new.deb"), b"new").unwrap();
        fs::write(tmp.0.join("1.2.0-1/apply.sh"), b"#!/bin/sh").unwrap();

        promote_to_current(&tmp.0, "1.2.0-1").unwrap();

        assert!(!tmp.0.join("1.2.0-1").exists());
        assert!(tmp.0.join("current/new.deb").is_file());
        assert!(!tmp.0.join("current/old.deb").exists());
        assert!(!tmp.0.join("current/apply.sh").exists());
    }

    #[test]
    fn read_result_file_parses_all_outcomes() {
        let tmp = TempDir::new("muop-upd-res");
        let p = tmp.0.join("apply-result.json");
        fs::write(
            &p,
            r#"{"status":"rolledback","version":"1.2.0-1","error":"Healthcheck lỗi","finishedAt":"2026-12-25T10:00:00Z"}"#,
        )
        .unwrap();
        let parsed = read_result_file(&p).unwrap();
        assert_eq!(parsed.status, "rolledback");
        assert_eq!(parsed.version, "1.2.0-1");
        assert_eq!(parsed.error, "Healthcheck lỗi");
        assert_eq!(parsed.finished_at, "2026-12-25T10:00:00Z");
        assert!(is_wrong_password_error("Mật khẩu không đúng"));
        assert!(!is_wrong_password_error("Healthcheck lỗi"));
    }
}
