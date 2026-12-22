//! Bảo vệ độc lập Lớp 3 & Lớp 4 tại máy chủ local (`muop-agent-server`):
//! - `server_key`: khóa bí mật 256-bit `local_server.key` (0600, không bao giờ gửi ra ngoài) + dẫn xuất `Key_X`.
//! - `store`: danh sách thiết bị đã ghép cặp `trusted_devices.json` (0600) chứa khóa công khai Ed25519.
//! - `otp`: sinh 6 chữ số OTP CSPRNG trong RAM (TTL 3p, tối đa 1 challenge toàn máy, global lockout) + hiện trên app local / tray / CLI.
//! - `verify`: middleware xác minh chữ ký Ed25519 kèm `SHA256(body)` + `nonce` (chống Proxy bị chiếm root sửa body/replay)
//!             và vá lỗ hổng DNS Rebinding + CORS trên máy local.

pub mod otp;
pub mod server_key;
pub mod store;
pub mod verify;

use socketioxide::SocketIo;
use std::path::PathBuf;
use std::sync::Arc;

#[derive(Clone)]
pub struct LocalAuthManager {
    pub data_dir: PathBuf,
    pub store: Arc<store::TrustedDeviceStore>,
    pub otp: Arc<otp::LocalOtpManager>,
    pub nonces: Arc<verify::NonceCache>,
    pub io: SocketIo,
}

impl LocalAuthManager {
    pub fn new(io: SocketIo, data_dir: PathBuf) -> Self {
        let store = Arc::new(store::TrustedDeviceStore::new(
            data_dir.join("trusted_devices.json"),
        ));
        let otp = Arc::new(otp::LocalOtpManager::new(io.clone()));
        let nonces = Arc::new(verify::NonceCache::new());
        Self {
            data_dir,
            store,
            otp,
            nonces,
            io,
        }
    }

    pub fn load_or_create_server_key(&self) -> Result<[u8; 32], String> {
        server_key::load_or_create(&self.data_dir)
    }

    /// Xoay `server_key` mới + xóa sạch `trusted_devices.json` -> vô hiệu hóa mọi `Key_X` & thiết bị cũ.
    pub fn rotate_server_key(&self) -> Result<(), String> {
        let _ = server_key::rotate(&self.data_dir)?;
        self.store.clear_all()?;
        self.otp.clear_active();
        if let Some(ns) = self.io.of("/") {
            let _ = ns.emit(
                "local-auth:devices-updated",
                &serde_json::json!({ "rotated": true }),
            );
        }
        Ok(())
    }
}
