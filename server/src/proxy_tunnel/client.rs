//! Giao tiếp HTTP tới `muop-agent-proxy` cho:
//! - Device Flow gắn máy local (Google + Proxy TOTP + PKCE S256)
//! - Xoay vòng `node_refresh_token`
//! - Đăng ký / đồng bộ / xóa `Key_X` -> `Edge_Token`

use crate::proxy_tunnel::config::{normalize_proxy_url, proxy_v1_url, ProxyNodeConfig};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use rand::RngCore;
use serde::Serialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::time::Duration;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PendingNodeLogin {
    pub proxy_url: String,
    pub node_name: String,
    pub flow_id: String,
    pub user_code: String,
    pub verification_url: String,
    pub authorize_url: String,
    #[serde(skip_serializing)]
    pub code_verifier: String,
    pub expires_in_secs: u64,
}

#[derive(Debug)]
pub enum PollNodeLoginResult {
    Pending,
    Approved(ProxyNodeConfig),
    Failed(String),
}

fn build_http() -> Result<reqwest::Client, String> {
    reqwest::Client::builder()
        .timeout(Duration::from_secs(20))
        .build()
        .map_err(|e| format!("Không khởi tạo được HTTP client: {e}"))
}

fn generate_pkce() -> (String, String) {
    let mut raw = [0u8; 48];
    rand::thread_rng().fill_bytes(&mut raw);
    let verifier = URL_SAFE_NO_PAD.encode(raw);
    let mut h = Sha256::new();
    h.update(verifier.as_bytes());
    let challenge = URL_SAFE_NO_PAD.encode(h.finalize());
    (verifier, challenge)
}

pub async fn start_google_device_flow(
    proxy_url: &str,
    node_name: &str,
    hostname: &str,
) -> Result<PendingNodeLogin, String> {
    let base = normalize_proxy_url(proxy_url);
    let (verifier, challenge) = generate_pkce();
    let http = build_http()?;
    let resp = http
        .post(proxy_v1_url(&base, "/nodes/google/start"))
        .json(&json!({
            "codeChallenge": challenge,
            "nodeName": node_name.trim(),
            "hostname": hostname.trim(),
        }))
        .send()
        .await
        .map_err(|e| format!("Không kết nối được tới Proxy ({base}): {e}"))?;
    let status = resp.status();
    let body: Value = resp
        .json()
        .await
        .map_err(|e| format!("Phản hồi Proxy không đúng JSON: {e}"))?;
    if !status.is_success() || body["ok"] != Value::Bool(true) {
        let msg = body["error"]
            .as_str()
            .unwrap_or("Proxy từ chối khởi tạo phiên gắn máy");
        return Err(msg.to_string());
    }
    Ok(PendingNodeLogin {
        proxy_url: base,
        node_name: node_name.trim().to_string(),
        flow_id: body["flowId"].as_str().unwrap_or_default().to_string(),
        user_code: body["userCode"].as_str().unwrap_or_default().to_string(),
        verification_url: body["verificationUrl"]
            .as_str()
            .unwrap_or_default()
            .to_string(),
        authorize_url: body["authorizeUrl"]
            .as_str()
            .unwrap_or_default()
            .to_string(),
        code_verifier: verifier,
        expires_in_secs: body["expiresInSecs"].as_u64().unwrap_or(300),
    })
}

pub async fn poll_google_device_flow(pending: &PendingNodeLogin) -> PollNodeLoginResult {
    let Ok(http) = build_http() else {
        return PollNodeLoginResult::Failed("Lỗi khởi tạo HTTP client".into());
    };
    let resp = match http
        .post(proxy_v1_url(&pending.proxy_url, "/nodes/google/exchange"))
        .json(&json!({
            "flowId": pending.flow_id,
            "codeVerifier": pending.code_verifier,
        }))
        .send()
        .await
    {
        Ok(r) => r,
        Err(e) => return PollNodeLoginResult::Failed(format!("Lỗi kết nối Proxy: {e}")),
    };
    let status = resp.status();
    let body: Value = match resp.json().await {
        Ok(v) => v,
        Err(e) => return PollNodeLoginResult::Failed(format!("Phản hồi sai JSON: {e}")),
    };
    if status == reqwest::StatusCode::ACCEPTED || body["pending"] == Value::Bool(true) {
        return PollNodeLoginResult::Pending;
    }
    if !status.is_success() || body["ok"] != Value::Bool(true) {
        let msg = body["error"]
            .as_str()
            .unwrap_or("Không hoàn tất được gắn máy");
        return PollNodeLoginResult::Failed(msg.to_string());
    }
    PollNodeLoginResult::Approved(ProxyNodeConfig {
        proxy_url: pending.proxy_url.clone(),
        node_id: body["nodeId"].as_str().unwrap_or_default().to_string(),
        owner_email: body["ownerEmail"].as_str().unwrap_or_default().to_string(),
        node_name: pending.node_name.clone(),
        node_access_token: body["nodeAccessToken"]
            .as_str()
            .unwrap_or_default()
            .to_string(),
        node_refresh_token: body["nodeRefreshToken"]
            .as_str()
            .unwrap_or_default()
            .to_string(),
        proxy_secret: body["proxySecret"].as_str().unwrap_or_default().to_string(),
        enabled: true,
    })
}

pub async fn refresh_node_tokens(cfg: &ProxyNodeConfig) -> Result<ProxyNodeConfig, String> {
    let http = build_http()?;
    let resp = http
        .post(proxy_v1_url(&cfg.proxy_url, "/nodes/refresh"))
        .json(&json!({ "refreshToken": cfg.node_refresh_token }))
        .send()
        .await
        .map_err(|e| format!("Không làm mới được node token: {e}"))?;
    let status = resp.status();
    let body: Value = resp
        .json()
        .await
        .map_err(|e| format!("Phản hồi refresh sai JSON: {e}"))?;
    if !status.is_success() || body["ok"] != Value::Bool(true) {
        let msg = body["error"]
            .as_str()
            .unwrap_or("Làm mới node token thất bại");
        return Err(msg.to_string());
    }
    let mut updated = cfg.clone();
    updated.node_access_token = body["nodeAccessToken"]
        .as_str()
        .unwrap_or_default()
        .to_string();
    updated.node_refresh_token = body["nodeRefreshToken"]
        .as_str()
        .unwrap_or_default()
        .to_string();
    Ok(updated)
}

/// Đẩy `Key_X` (base64url) lên Proxy -> Proxy băm lại lần 2 với `proxy_secret_key` và trả về `Edge_Token` (`mpet_...`).
pub async fn register_device_key_x(
    cfg: &ProxyNodeConfig,
    device_id: &str,
    key_x_b64: &str,
) -> Result<String, (bool, String)> {
    let http = build_http().map_err(|e| (false, e))?;
    let resp = http
        .post(proxy_v1_url(&cfg.proxy_url, "/nodes/self/device-keys"))
        .bearer_auth(&cfg.node_access_token)
        .json(&json!({
            "deviceId": device_id,
            "keyX": key_x_b64,
        }))
        .send()
        .await
        .map_err(|e| (false, format!("Không gửi được Key_X lên Proxy: {e}")))?;
    let status = resp.status();
    if status == reqwest::StatusCode::UNAUTHORIZED {
        return Err((true, "Node token hết hạn".into()));
    }
    let body: Value = resp
        .json()
        .await
        .map_err(|e| (false, format!("Phản hồi đăng ký Key_X sai JSON: {e}")))?;
    if !status.is_success() || body["ok"] != Value::Bool(true) {
        let msg = body["error"]
            .as_str()
            .unwrap_or("Proxy từ chối lưu khóa thiết bị");
        return Err((false, msg.to_string()));
    }
    body["edgeToken"]
        .as_str()
        .map(|s| s.to_string())
        .ok_or_else(|| (false, "Proxy không trả về Edge_Token".into()))
}

pub async fn sync_all_device_keys(
    cfg: &ProxyNodeConfig,
    items: &[(String, String)],
) -> Result<(), (bool, String)> {
    let http = build_http().map_err(|e| (false, e))?;
    let payload: Vec<Value> = items
        .iter()
        .map(|(did, kx)| json!({ "deviceId": did, "keyX": kx }))
        .collect();
    let resp = http
        .put(proxy_v1_url(&cfg.proxy_url, "/nodes/self/device-keys/sync"))
        .bearer_auth(&cfg.node_access_token)
        .json(&json!({ "items": payload }))
        .send()
        .await
        .map_err(|e| {
            (
                false,
                format!("Không đồng bộ được khóa thiết bị lên Proxy: {e}"),
            )
        })?;
    if resp.status() == reqwest::StatusCode::UNAUTHORIZED {
        return Err((true, "Node token hết hạn".into()));
    }
    if !resp.status().is_success() {
        return Err((
            false,
            format!("Proxy trả lỗi đồng bộ HTTP {}", resp.status()),
        ));
    }
    Ok(())
}

pub async fn delete_device_key(
    cfg: &ProxyNodeConfig,
    device_id: &str,
) -> Result<(), (bool, String)> {
    let http = build_http().map_err(|e| (false, e))?;
    let resp = http
        .delete(proxy_v1_url(
            &cfg.proxy_url,
            &format!("/nodes/self/device-keys/{device_id}"),
        ))
        .bearer_auth(&cfg.node_access_token)
        .send()
        .await
        .map_err(|e| {
            (
                false,
                format!("Không xóa được khóa thiết bị trên Proxy: {e}"),
            )
        })?;
    if resp.status() == reqwest::StatusCode::UNAUTHORIZED {
        return Err((true, "Node token hết hạn".into()));
    }
    Ok(())
}

pub async fn clear_all_device_keys(cfg: &ProxyNodeConfig) -> Result<(), (bool, String)> {
    let http = build_http().map_err(|e| (false, e))?;
    let resp = http
        .delete(proxy_v1_url(&cfg.proxy_url, "/nodes/self/device-keys"))
        .bearer_auth(&cfg.node_access_token)
        .send()
        .await
        .map_err(|e| {
            (
                false,
                format!("Không xóa được toàn bộ khóa thiết bị trên Proxy: {e}"),
            )
        })?;
    if resp.status() == reqwest::StatusCode::UNAUTHORIZED {
        return Err((true, "Node token hết hạn".into()));
    }
    Ok(())
}

/// Máy local tự xóa bản ghi node (kèm toàn bộ Edge Token & phiên tunnel) khỏi Proxy khi gỡ kết nối.
pub async fn unregister_self_node(cfg: &ProxyNodeConfig) -> Result<(), (bool, String)> {
    let http = build_http().map_err(|e| (false, e))?;
    let resp = http
        .delete(proxy_v1_url(&cfg.proxy_url, "/nodes/self"))
        .bearer_auth(&cfg.node_access_token)
        .send()
        .await
        .map_err(|e| (false, format!("Không gỡ được node trên Proxy: {e}")))?;
    if resp.status() == reqwest::StatusCode::UNAUTHORIZED {
        return Err((true, "Node token hết hạn".into()));
    }
    if !resp.status().is_success() {
        return Err((
            false,
            format!("Proxy trả lỗi HTTP {} khi xóa node", resp.status()),
        ));
    }
    Ok(())
}
