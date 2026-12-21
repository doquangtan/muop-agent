//! Cấu hình kết nối Reverse Tunnel của máy local tới `muop-agent-proxy`, lưu tại `proxy_node.json` (0600).
//! Tuyệt đối không lưu mật khẩu Google hay TOTP trên máy local.

use serde::{Deserialize, Serialize};
use std::fs;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProxyNodeConfig {
    pub proxy_url: String,
    pub node_id: String,
    pub owner_email: String,
    pub node_name: String,
    pub node_access_token: String,
    pub node_refresh_token: String,
    pub proxy_secret: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
}

fn default_true() -> bool {
    true
}

pub fn config_path(data_dir: &Path) -> PathBuf {
    data_dir.join("proxy_node.json")
}

pub fn load(data_dir: &Path) -> Option<ProxyNodeConfig> {
    let raw = fs::read_to_string(config_path(data_dir)).ok()?;
    serde_json::from_str(&raw).ok()
}

pub fn save(data_dir: &Path, cfg: &ProxyNodeConfig) -> Result<(), String> {
    fs::create_dir_all(data_dir)
        .map_err(|e| format!("Không tạo được thư mục {}: {e}", data_dir.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(data_dir, fs::Permissions::from_mode(0o700));
    }
    let path = config_path(data_dir);
    let tmp = path.with_extension("tmp");
    let json = serde_json::to_string_pretty(cfg).map_err(|e| e.to_string())?;
    fs::write(&tmp, json.as_bytes())
        .map_err(|e| format!("Không ghi được {}: {e}", tmp.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
    }
    fs::rename(&tmp, &path)
        .map_err(|e| format!("Không lưu được {}: {e}", path.display()))?;
    Ok(())
}

pub fn remove(data_dir: &Path) -> Result<(), String> {
    let path = config_path(data_dir);
    if path.exists() {
        fs::remove_file(&path).map_err(|e| format!("Không xóa được {}: {e}", path.display()))?;
    }
    Ok(())
}

/// Chuẩn hóa URL proxy thành `https://host[:port][/base_path]` (hoặc `http://` nếu người dùng truyền rõ cho dev/test)
pub fn normalize_proxy_url(raw: &str) -> String {
    let mut s = raw.trim().trim_end_matches('/').to_string();
    if !s.starts_with("http://") && !s.starts_with("https://") {
        s = format!("https://{s}");
    }
    s
}

/// Ghép đường dẫn điều khiển `v1` vào URL proxy mà không bị nhân đôi `/proxy`:
/// - `https://agents.muop.vn/proxy` + `/nodes/refresh` -> `https://agents.muop.vn/proxy/v1/nodes/refresh`
/// - `https://agents.muop.vn`       + `/nodes/refresh` -> `https://agents.muop.vn/proxy/v1/nodes/refresh`
pub fn proxy_v1_url(proxy_url: &str, v1_suffix: &str) -> String {
    let base = normalize_proxy_url(proxy_url);
    let suffix = if v1_suffix.starts_with('/') {
        v1_suffix.to_string()
    } else {
        format!("/{v1_suffix}")
    };
    let has_path = base
        .split_once("://")
        .map(|(_, rest)| rest.contains('/'))
        .unwrap_or(false);
    if has_path {
        format!("{base}/v1{suffix}")
    } else {
        format!("{base}/proxy/v1{suffix}")
    }
}

/// Đổi `https://...` -> `wss://...` và `http://...` -> `ws://...` cho endpoint tunnel
pub fn to_ws_tunnel_url(proxy_url: &str) -> String {
    let http_url = proxy_v1_url(proxy_url, "/tunnel/connect");
    if let Some(rest) = http_url.strip_prefix("https://") {
        format!("wss://{rest}")
    } else if let Some(rest) = http_url.strip_prefix("http://") {
        format!("ws://{rest}")
    } else {
        format!("wss://{http_url}")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn proxy_url_with_path_prefix_does_not_duplicate_proxy_segment() {
        assert_eq!(
            proxy_v1_url("https://agents.muop.vn/proxy/", "/nodes/google/start"),
            "https://agents.muop.vn/proxy/v1/nodes/google/start"
        );
        assert_eq!(
            proxy_v1_url("https://agents.muop.vn", "/nodes/google/start"),
            "https://agents.muop.vn/proxy/v1/nodes/google/start"
        );
        assert_eq!(
            to_ws_tunnel_url("https://agents.muop.vn/proxy"),
            "wss://agents.muop.vn/proxy/v1/tunnel/connect"
        );
        assert_eq!(
            to_ws_tunnel_url("https://agents.muop.vn"),
            "wss://agents.muop.vn/proxy/v1/tunnel/connect"
        );
    }
}
