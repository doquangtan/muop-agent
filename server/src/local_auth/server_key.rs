//! Khóa bí mật 256-bit của máy local (`local_server.key`, quyền 0600, không bao giờ gửi ra ngoài)
//! và hàm dẫn xuất `Key_X = HMAC-SHA256(server_key, "muop-key-x-v1:" || node_id || ":" || device_identity)`.

use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use hmac::{Hmac, Mac};
use rand::RngCore;
use sha2::{Digest, Sha256};
use std::fs;
use std::path::{Path, PathBuf};
use zeroize::Zeroize;

type HmacSha256 = Hmac<Sha256>;

pub fn key_path(data_dir: &Path) -> PathBuf {
    data_dir.join("local_server.key")
}

pub fn load_or_create(data_dir: &Path) -> Result<[u8; 32], String> {
    let path = key_path(data_dir);
    if path.exists() {
        let raw = fs::read_to_string(&path)
            .map_err(|e| format!("Không đọc được {}: {e}", path.display()))?;
        let bytes = hex::decode(raw.trim())
            .map_err(|e| format!("{} sai định dạng hex: {e}", path.display()))?;
        let arr: [u8; 32] = bytes
            .try_into()
            .map_err(|_| format!("{} phải đúng 32 byte", path.display()))?;
        return Ok(arr);
    }
    rotate(data_dir)
}

pub fn rotate(data_dir: &Path) -> Result<[u8; 32], String> {
    fs::create_dir_all(data_dir)
        .map_err(|e| format!("Không tạo được thư mục {}: {e}", data_dir.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(data_dir, fs::Permissions::from_mode(0o700));
    }
    let mut key = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut key);
    let path = key_path(data_dir);
    let tmp = path.with_extension("tmp");
    let mut encoded = hex::encode(key);
    fs::write(&tmp, encoded.as_bytes())
        .map_err(|e| format!("Không ghi được {}: {e}", tmp.display()))?;
    encoded.zeroize();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600))
            .map_err(|e| format!("Không đặt quyền 0600 cho {}: {e}", tmp.display()))?;
    }
    fs::rename(&tmp, &path)
        .map_err(|e| format!("Không đổi tên khóa tới {}: {e}", path.display()))?;
    Ok(key)
}

/// Định danh thiết bị ổn định đa nền tảng: `SHA256(device_id || ":" || os_device_id || ":" || ed25519_pubkey_bytes)` (hex).
pub fn compute_device_identity_hex(
    device_id: &str,
    os_device_id: &str,
    ed25519_pubkey_bytes: &[u8],
) -> String {
    let mut h = Sha256::new();
    h.update(device_id.trim().as_bytes());
    h.update(b":");
    h.update(os_device_id.trim().as_bytes());
    h.update(b":");
    h.update(ed25519_pubkey_bytes);
    hex::encode(h.finalize())
}

/// Dẫn xuất `Key_X` (32 byte) -> trả dạng `base64url` để gửi qua TLS lên Proxy băm tầng 2 thành `Edge_Token`.
pub fn derive_key_x_b64(server_key: &[u8; 32], node_id: &str, device_identity_hex: &str) -> String {
    let mut mac =
        HmacSha256::new_from_slice(server_key).expect("HMAC chấp nhận mọi kích thước khóa");
    mac.update(b"muop-key-x-v1:");
    mac.update(node_id.as_bytes());
    mac.update(b":");
    mac.update(device_identity_hex.as_bytes());
    let mut bytes = mac.finalize().into_bytes();
    let out = URL_SAFE_NO_PAD.encode(bytes);
    bytes.zeroize();
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn key_x_changes_when_server_key_or_device_changes() {
        let k1 = [0x11u8; 32];
        let k2 = [0x22u8; 32];
        let id1 = compute_device_identity_hex("dev-1", "android-abc", &[1u8; 32]);
        let id2 = compute_device_identity_hex("dev-2", "android-abc", &[2u8; 32]);
        let x1 = derive_key_x_b64(&k1, "node-1", &id1);
        let x2 = derive_key_x_b64(&k2, "node-1", &id1);
        let x3 = derive_key_x_b64(&k1, "node-1", &id2);
        assert_ne!(x1, x2);
        assert_ne!(x1, x3);
        assert_eq!(URL_SAFE_NO_PAD.decode(&x1).unwrap().len(), 32);
    }
}
