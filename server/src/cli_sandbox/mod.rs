//! Sandbox `bwrap` (bubblewrap) dùng chung theo tài khoản cho Claude Code (`claude-cli`) và Codex (`codex`).
//!
//! Tái dùng [`crate::agy_sandbox::SandboxProfile`] và [`crate::agy_sandbox::bwrap`] (`BindSpec`,
//! `build_argv`, `build_env`) với thư mục gốc tách riêng theo từng CLI:
//! - Claude: `<app_data_dir>/claude-sandboxes/<id>/home`
//! - Codex: `<app_data_dir>/codex-sandboxes/<id>/home`
//!
//! Không dùng D-Bus/keyring (`use_keyring = false`, `/run/user/<uid>` là tmpfs) vì cả Claude Code và
//! Codex đều lưu token trong file ở `HOME` riêng theo kiểm chứng spike S1/S2.

#![allow(dead_code, unused_imports)]

pub mod profile;
pub mod seed_claude;
pub mod seed_codex;
pub mod wrap;

use crate::infra::store::CliSandboxAccountRow;
use serde::{Deserialize, Serialize};
use std::fmt;

pub use crate::agy_sandbox::{
    bwrap_bin, is_supported, validate_id, BindSpec, SandboxProfile, LINUX_ONLY_ERR, MAX_ID_LEN,
};
pub use crate::infra::store::{CliSandboxAccountRow as AccountRow, ConversationCliAccount};
pub use profile::{
    claude_config_dir, claude_json_path, claude_projects_dir, codex_config_path, codex_home_dir,
    codex_sessions_dir, ensure_dirs, new_account_id, profile_for, profile_with_base_dir,
    remove_profile_dir, remove_profile_dir_for, sandboxes_root, sandboxes_root_in,
};
pub use wrap::{
    base_spec, prepare_cli_spec, spec_for_claude_chat, spec_for_claude_login,
    spec_for_codex_app_server, spec_for_short_query, wrap_cli_command,
    wrap_cli_command_for_profile, wrap_cli_command_tokio, CLI_ACCOUNT_ENV, CLI_MARK_ENV,
    CLI_PROVIDER_ENV,
};

/// Loại CLI chạy trong sandbox bwrap dùng chung.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum CliKind {
    #[serde(rename = "claude-cli")]
    Claude,
    #[serde(rename = "codex")]
    Codex,
}

impl CliKind {
    /// Tên thư mục con trong `app_data_dir()` chứa các hồ sơ sandbox của CLI này.
    pub const fn dir_name(self) -> &'static str {
        match self {
            Self::Claude => "claude-sandboxes",
            Self::Codex => "codex-sandboxes",
        }
    }

    /// Khóa provider lưu trong DB và dùng trên API/model id.
    pub const fn provider_key(self) -> &'static str {
        match self {
            Self::Claude => "claude-cli",
            Self::Codex => "codex",
        }
    }

    /// Tên binary mặc định dùng khi dò qua `infra::tools`.
    pub const fn binary_name(self) -> &'static str {
        match self {
            Self::Claude => "claude",
            Self::Codex => "codex",
        }
    }

    /// Parse từ khóa provider chuẩn (`"claude-cli"` hoặc `"codex"`).
    pub fn from_provider_key(raw: &str) -> Option<Self> {
        match raw.trim() {
            "claude-cli" => Some(Self::Claude),
            "codex" => Some(Self::Codex),
            _ => None,
        }
    }
}

impl fmt::Display for CliKind {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.provider_key())
    }
}

/// DTO tài khoản sandbox của Claude Code / Codex.
///
/// Phần lưu trữ (`id`, `label`, `provider`, `createdAt`, `shareGit`, `shareSsh`) đọc từ bảng
/// `cli_sandbox_account`; các trường trạng thái (`loggedIn`, `email`, `plan`, `hubRunning`) để
/// các task auth/API điền khi trả về client.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CliSandboxAccount {
    pub id: String,
    pub label: String,
    /// Khóa provider (`"claude-cli"` hoặc `"codex"`).
    pub provider: String,
    #[serde(default)]
    pub created_at: String,
    /// Chia sẻ `~/.git-credentials` và `~/.config/git` chỉ đọc vào sandbox (mặc định tắt).
    #[serde(default)]
    pub share_git: bool,
    /// Chia sẻ `~/.ssh` và socket `SSH_AUTH_SOCK` chỉ đọc vào sandbox (mặc định tắt).
    #[serde(default)]
    pub share_ssh: bool,
    /// Đã đăng nhập (do task auth/API điền).
    #[serde(default)]
    pub logged_in: bool,
    /// Email tài khoản (do task auth/API điền).
    #[serde(default)]
    pub email: String,
    /// Gói dịch vụ (do task auth/API điền).
    #[serde(default)]
    pub plan: String,
    /// Tiến trình nền (ví dụ `codex app-server`) có đang chạy không (tùy chọn).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hub_running: Option<bool>,
}

impl CliSandboxAccount {
    /// Dựng DTO từ bản ghi DB lưu trữ; trạng thái đăng nhập/hub để mặc định để lớp auth/API điền sau.
    pub fn from_row(row: CliSandboxAccountRow) -> Self {
        Self {
            id: row.id,
            label: row.label,
            provider: row.provider,
            created_at: row.created_at,
            share_git: row.share_git,
            share_ssh: row.share_ssh,
            logged_in: false,
            email: String::new(),
            plan: String::new(),
            hub_running: None,
        }
    }
}

impl From<CliSandboxAccountRow> for CliSandboxAccount {
    fn from(row: CliSandboxAccountRow) -> Self {
        Self::from_row(row)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cli_kind_keys_and_dir_names_match_contract() {
        assert_eq!(CliKind::Claude.dir_name(), "claude-sandboxes");
        assert_eq!(CliKind::Claude.provider_key(), "claude-cli");
        assert_eq!(CliKind::Claude.binary_name(), "claude");
        assert_eq!(CliKind::Codex.dir_name(), "codex-sandboxes");
        assert_eq!(CliKind::Codex.provider_key(), "codex");
        assert_eq!(CliKind::Codex.binary_name(), "codex");

        assert_eq!(
            CliKind::from_provider_key("claude-cli"),
            Some(CliKind::Claude)
        );
        assert_eq!(CliKind::from_provider_key("codex"), Some(CliKind::Codex));
        assert_eq!(CliKind::from_provider_key("agy"), None);
        assert_eq!(CliKind::from_provider_key(""), None);
    }

    #[test]
    fn cli_sandbox_account_dto_serializes_camel_case() {
        let row = CliSandboxAccountRow {
            provider: "claude-cli".into(),
            id: "sb-0123456789ab".into(),
            label: "Work".into(),
            created_at: "2026-12-28T10:00:00Z".into(),
            share_git: true,
            share_ssh: false,
        };
        let mut dto = CliSandboxAccount::from(row);
        let val = serde_json::to_value(&dto).unwrap();
        assert_eq!(val["id"], "sb-0123456789ab");
        assert_eq!(val["label"], "Work");
        assert_eq!(val["provider"], "claude-cli");
        assert_eq!(val["createdAt"], "2026-12-28T10:00:00Z");
        assert_eq!(val["shareGit"], true);
        assert_eq!(val["shareSsh"], false);
        assert_eq!(val["loggedIn"], false);
        assert_eq!(val["email"], "");
        assert_eq!(val["plan"], "");
        assert!(val.get("hubRunning").is_none());

        dto.hub_running = Some(true);
        let val = serde_json::to_value(&dto).unwrap();
        assert_eq!(val["hubRunning"], true);
    }

    #[test]
    fn seed_refuses_home_shared_with_main_and_accepts_distinct_home() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let base =
            std::env::temp_dir().join(format!("muop-seed-test-{}-{nanos}", std::process::id()));
        let main_home = base.join("main-home");
        let sb_home = base.join("sb-home");
        std::fs::create_dir_all(&main_home).unwrap();
        std::fs::create_dir_all(&sb_home).unwrap();

        // HOME sandbox trùng HOME tài khoản chính: phải từ chối (không gieo gì).
        assert!(
            seed_claude::seed_profile_home(&main_home, &main_home, "/usr/bin/true", 8787).is_err()
        );
        assert!(
            seed_codex::seed_profile_home(&main_home, &main_home, "/usr/bin/true", 8787).is_err()
        );
        // HOME sandbox khác HOME chính: gieo được.
        assert!(
            seed_claude::seed_profile_home(&sb_home, &main_home, "/usr/bin/true", 8787).is_ok()
        );
        assert!(seed_codex::seed_profile_home(&sb_home, &main_home, "/usr/bin/true", 8787).is_ok());

        let _ = std::fs::remove_dir_all(&base);
    }
}
