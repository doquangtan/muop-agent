//! Điều kiện và các bước khởi động của máy chủ thử nghiệm.

use std::collections::HashMap;
use std::ffi::{OsStr, OsString};
use std::path::{Path, PathBuf};

use crate::{scanner::DEFAULT_PORT, web::DEFAULT_WEB_PORT};

const LOOPBACK: &str = "127.0.0.1";

pub fn is_isolated() -> bool {
    std::env::var_os("MUOP_ISOLATED").as_deref() == Some(OsStr::new("1"))
}

pub fn validate() -> Result<(), String> {
    let mut env: HashMap<_, _> = std::env::vars_os().collect();
    // Kiểm tra thư mục tạm thực tế, kể cả khi hệ điều hành chọn giá trị mặc định.
    env.insert("TMPDIR".into(), std::env::temp_dir().into_os_string());
    validate_with(&env)
}

fn validate_with(env: &HashMap<OsString, OsString>) -> Result<(), String> {
    let port = parse_port("PORT", env.get(OsStr::new("PORT")), false)?;
    if env
        .get(OsStr::new("MUOP_BIND_ADDR"))
        .map(OsString::as_os_str)
        != Some(OsStr::new(LOOPBACK))
    {
        return Err(format!("MUOP_BIND_ADDR phải là {LOOPBACK}."));
    }

    let root = directory(env, "MUOP_ISOLATED_ROOT")?;
    for key in ["HOME", "TMPDIR"] {
        let dir = directory(env, key)?;
        if dir == root || !dir.starts_with(&root) {
            return Err(format!("{key} phải nằm trong MUOP_ISOLATED_ROOT."));
        }
    }

    if let Some(web_port) = env.get(OsStr::new("MUOP_WEB_PORT")) {
        let web_port = parse_port("MUOP_WEB_PORT", Some(web_port), true)?;
        if web_port == port {
            return Err("MUOP_WEB_PORT phải khác PORT.".into());
        }
        if let Some(bind) = env.get(OsStr::new("MUOP_WEB_BIND_ADDR")) {
            if bind != LOOPBACK {
                return Err(format!("MUOP_WEB_BIND_ADDR phải là {LOOPBACK}."));
            }
        }
    }
    Ok(())
}

fn parse_port(key: &str, value: Option<&OsString>, trim: bool) -> Result<u16, String> {
    let port = value
        .ok_or_else(|| format!("Phải đặt biến {key}."))?
        .to_str()
        .and_then(|s| (if trim { s.trim() } else { s }).parse::<u16>().ok())
        .filter(|&p| p != 0)
        .ok_or_else(|| format!("{key} phải là cổng hợp lệ từ 1 đến 65535."))?;
    if [DEFAULT_PORT, DEFAULT_WEB_PORT].contains(&port) {
        return Err(format!(
            "{key} phải khác hai cổng mặc định {DEFAULT_PORT} và {DEFAULT_WEB_PORT}."
        ));
    }
    Ok(port)
}

fn directory(env: &HashMap<OsString, OsString>, key: &str) -> Result<PathBuf, String> {
    let path = env
        .get(OsStr::new(key))
        .filter(|p| !p.is_empty())
        .ok_or_else(|| format!("Phải đặt biến {key}."))?;
    Path::new(path)
        .canonicalize()
        .ok()
        .filter(|dir| dir.is_dir())
        .ok_or_else(|| {
            format!(
                "{key} phải trỏ tới thư mục tồn tại ({}).",
                Path::new(path).display()
            )
        })
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Step {
    ScreenInit,
    AgyBackground,
    Bridge,
    QuotaRefresh,
    MountMaintenance,
    ReverseTunnel,
    Tray,
    StaleSessions,
    Web,
    McpRegistration,
    TelegramSync,
}

impl Step {
    pub fn description(self) -> &'static str {
        match self {
            Self::ScreenInit => "dọn tiến trình quay màn hình và yêu cầu quyền",
            Self::AgyBackground => "dọn tiến trình agy sót và chạy watcher tài khoản/hub agy",
            Self::Bridge => "kết nối máy cầu nối",
            Self::QuotaRefresh => "làm mới quota định kỳ",
            Self::MountMaintenance => "dọn mount và chạy watcher FUSE",
            Self::ReverseTunnel => "kết nối Reverse Tunnel",
            Self::Tray => "biểu tượng khay hệ thống và menu macOS",
            Self::StaleSessions => "dọn phiên Docker, tiến trình, SFTP và SSH sót",
            Self::Web => "máy chủ web",
            Self::McpRegistration => "đăng ký MCP cho Claude, agy và Codex",
            Self::TelegramSync => "đồng bộ lệnh Telegram",
        }
    }
}

/// Các bước có tác động ngoài dữ liệu chat. Chế độ cô lập chỉ bật lại web khi có cổng riêng.
pub fn startup_steps(isolated: bool) -> Vec<Step> {
    if isolated {
        return Vec::new();
    }
    use Step::*;
    vec![
        ScreenInit,
        AgyBackground,
        Bridge,
        QuotaRefresh,
        MountMaintenance,
        ReverseTunnel,
        Tray,
        StaleSessions,
        Web,
        McpRegistration,
        TelegramSync,
    ]
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, os::unix::fs::symlink};

    struct Sandbox(PathBuf);

    impl Sandbox {
        fn new() -> Self {
            let base =
                std::env::temp_dir().join(format!("muop-isolation-{}", uuid::Uuid::new_v4()));
            for dir in ["root/home", "root/tmp", "root-other"] {
                fs::create_dir_all(base.join(dir)).unwrap();
            }
            Self(base)
        }

        fn env(&self) -> HashMap<OsString, OsString> {
            HashMap::from([
                ("MUOP_ISOLATED_ROOT".into(), self.0.join("root").into()),
                ("HOME".into(), self.0.join("root/home").into()),
                ("TMPDIR".into(), self.0.join("root/tmp").into()),
                ("PORT".into(), "18787".into()),
                ("MUOP_BIND_ADDR".into(), LOOPBACK.into()),
            ])
        }
    }

    impl Drop for Sandbox {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn assert_rejected(env: &HashMap<OsString, OsString>, key: &str) {
        let error = validate_with(env).unwrap_err();
        assert!(
            error.starts_with(key) || error.starts_with(&format!("Phải đặt biến {key}.")),
            "{error}"
        );
    }

    #[test]
    fn requires_an_explicit_non_reserved_api_port() {
        let sandbox = Sandbox::new();
        let mut env = sandbox.env();
        env.remove(OsStr::new("PORT"));
        assert_rejected(&env, "PORT");
        for port in ["8787", "8788", "0", "abc", " 18787"] {
            env.insert("PORT".into(), port.into());
            assert_rejected(&env, "PORT");
        }
    }

    #[test]
    fn requires_an_existing_isolation_root() {
        let sandbox = Sandbox::new();
        let mut env = sandbox.env();
        env.remove(OsStr::new("MUOP_ISOLATED_ROOT"));
        assert_rejected(&env, "MUOP_ISOLATED_ROOT");
        env.insert(
            "MUOP_ISOLATED_ROOT".into(),
            sandbox.0.join("missing").into(),
        );
        assert_rejected(&env, "MUOP_ISOLATED_ROOT");
    }

    #[test]
    fn requires_home_and_temp_dir_inside_root() {
        let sandbox = Sandbox::new();
        for key in ["HOME", "TMPDIR"] {
            for dir in ["root-other", "root/../root-other"] {
                let mut env = sandbox.env();
                env.insert(key.into(), sandbox.0.join(dir).into());
                assert_rejected(&env, key);
            }
        }
    }

    #[test]
    fn rejects_a_symlink_escaping_root() {
        let sandbox = Sandbox::new();
        let link = sandbox.0.join("root/link");
        symlink(sandbox.0.join("root-other"), &link).unwrap();
        for key in ["HOME", "TMPDIR"] {
            let mut env = sandbox.env();
            env.insert(key.into(), link.clone().into());
            assert_rejected(&env, key);
        }
    }

    #[test]
    fn requires_loopback_bind() {
        let sandbox = Sandbox::new();
        let mut env = sandbox.env();
        env.remove(OsStr::new("MUOP_BIND_ADDR"));
        assert_rejected(&env, "MUOP_BIND_ADDR");
        env.insert("MUOP_BIND_ADDR".into(), "0.0.0.0".into());
        assert_rejected(&env, "MUOP_BIND_ADDR");
    }

    #[test]
    fn accepts_isolated_configuration() {
        let sandbox = Sandbox::new();
        let mut env = sandbox.env();
        assert_eq!(validate_with(&env), Ok(()));
        env.insert("MUOP_WEB_PORT".into(), "18788".into());
        assert_eq!(validate_with(&env), Ok(()));
    }

    #[test]
    fn rejects_web_ports_that_conflict_or_fall_back_to_the_default() {
        let sandbox = Sandbox::new();
        let mut env = sandbox.env();
        for port in ["8787", "8788", "18787", "0", ""] {
            env.insert("MUOP_WEB_PORT".into(), port.into());
            assert_rejected(&env, "MUOP_WEB_PORT");
        }
        env.insert("MUOP_WEB_PORT".into(), "18788".into());
        env.insert("MUOP_WEB_BIND_ADDR".into(), "0.0.0.0".into());
        assert_rejected(&env, "MUOP_WEB_BIND_ADDR");
    }

    #[test]
    fn skips_side_effectful_steps_only_in_isolation() {
        use Step::*;
        assert!(startup_steps(true).is_empty());
        assert_eq!(
            startup_steps(false),
            [
                ScreenInit,
                AgyBackground,
                Bridge,
                QuotaRefresh,
                MountMaintenance,
                ReverseTunnel,
                Tray,
                StaleSessions,
                Web,
                McpRegistration,
                TelegramSync,
            ]
        );
    }
}
