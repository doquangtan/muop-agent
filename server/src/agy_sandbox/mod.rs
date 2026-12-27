//! Sandbox `bwrap` (bubblewrap) theo từng tài khoản `agy` trên Linux.
//!
//! Mỗi tài khoản sandbox có một [`SandboxProfile`] với thư mục `HOME` riêng dưới
//! `<app_data_dir>/agy-sandboxes/<id>/home` (quyền `0700`), được gắn vào đúng đường dẫn `HOME`
//! thật bên trong sandbox để `agy` đọc/ghi `~/.gemini` độc lập theo tài khoản trong khi các thư
//! mục project vẫn được đọc-ghi chung ở đúng đường dẫn tuyệt đối.
//!
//! Bảng tài nguyên cần bind và các quyết định kỹ thuật (không bind D-Bus, không dùng
//! `--new-session`, truyền token qua env thay vì `--setenv`) được ghi trong
//! `docs/handoff/8.31-agy-sandbox-bwrap.md`.

#![allow(dead_code, unused_imports)]

pub mod bwrap;
pub mod keyring;
pub mod profile;
pub mod seed;

/// Thông báo lỗi chuẩn khi gọi tính năng sandbox trên nền tảng không phải Linux.
pub const LINUX_ONLY_ERR: &str = "Sandbox chỉ hỗ trợ Linux";

/// Nền tảng hiện tại có hỗ trợ sandbox `bwrap` hay không (chỉ Linux).
pub const fn is_supported() -> bool {
    cfg!(target_os = "linux")
}

pub use bwrap::{
    build_argv, build_env, bwrap_bin, wrap_command, wrap_command_with_spec, BindSpec, WaylandBind,
    X11Bind, BWRAP_TOOL,
};
pub use keyring::{
    ensure_session, keyring_ready, stop_all_sessions, stop_session, KeyringSession, KeyringTools,
};
pub use profile::{sandboxes_root, validate_id, SandboxProfile, MAX_ID_LEN, SANDBOXES_DIR_NAME};
