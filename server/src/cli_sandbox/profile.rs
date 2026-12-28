//! Hồ sơ thư mục của một tài khoản Claude Code / Codex chạy trong sandbox `bwrap`.
//!
//! Bố cục trên đĩa:
//! - Claude: `<app_data_dir>/claude-sandboxes/<id>/home` (quyền `0700`)
//! - Codex:  `<app_data_dir>/codex-sandboxes/<id>/home` (quyền `0700`)
//!
//! Tái dùng [`SandboxProfile::with_base_dir`] và [`validate_id`] từ `agy_sandbox`.

use super::CliKind;
use crate::agy_sandbox::{validate_id, SandboxProfile};
use crate::infra::paths;
use std::ffi::OsStr;
use std::path::{Path, PathBuf};

/// Thư mục gốc chứa mọi sandbox của `kind` dưới `app_data_dir` chỉ định.
pub fn sandboxes_root_in(app_data_dir: &Path, kind: CliKind) -> PathBuf {
    app_data_dir.join(kind.dir_name())
}

/// Thư mục gốc chứa mọi sandbox của `kind` trên máy chủ: `<app_data_dir>/<kind>-sandboxes`.
pub fn sandboxes_root(kind: CliKind) -> PathBuf {
    sandboxes_root_in(&paths::app_data_dir(), kind)
}

/// Sinh `id` sandbox hợp lệ (`sb-` + 12 ký tự hex thường), luôn thỏa [`validate_id`].
pub fn new_account_id() -> String {
    let hex = uuid::Uuid::new_v4().simple().to_string();
    format!("sb-{}", &hex[..12])
}

/// Tạo [`SandboxProfile`] cho tài khoản `id` thuộc `kind` dưới `<app_data_dir>/<kind>-sandboxes/<id>`.
pub fn profile_for(kind: CliKind, id: impl Into<String>) -> Result<SandboxProfile, String> {
    SandboxProfile::with_base_dir(id, sandboxes_root(kind), paths::home_dir())
}

/// Tạo [`SandboxProfile`] với `app_data_dir` và `host_home` chỉ định (dùng cho test hoặc cô lập).
pub fn profile_with_base_dir(
    kind: CliKind,
    id: impl Into<String>,
    app_data_dir: &Path,
    host_home: PathBuf,
) -> Result<SandboxProfile, String> {
    if app_data_dir.as_os_str().is_empty() {
        return Err("Thư mục dữ liệu ứng dụng không được để trống".to_string());
    }
    SandboxProfile::with_base_dir(id, sandboxes_root_in(app_data_dir, kind), host_home)
}

/// Tạo thư mục gốc và `home_dir()` của profile với quyền `0700` (chỉ Linux).
pub fn ensure_dirs(profile: &SandboxProfile) -> Result<(), String> {
    profile.ensure_dirs()
}

/// Thư mục cấu hình Claude bên trong HOME sandbox: `<home_dir>/.claude`.
pub fn claude_config_dir(profile: &SandboxProfile) -> PathBuf {
    profile.home_dir().join(".claude")
}

/// Thư mục transcript project Claude bên trong HOME sandbox: `<home_dir>/.claude/projects`.
pub fn claude_projects_dir(profile: &SandboxProfile) -> PathBuf {
    profile.home_dir().join(".claude/projects")
}

/// File cấu hình gốc Claude bên trong HOME sandbox: `<home_dir>/.claude.json`.
pub fn claude_json_path(profile: &SandboxProfile) -> PathBuf {
    profile.home_dir().join(".claude.json")
}

/// Thư mục `CODEX_HOME` mặc định bên trong HOME sandbox: `<home_dir>/.codex`.
pub fn codex_home_dir(profile: &SandboxProfile) -> PathBuf {
    profile.home_dir().join(".codex")
}

/// Thư mục rollout session Codex bên trong HOME sandbox: `<home_dir>/.codex/sessions`.
pub fn codex_sessions_dir(profile: &SandboxProfile) -> PathBuf {
    profile.home_dir().join(".codex/sessions")
}

/// File cấu hình Codex bên trong HOME sandbox: `<home_dir>/.codex/config.toml`.
pub fn codex_config_path(profile: &SandboxProfile) -> PathBuf {
    profile.home_dir().join(".codex/config.toml")
}

/// Xóa an toàn thư mục profile `<root>/<id>`.
///
/// Chỉ xóa khi `id` hợp lệ theo [`validate_id`], `<root>/<id>` là thư mục thật (từ chối symlink và
/// file thường) và đường dẫn sau `canonicalize` nằm ngay dưới `root` với đúng tên `id`.
/// Trả `Ok(false)` nếu thư mục không tồn tại.
pub fn remove_profile_dir(root: &Path, id: &str) -> Result<bool, String> {
    validate_id(id)?;
    let target = root.join(id);
    let meta = match std::fs::symlink_metadata(&target) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(format!("Không đọc được {}: {e}", target.display())),
    };
    if meta.file_type().is_symlink() || !meta.is_dir() {
        return Err(format!(
            "{} không phải thư mục sandbox hợp lệ, không xóa",
            target.display()
        ));
    }
    let real_root = std::fs::canonicalize(root)
        .map_err(|e| format!("Không đọc được {}: {e}", root.display()))?;
    let real_target = std::fs::canonicalize(&target)
        .map_err(|e| format!("Không đọc được {}: {e}", target.display()))?;
    if real_target.parent() != Some(real_root.as_path())
        || real_target.file_name() != Some(OsStr::new(id))
    {
        return Err("Đường dẫn nằm ngoài thư mục sandbox, không xóa".to_string());
    }
    std::fs::remove_dir_all(&real_target)
        .map_err(|e| format!("Không xóa được {}: {e}", real_target.display()))?;
    Ok(true)
}

/// Xóa an toàn thư mục profile của tài khoản `id` thuộc `kind` dưới `app_data_dir()`.
pub fn remove_profile_dir_for(kind: CliKind, id: &str) -> Result<bool, String> {
    remove_profile_dir(&sandboxes_root(kind), id)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn new_account_id_matches_sb_12_hex_and_validates() {
        let a = new_account_id();
        let b = new_account_id();
        assert_ne!(a, b);
        for id in [&a, &b] {
            assert!(id.starts_with("sb-"), "id phải bắt đầu bằng sb-: {id}");
            let hex = &id[3..];
            assert_eq!(hex.len(), 12, "phần hex phải dài 12 ký tự: {id}");
            assert!(
                hex.bytes()
                    .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c)),
                "phần sau sb- phải là hex thường: {id}"
            );
            assert!(validate_id(id).is_ok());
        }
    }

    #[test]
    fn profile_paths_separate_claude_and_codex_and_reject_bad_ids() {
        let app_data = Path::new("/home/tester/.local/share/muop-agent");
        let host_home = PathBuf::from("/home/tester");

        let claude = profile_with_base_dir(
            CliKind::Claude,
            "sb-0123456789ab",
            app_data,
            host_home.clone(),
        )
        .expect("profile claude hợp lệ");
        assert_eq!(
            claude.root_dir(),
            app_data.join("claude-sandboxes/sb-0123456789ab")
        );
        assert_eq!(
            claude.home_dir(),
            app_data.join("claude-sandboxes/sb-0123456789ab/home")
        );
        assert_eq!(claude.host_home(), host_home.as_path());
        assert_eq!(
            claude_config_dir(&claude),
            app_data.join("claude-sandboxes/sb-0123456789ab/home/.claude")
        );
        assert_eq!(
            claude_projects_dir(&claude),
            app_data.join("claude-sandboxes/sb-0123456789ab/home/.claude/projects")
        );
        assert_eq!(
            claude_json_path(&claude),
            app_data.join("claude-sandboxes/sb-0123456789ab/home/.claude.json")
        );

        let codex = profile_with_base_dir(
            CliKind::Codex,
            "sb-0123456789ab",
            app_data,
            host_home.clone(),
        )
        .expect("profile codex hợp lệ");
        assert_eq!(
            codex.root_dir(),
            app_data.join("codex-sandboxes/sb-0123456789ab")
        );
        assert_eq!(
            codex_home_dir(&codex),
            app_data.join("codex-sandboxes/sb-0123456789ab/home/.codex")
        );
        assert_eq!(
            codex_sessions_dir(&codex),
            app_data.join("codex-sandboxes/sb-0123456789ab/home/.codex/sessions")
        );
        assert_eq!(
            codex_config_path(&codex),
            app_data.join("codex-sandboxes/sb-0123456789ab/home/.codex/config.toml")
        );

        for bad in ["", "../escape", "a/b", "SB-UPPER", "-leading", "trailing-"] {
            assert!(
                profile_with_base_dir(CliKind::Claude, bad, app_data, host_home.clone()).is_err(),
                "id xấu lại được chấp nhận: {bad}"
            );
        }
        assert!(profile_with_base_dir(
            CliKind::Claude,
            "sb-0123456789ab",
            Path::new(""),
            host_home
        )
        .is_err());
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn ensure_dirs_sets_0700_and_remove_profile_dir_is_safe() {
        use std::os::unix::fs::PermissionsExt;

        let base = std::env::temp_dir().join(format!(
            "muop-cli-profile-test-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        let root = sandboxes_root_in(&base, CliKind::Claude);
        let id = new_account_id();
        let profile =
            profile_with_base_dir(CliKind::Claude, &id, &base, PathBuf::from("/home/tester"))
                .expect("profile hợp lệ");

        ensure_dirs(&profile).expect("tạo thư mục 0700");
        assert_eq!(
            std::fs::metadata(profile.root_dir())
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o700
        );
        assert_eq!(
            std::fs::metadata(profile.home_dir())
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o700
        );

        // Xóa thư mục thật thành công, lần 2 trả Ok(false)
        assert_eq!(remove_profile_dir(&root, &id).unwrap(), true);
        assert!(!profile.root_dir().exists());
        assert_eq!(remove_profile_dir(&root, &id).unwrap(), false);

        // Từ chối symlink trỏ ra ngoài và KHÔNG xóa đích
        let outside = base.join("outside-precious");
        std::fs::create_dir_all(&outside).unwrap();
        std::fs::write(outside.join("keep.txt"), b"safe").unwrap();
        let sym_id = "sb-111111111111";
        std::os::unix::fs::symlink(&outside, root.join(sym_id)).unwrap();
        assert!(remove_profile_dir(&root, sym_id).is_err());
        assert!(outside.join("keep.txt").exists());

        // Từ chối file thường
        let file_id = "sb-222222222222";
        std::fs::write(root.join(file_id), b"not-a-dir").unwrap();
        assert!(remove_profile_dir(&root, file_id).is_err());
        assert!(root.join(file_id).exists());

        // Từ chối traversal / id không hợp lệ
        for bad in ["../outside-precious", "a/b", "", "..", "-bad"] {
            assert!(remove_profile_dir(&root, bad).is_err(), "phải chặn: {bad}");
        }
        assert!(outside.join("keep.txt").exists());

        let _ = std::fs::remove_dir_all(&base);
    }
}
