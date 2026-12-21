//! Lưu danh sách thiết bị đã ghép cặp bằng 6 số OTP local tại `trusted_devices.json` (quyền 0600).
//! Tuyệt đối không lưu raw `Key_X` hay raw `Edge_Token` trên đĩa; `Key_X` được tính lại trong RAM từ `server_key` + `device_identity_hex` khi đồng bộ.

use chrono::Utc;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs;
use std::path::PathBuf;
use std::sync::Mutex;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrustedDevice {
    pub device_id: String,
    pub user_id: String,
    pub email: String,
    pub name: String,
    pub platform: String,
    pub device_identity_hex: String,
    /// Khóa công khai Ed25519 (32 byte) mã hóa base64url (không padding)
    pub ed25519_pubkey_b64: String,
    pub paired_at: i64,
    pub last_used_at: i64,
}

pub struct TrustedDeviceStore {
    path: PathBuf,
    devices: Mutex<HashMap<String, TrustedDevice>>,
}

impl TrustedDeviceStore {
    pub fn new(path: PathBuf) -> Self {
        let initial = load_from_disk(&path);
        Self {
            path,
            devices: Mutex::new(initial),
        }
    }

    pub fn list(&self) -> Vec<TrustedDevice> {
        let mut items: Vec<_> = self.devices.lock().unwrap().values().cloned().collect();
        items.sort_by(|a, b| b.paired_at.cmp(&a.paired_at));
        items
    }

    pub fn get(&self, device_id: &str) -> Option<TrustedDevice> {
        self.devices.lock().unwrap().get(device_id).cloned()
    }

    pub fn upsert(&self, device: TrustedDevice) -> Result<(), String> {
        let mut guard = self.devices.lock().unwrap();
        guard.insert(device.device_id.clone(), device);
        save_to_disk(&self.path, &guard)
    }

    pub fn touch_used(&self, device_id: &str) {
        let mut guard = self.devices.lock().unwrap();
        if let Some(d) = guard.get_mut(device_id) {
            let now = Utc::now().timestamp();
            if now - d.last_used_at >= 60 {
                d.last_used_at = now;
                let _ = save_to_disk(&self.path, &guard);
            }
        }
    }

    pub fn remove(&self, device_id: &str) -> Result<bool, String> {
        let mut guard = self.devices.lock().unwrap();
        let existed = guard.remove(device_id).is_some();
        if existed {
            save_to_disk(&self.path, &guard)?;
        }
        Ok(existed)
    }

    pub fn clear_all(&self) -> Result<(), String> {
        let mut guard = self.devices.lock().unwrap();
        guard.clear();
        save_to_disk(&self.path, &guard)
    }
}

fn load_from_disk(path: &PathBuf) -> HashMap<String, TrustedDevice> {
    let Ok(raw) = fs::read_to_string(path) else {
        return HashMap::new();
    };
    let Ok(list) = serde_json::from_str::<Vec<TrustedDevice>>(&raw) else {
        return HashMap::new();
    };
    list.into_iter()
        .map(|d| (d.device_id.clone(), d))
        .collect()
}

fn save_to_disk(path: &PathBuf, map: &HashMap<String, TrustedDevice>) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)
            .map_err(|e| format!("Không tạo được thư mục {}: {e}", parent.display()))?;
    }
    let list: Vec<&TrustedDevice> = map.values().collect();
    let json = serde_json::to_string_pretty(&list).map_err(|e| e.to_string())?;
    let tmp = path.with_extension("tmp");
    fs::write(&tmp, json.as_bytes())
        .map_err(|e| format!("Không ghi được {}: {e}", tmp.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
    }
    fs::rename(&tmp, path)
        .map_err(|e| format!("Không đổi tên tới {}: {e}", path.display()))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clear_all_wipes_memory_and_persisted_file() {
        let dir = std::env::temp_dir().join(format!("muop-trusted-test-{}", uuid::Uuid::new_v4()));
        let path = dir.join("trusted_devices.json");
        let store = TrustedDeviceStore::new(path.clone());
        store
            .upsert(TrustedDevice {
                device_id: "dev-1".into(),
                user_id: "u-1".into(),
                email: "a@gmail.com".into(),
                name: "Pixel".into(),
                platform: "android".into(),
                device_identity_hex: "aa".into(),
                ed25519_pubkey_b64: "bb".into(),
                paired_at: 100,
                last_used_at: 100,
            })
            .unwrap();
        assert_eq!(store.list().len(), 1);
        store.clear_all().unwrap();
        assert!(store.list().is_empty());

        // Đọc lại từ đĩa -> vẫn phải trống hoàn toàn
        let reloaded = TrustedDeviceStore::new(path);
        assert!(reloaded.list().is_empty());
        let _ = fs::remove_dir_all(&dir);
    }
}
