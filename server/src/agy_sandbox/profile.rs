//! Hồ sơ thư mục của một tài khoản `agy` chạy trong sandbox `bwrap`.
//!
//! Bố cục trên đĩa:
//! `<app_data_dir>/agy-sandboxes/<id>/home` (quyền `0700`).

use crate::infra::paths;
use std::path::{Path, PathBuf};

/// Độ dài tối đa của `id` sandbox.
pub const MAX_ID_LEN: usize = 32;

/// Thư mục con trong `app_data_dir()` chứa toàn bộ hồ sơ sandbox.
pub const SANDBOXES_DIR_NAME: &str = "agy-sandboxes";

/// Thư mục gốc chứa mọi sandbox của server: `<app_data_dir>/agy-sandboxes`.
pub fn sandboxes_root() -> PathBuf {
    paths::app_data_dir().join(SANDBOXES_DIR_NAME)
}

/// Kiểm tra `id` sandbox hợp lệ:
/// - Không rỗng, tối đa [`MAX_ID_LEN`] (32) ký tự.
/// - Chỉ gồm chữ thường ASCII (`a-z`), chữ số (`0-9`) và gạch ngang (`-`).
/// - Không bắt đầu hoặc kết thúc bằng `-` (tránh nhầm với cờ dòng lệnh).
pub fn validate_id(id: &str) -> Result<(), String> {
    if id.is_empty() {
        return Err("Mã sandbox không được để trống".to_string());
    }
    if id.len() > MAX_ID_LEN {
        return Err(format!("Mã sandbox không được dài quá {MAX_ID_LEN} ký tự"));
    }
    if !id
        .bytes()
        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
    {
        return Err("Mã sandbox chỉ được chứa chữ thường (a-z), số (0-9) và gạch ngang (-)".into());
    }
    if id.starts_with('-') || id.ends_with('-') {
        return Err("Mã sandbox không được bắt đầu hoặc kết thúc bằng gạch ngang (-)".into());
    }
    Ok(())
}

/// Hồ sơ của một tài khoản `agy` cô lập trong sandbox.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SandboxProfile {
    /// Mã định danh sandbox (đã kiểm tra hợp lệ qua [`validate_id`]).
    pub id: String,
    /// Thư mục gốc của sandbox: `<sandboxes_root>/<id>`.
    root_dir: PathBuf,
    /// Đường dẫn `HOME` thật trên máy chủ (đích mount của `home_dir()` bên trong sandbox).
    host_home: PathBuf,
}

impl SandboxProfile {
    /// Tạo hồ sơ sandbox mặc định dưới `<app_data_dir>/agy-sandboxes/<id>` với `HOME` của user hiện tại.
    pub fn new(id: impl Into<String>) -> Result<Self, String> {
        Self::with_base_dir(id, sandboxes_root(), paths::home_dir())
    }

    /// Tạo hồ sơ sandbox với thư mục gốc và đường dẫn `host_home` chỉ định (dùng cho test hoặc cô lập).
    pub fn with_base_dir(
        id: impl Into<String>,
        sandboxes_root: PathBuf,
        host_home: PathBuf,
    ) -> Result<Self, String> {
        let id = id.into();
        validate_id(&id)?;
        if sandboxes_root.as_os_str().is_empty() {
            return Err("Thư mục gốc sandbox không được để trống".to_string());
        }
        if host_home.as_os_str().is_empty() || !host_home.is_absolute() {
            return Err("Đường dẫn HOME của máy chủ phải là đường dẫn tuyệt đối".to_string());
        }
        let root_dir = sandboxes_root.join(&id);
        Ok(Self {
            id,
            root_dir,
            host_home,
        })
    }

    /// Mã định danh của sandbox.
    pub fn id(&self) -> &str {
        &self.id
    }

    /// Thư mục gốc của sandbox: `<app_data_dir>/agy-sandboxes/<id>`.
    pub fn root_dir(&self) -> &Path {
        &self.root_dir
    }

    /// Thư mục `HOME` riêng của sandbox trên đĩa: `<app_data_dir>/agy-sandboxes/<id>/home`.
    pub fn home_dir(&self) -> PathBuf {
        self.root_dir.join("home")
    }

    /// Thư mục chạy (ngoài HOME, không thấy được trong sandbox) của phiên D-Bus + keyring riêng:
    /// `<app_data_dir>/agy-sandboxes/<id>/run` (socket bus, file pid/địa chỉ, nhật ký daemon).
    pub fn run_dir(&self) -> PathBuf {
        self.root_dir.join("run")
    }

    /// Socket bus D-Bus riêng của tài khoản: `<run_dir>/bus`.
    pub fn bus_socket(&self) -> PathBuf {
        self.run_dir().join("bus")
    }

    /// Đường dẫn `HOME` thật trên host mà `home_dir()` được gắn vào bên trong sandbox.
    pub fn host_home(&self) -> &Path {
        &self.host_home
    }

    /// Thư mục dữ liệu Antigravity của tài khoản sandbox: `<home_dir>/.gemini/antigravity`.
    pub fn antigravity_dir(&self) -> PathBuf {
        self.home_dir().join(".gemini/antigravity")
    }

    /// Thư mục cấu hình Gemini của tài khoản sandbox: `<home_dir>/.gemini/config`.
    pub fn gemini_config_dir(&self) -> PathBuf {
        self.home_dir().join(".gemini/config")
    }

    /// Tạo thư mục gốc và `home_dir()` trên đĩa với quyền `0700` (chỉ Linux).
    #[cfg(target_os = "linux")]
    pub fn ensure_dirs(&self) -> Result<(), String> {
        use std::os::unix::fs::PermissionsExt;

        let home = self.home_dir();
        std::fs::create_dir_all(&home).map_err(|e| {
            format!(
                "Không tạo được thư mục sandbox {}: {e}",
                home.to_string_lossy()
            )
        })?;
        let mode_0700 = std::fs::Permissions::from_mode(0o700);
        std::fs::set_permissions(&self.root_dir, mode_0700.clone()).map_err(|e| {
            format!(
                "Không đặt được quyền 0700 cho {}: {e}",
                self.root_dir.to_string_lossy()
            )
        })?;
        std::fs::set_permissions(&home, mode_0700).map_err(|e| {
            format!(
                "Không đặt được quyền 0700 cho {}: {e}",
                home.to_string_lossy()
            )
        })?;
        Ok(())
    }

    /// Trên nền tảng khác Linux, trả lỗi rõ ràng thay vì tạo thư mục sandbox.
    #[cfg(not(target_os = "linux"))]
    pub fn ensure_dirs(&self) -> Result<(), String> {
        Err(crate::agy_sandbox::LINUX_ONLY_ERR.to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn valid_ids_are_accepted() {
        for id in [
            "a",
            "0",
            "work",
            "acc-1",
            "personal-2026",
            "a0-b1-c2",
            "a".repeat(MAX_ID_LEN).as_str(),
        ] {
            assert!(validate_id(id).is_ok(), "id hợp lệ bị từ chối: {id}");
        }
    }

    #[test]
    fn invalid_ids_are_rejected() {
        let too_long = "a".repeat(MAX_ID_LEN + 1);
        for bad in [
            "",
            too_long.as_str(),
            "Work",
            "ACC",
            "acc_1",
            "acc.1",
            "acc 1",
            "../escape",
            "a/b",
            "a\\b",
            "-leading",
            "trailing-",
            "-",
            "--",
            "tài-khoản",
        ] {
            assert!(validate_id(bad).is_err(), "id không hợp lệ lại qua: {bad}");
        }
    }

    #[test]
    fn profile_paths_match_expected_layout() {
        let base = PathBuf::from("/tmp/muop-test-app/agy-sandboxes");
        let host_home = PathBuf::from("/home/tester");
        let profile = SandboxProfile::with_base_dir("work-1", base.clone(), host_home.clone())
            .expect("profile hợp lệ");
        assert_eq!(profile.id(), "work-1");
        assert_eq!(profile.root_dir(), base.join("work-1"));
        assert_eq!(profile.home_dir(), base.join("work-1/home"));
        assert_eq!(profile.run_dir(), base.join("work-1/run"));
        assert_eq!(profile.bus_socket(), base.join("work-1/run/bus"));
        assert_eq!(profile.host_home(), host_home.as_path());
        assert_eq!(
            profile.antigravity_dir(),
            base.join("work-1/home/.gemini/antigravity")
        );
        assert_eq!(
            profile.gemini_config_dir(),
            base.join("work-1/home/.gemini/config")
        );
    }

    #[test]
    fn profile_rejects_relative_host_home_and_empty_base() {
        assert!(SandboxProfile::with_base_dir(
            "ok",
            PathBuf::from("/tmp/sandboxes"),
            PathBuf::from("relative/home"),
        )
        .is_err());
        assert!(
            SandboxProfile::with_base_dir("ok", PathBuf::new(), PathBuf::from("/home/tester"))
                .is_err()
        );
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn ensure_dirs_creates_home_with_0700_permissions() {
        use std::os::unix::fs::PermissionsExt;

        let unique = format!(
            "muop-sandbox-profile-test-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4()
        );
        let base = std::env::temp_dir().join(unique);
        let profile = SandboxProfile::with_base_dir(
            "acct-01",
            base.join(SANDBOXES_DIR_NAME),
            PathBuf::from("/home/tester"),
        )
        .expect("profile hợp lệ");

        profile.ensure_dirs().expect("tạo thư mục sandbox");
        let root_mode = std::fs::metadata(profile.root_dir())
            .expect("đọc metadata root")
            .permissions()
            .mode()
            & 0o777;
        let home_mode = std::fs::metadata(profile.home_dir())
            .expect("đọc metadata home")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(root_mode, 0o700);
        assert_eq!(home_mode, 0o700);

        let _ = std::fs::remove_dir_all(&base);
    }
}
