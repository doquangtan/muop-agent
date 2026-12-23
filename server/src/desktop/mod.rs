//! Điều khiển desktop theo ngữ nghĩa. T2 và T3 sẽ nối các thao tác vào khung này.

#![allow(dead_code)]

pub mod atspi;
pub mod ledger;
#[cfg(target_os = "macos")]
mod mac_ax;
pub mod policy;
pub mod refs;
pub mod shell;
pub mod types;

#[cfg(not(target_os = "macos"))]
pub use atspi as accessibility;
#[cfg(target_os = "macos")]
pub use mac_ax::accessibility;

use crate::screen::input::{canonical_ip, is_remote_peer};
use std::net::IpAddr;

/// Kiểm tra địa chỉ bus phiên mà AT-SPI sẽ dùng, kể cả socket mặc định
/// khi thiếu DBUS_SESSION_BUS_ADDRESS. T2 kiểm tra kết nối và trợ năng riêng.
#[cfg(target_os = "linux")]
pub fn supported() -> bool {
    use ::atspi::zbus::address::{transport::UnixSocket, Address, Transport};
    use std::os::unix::fs::FileTypeExt;

    let Ok(address) = Address::session() else {
        return false;
    };
    match address.transport() {
        Transport::Unix(unix) => match unix.path() {
            UnixSocket::File(path) => path.metadata().is_ok_and(|m| m.file_type().is_socket()),
            UnixSocket::Abstract(name) => !name.is_empty(),
            _ => false,
        },
        Transport::Tcp(_) => true,
        _ => false,
    }
}

#[cfg(target_os = "macos")]
pub fn supported() -> bool {
    true
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
pub fn supported() -> bool {
    false
}

pub fn session_kind() -> &'static str {
    if cfg!(target_os = "macos") {
        return "macos";
    }
    match std::env::var("XDG_SESSION_TYPE").as_deref() {
        Ok("wayland") => "wayland",
        Ok("x11") => "x11",
        _ => "other",
    }
}

/// Giống REST /api/screen/input, loại cả địa chỉ chưa xác định và IP LAN của máy.
pub fn is_loopback(peer: IpAddr) -> bool {
    let ip = canonical_ip(peer);
    !ip.is_unspecified() && !is_remote_peer(ip, &[])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_only_loopback_including_mapped_ipv4() {
        for ip in ["127.0.0.1", "127.0.0.2", "::1", "::ffff:127.0.0.1"] {
            assert!(is_loopback(ip.parse().unwrap()));
        }
        for ip in ["0.0.0.0", "::", "::ffff:0.0.0.0", "192.168.1.2", "fe80::1"] {
            assert!(!is_loopback(ip.parse().unwrap()));
        }
    }
}
