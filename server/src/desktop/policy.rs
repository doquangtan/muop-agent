//! Chính sách dùng con trỏ khi không thể thao tác theo ngữ nghĩa.

use crate::infra::store;
use serde::{Deserialize, Serialize};

const KEY: &str = "desktop.pointer_policy";

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PointerPolicy {
    #[default]
    Allow,
    Deny,
}

impl PointerPolicy {
    /// Đọc từ SQLite `app_settings`; giá trị cũ `"confirm"` được quy về `Allow` (đã bỏ cơ chế hỏi).
    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim() {
            "allow" | "confirm" => Some(Self::Allow),
            "deny" => Some(Self::Deny),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Allow => "allow",
            Self::Deny => "deny",
        }
    }
}

// Mọi thay đổi đi qua set(). Không truy vấn SQLite cho từng lần rê chuột.
static CURRENT: std::sync::Mutex<Option<PointerPolicy>> = std::sync::Mutex::new(None);

pub fn get() -> PointerPolicy {
    let mut current = CURRENT.lock().unwrap_or_else(|e| e.into_inner());
    *current.get_or_insert_with(|| {
        store::get_app_setting(KEY)
            .as_deref()
            .and_then(PointerPolicy::parse)
            .unwrap_or_default()
    })
}

pub async fn current() -> Result<PointerPolicy, String> {
    if let Ok(current) = CURRENT.try_lock() {
        if let Some(policy) = *current {
            return Ok(policy);
        }
    }
    tokio::task::spawn_blocking(get)
        .await
        .map_err(|e| format!("Không đọc được chính sách dùng chuột: {e}"))
}

pub fn set(policy: PointerPolicy) -> bool {
    let mut current = CURRENT.lock().unwrap_or_else(|e| e.into_inner());
    if !store::set_app_setting(KEY, policy.as_str()) {
        return false;
    }
    *current = Some(policy);
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_matches_storage_and_json() {
        assert_eq!(PointerPolicy::default(), PointerPolicy::Allow);
        for (raw, policy) in [
            ("allow", PointerPolicy::Allow),
            ("deny", PointerPolicy::Deny),
        ] {
            assert_eq!(PointerPolicy::parse(raw), Some(policy));
            assert_eq!(policy.as_str(), raw);
            assert_eq!(serde_json::to_value(policy).unwrap(), raw);
        }
        // Giá trị cũ "confirm" trong DB tự ánh xạ về Allow (không mở hộp thoại hỏi nữa).
        assert_eq!(PointerPolicy::parse("confirm"), Some(PointerPolicy::Allow));
        assert_eq!(PointerPolicy::parse(" deny "), Some(PointerPolicy::Deny));
        assert_eq!(PointerPolicy::parse(""), None);
        assert_eq!(PointerPolicy::parse("unknown"), None);
    }
}
