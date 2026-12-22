//! Middleware bảo vệ Lớp 4 (Ed25519 + SHA256(body) + Nonce 120s chống MITM Proxy sửa body & replay)
//! và vá lỗ hổng DNS Rebinding + CORS trên máy local (GAP #2 & GAP #7).

use crate::chat::AppState;
use axum::{
    body::{to_bytes, Body},
    extract::Request,
    http::{header, StatusCode},
    middleware::Next,
    response::{IntoResponse, Response},
    Json,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use chrono::Utc;
use ed25519_dalek::{Signature, Verifier, VerifyingKey};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::sync::Mutex;
use std::time::{Duration, Instant};

const MAX_CLOCK_SKEW_SECS: i64 = 60;
const NONCE_TTL: Duration = Duration::from_secs(120);
const MAX_SIGNED_BODY_BYTES: usize = 64 * 1024 * 1024;

/// Vai trò người dùng gắn vào request extension (để `socket/mod.rs` cưỡng chế `viewer`)
#[derive(Debug, Clone)]
pub struct ProxyActorContext {
    pub via_proxy: bool,
    pub role: String,
    #[allow(dead_code)]
    pub device_id: String,
}

pub struct NonceCache {
    seen: Mutex<HashMap<String, Instant>>,
}

impl NonceCache {
    pub fn new() -> Self {
        Self {
            seen: Mutex::new(HashMap::new()),
        }
    }

    /// Ghi nhận `nonce`; trả về `false` nếu `nonce` đã từng được dùng trong 120 giây gần nhất (REPLAY!).
    pub fn check_and_insert(&self, nonce: &str) -> bool {
        let now = Instant::now();
        let mut guard = self.seen.lock().unwrap();
        if guard.len() > 4096 {
            guard.retain(|_, ts| now.duration_since(*ts) < NONCE_TTL);
        }
        if let Some(&prev) = guard.get(nonce) {
            if now.duration_since(prev) < NONCE_TTL {
                return false;
            }
        }
        guard.insert(nonce.to_string(), now);
        true
    }
}

fn err_json(status: StatusCode, code: &str, error: &str) -> Response {
    (
        status,
        Json(json!({ "ok": false, "code": code, "error": error })),
    )
        .into_response()
}

/// Kiểm tra Host header chống DNS Rebinding (GAP #7) cho cổng local/LAN.
/// Chỉ bật khi `MUOP_BIND_ADDR` là loopback (`127.0.0.1` / `::1`) hoặc đặt `MUOP_STRICT_LOCAL=1`.
pub async fn local_host_origin_guard(req: Request, next: Next) -> Response {
    if !strict_local_enabled() {
        return next.run(req).await;
    }

    if let Some(host) = req
        .headers()
        .get(header::HOST)
        .and_then(|v| v.to_str().ok())
    {
        let bare_host = strip_port(host);
        if !is_allowed_local_host(&bare_host) {
            tracing::warn!("🛑 Chặn DNS Rebinding với Host header lạ: {host}");
            return err_json(
                StatusCode::FORBIDDEN,
                "INVALID_HOST",
                "Host header không hợp lệ",
            );
        }
    }

    if let Some(origin) = req
        .headers()
        .get(header::ORIGIN)
        .and_then(|v| v.to_str().ok())
    {
        if !is_allowed_local_origin(origin) {
            tracing::warn!("🛑 Chặn Cross-Origin từ trình duyệt máy local: {origin}");
            return err_json(
                StatusCode::FORBIDDEN,
                "ORIGIN_FORBIDDEN",
                "Origin trình duyệt không được phép truy cập máy chủ local",
            );
        }
    }

    next.run(req).await
}

pub fn strict_local_enabled() -> bool {
    if std::env::var("MUOP_STRICT_LOCAL")
        .ok()
        .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("true"))
    {
        return true;
    }
    std::env::var("MUOP_BIND_ADDR")
        .ok()
        .map(|s| s.trim().to_string())
        .is_some_and(|a| a == "127.0.0.1" || a == "::1" || a == "localhost")
}

fn strip_port(host: &str) -> String {
    let h = host.trim();
    if h.starts_with('[') {
        h.split(']')
            .next()
            .unwrap_or(h)
            .trim_start_matches('[')
            .to_ascii_lowercase()
    } else {
        h.split(':').next().unwrap_or(h).to_ascii_lowercase()
    }
}

fn is_allowed_local_host(bare_host: &str) -> bool {
    if matches!(bare_host, "127.0.0.1" | "localhost" | "::1") {
        return true;
    }
    crate::scanner::detect_lan_ips()
        .iter()
        .any(|ip| ip.eq_ignore_ascii_case(bare_host))
}

fn is_allowed_local_origin(origin: &str) -> bool {
    let o = origin.trim().trim_end_matches('/');
    let web_port = crate::web::web_port();
    if o == format!("http://127.0.0.1:{web_port}")
        || o == format!("http://localhost:{web_port}")
        || o == "http://127.0.0.1:8787"
        || o == "http://localhost:8787"
    {
        return true;
    }
    if let Ok(extra) = std::env::var("MUOP_ALLOWED_ORIGINS") {
        if extra
            .split(',')
            .any(|item| !item.trim().is_empty() && item.trim().trim_end_matches('/') == o)
        {
            return true;
        }
    }
    false
}

/// Middleware **Lớp 4 (Zero-Trust Ed25519 + SHA256(body) + Nonce)** gắn RIÊNG lên internal tunnel listener (`127.0.0.1:<ephemeral>`).
/// Mọi byte đi qua Yamux tunnel từ VPS Proxy BẮT BUỘC phải đi qua middleware này — Proxy không thể giả mạo bỏ qua!
pub async fn tunnel_ed25519_guard(state: AppState, mut req: Request, next: Next) -> Response {
    let path = req.uri().path().to_string();
    let actor_role = req
        .headers()
        .get("x-muop-actor-role")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("owner")
        .to_string();

    // 3 endpoint ghép cặp 6 số OTP được phép đi qua trước khi có chữ ký Ed25519
    if path == "/api/local-auth/status"
        || path == "/api/local-auth/challenge"
        || path == "/api/local-auth/verify"
    {
        let actor_device = req
            .headers()
            .get("x-muop-actor-device")
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .to_string();
        req.extensions_mut().insert(ProxyActorContext {
            via_proxy: true,
            role: actor_role,
            device_id: actor_device,
        });
        return next.run(req).await;
    }

    // Lấy node_id hiện hành của máy local để ràng buộc chữ ký vào đúng máy này
    let Some(node_id) = state.proxy_tunnel.current_node_id() else {
        return err_json(
            StatusCode::SERVICE_UNAVAILABLE,
            "NODE_NOT_REGISTERED",
            "Máy chủ local chưa đăng ký node với Proxy",
        );
    };

    let (Some(device_id), Some(ts_str), Some(nonce), Some(sig_b64)) = (
        read_header(req.headers(), "x-muop-local-device"),
        read_header(req.headers(), "x-muop-local-ts"),
        read_header(req.headers(), "x-muop-local-nonce"),
        read_header(req.headers(), "x-muop-local-sig"),
    ) else {
        return err_json(
            StatusCode::FORBIDDEN,
            "LOCAL_PAIRING_REQUIRED",
            "Thiếu chữ ký Ed25519 của thiết bị đã ghép cặp tại máy chủ local",
        );
    };

    // 1. Kiểm tra thiết bị đã ghép cặp bằng 6 số OTP local
    let Some(trusted) = state.local_auth.store.get(&device_id) else {
        return err_json(
            StatusCode::FORBIDDEN,
            "LOCAL_PAIRING_REQUIRED",
            "Thiết bị chưa được xác nhận bằng mã 6 số trên máy chủ local",
        );
    };

    // 2. Kiểm tra mốc thời gian (±60 giây) và Nonce chống replay 120 giây
    let Ok(ts) = ts_str.parse::<i64>() else {
        return err_json(
            StatusCode::FORBIDDEN,
            "INVALID_LOCAL_TS",
            "Timestamp chữ ký không hợp lệ",
        );
    };
    let now = Utc::now().timestamp();
    if (now - ts).abs() > MAX_CLOCK_SKEW_SECS {
        return err_json(
            StatusCode::FORBIDDEN,
            "LOCAL_SIG_EXPIRED",
            "Chữ ký thiết bị đã quá hạn (lệch đồng hồ > 60 giây)",
        );
    }
    if nonce.len() < 12 || nonce.len() > 128 || !state.local_auth.nonces.check_and_insert(&nonce) {
        return err_json(
            StatusCode::FORBIDDEN,
            "LOCAL_SIG_REPLAY",
            "Phát hiện phát lại chữ ký (nonce trùng lặp)",
        );
    }

    // 3. Đọc body (cho HTTP thường) để tính SHA256(body) chống VPS Proxy sửa đổi nội dung trên đường bay (GAP #2)
    let is_ws = req
        .headers()
        .get(header::UPGRADE)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.eq_ignore_ascii_case("websocket"));

    let method = req.method().as_str().to_string();
    let path_and_query = req
        .uri()
        .path_and_query()
        .map(|pq| pq.as_str().to_string())
        .unwrap_or_else(|| path.clone());

    let (req_rebuilt, body_sha256_hex) = if is_ws {
        (req, sha256_hex(b""))
    } else {
        let (parts, body) = req.into_parts();
        let bytes = match to_bytes(body, MAX_SIGNED_BODY_BYTES).await {
            Ok(b) => b,
            Err(_) => {
                return err_json(
                    StatusCode::PAYLOAD_TOO_LARGE,
                    "BODY_TOO_LARGE",
                    "Thân yêu cầu vượt giới hạn cho phép",
                );
            }
        };
        let hash = sha256_hex(&bytes);
        (Request::from_parts(parts, Body::from(bytes)), hash)
    };

    // 4. Xác minh chữ ký Ed25519 bằng `ed25519_pubkey` lưu cục bộ trong `trusted_devices.json`
    let payload =
        format!("{node_id}\n{ts}\n{nonce}\n{method}\n{path_and_query}\n{body_sha256_hex}");
    if verify_ed25519_signature(&trusted.ed25519_pubkey_b64, payload.as_bytes(), &sig_b64).is_err()
    {
        tracing::warn!(
            device_id = %device_id,
            path = %path,
            "🛑 Chặn request qua tunnel sai chữ ký Ed25519 (có thể Proxy bị sửa đổi body/MITM!)"
        );
        return err_json(
            StatusCode::FORBIDDEN,
            "INVALID_LOCAL_SIGNATURE",
            "Chữ ký Ed25519 không hợp lệ hoặc nội dung yêu cầu đã bị thay đổi",
        );
    }

    state.local_auth.store.touch_used(&device_id);
    let mut final_req = req_rebuilt;
    final_req.extensions_mut().insert(ProxyActorContext {
        via_proxy: true,
        role: actor_role,
        device_id,
    });
    next.run(final_req).await
}

fn read_header(headers: &axum::http::HeaderMap, name: &str) -> Option<String> {
    headers
        .get(name)
        .and_then(|v| v.to_str().ok())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

pub fn verify_ed25519_signature(
    pubkey_b64: &str,
    message: &[u8],
    sig_b64: &str,
) -> Result<(), String> {
    let pub_bytes = URL_SAFE_NO_PAD
        .decode(pubkey_b64.trim())
        .map_err(|_| "pubkey sai base64url".to_string())?;
    let pub_arr: [u8; 32] = pub_bytes
        .try_into()
        .map_err(|_| "pubkey không đủ 32 byte".to_string())?;
    let vk = VerifyingKey::from_bytes(&pub_arr).map_err(|_| "pubkey không hợp lệ".to_string())?;

    let sig_bytes = URL_SAFE_NO_PAD
        .decode(sig_b64.trim())
        .map_err(|_| "sig sai base64url".to_string())?;
    let sig_arr: [u8; 64] = sig_bytes
        .try_into()
        .map_err(|_| "sig không đủ 64 byte".to_string())?;
    let sig = Signature::from_bytes(&sig_arr);
    vk.verify(message, &sig)
        .map_err(|_| "xác minh chữ ký Ed25519 thất bại".to_string())
}

pub fn sha256_hex(data: &[u8]) -> String {
    let mut h = Sha256::new();
    h.update(data);
    hex::encode(h.finalize())
}

#[cfg(test)]
mod tests {
    use super::*;
    use ed25519_dalek::{Signer, SigningKey};

    #[test]
    fn ed25519_blocks_mitm_body_tampering_and_nonce_replay() {
        let sk = SigningKey::from_bytes(&[0x33u8; 32]);
        let pk_b64 = URL_SAFE_NO_PAD.encode(sk.verifying_key().to_bytes());
        let node_id = "node-123";
        let ts = Utc::now().timestamp();
        let nonce = "nonce-unique-123456";
        let orig_body = br#"{"cmd":"ls"}"#;
        let tampered_body = br#"{"cmd":"rm -rf ~"}"#;

        let orig_payload = format!(
            "{node_id}\n{ts}\n{nonce}\nPOST\n/api/ssh/exec\n{}",
            sha256_hex(orig_body)
        );
        let sig_b64 = URL_SAFE_NO_PAD.encode(sk.sign(orig_payload.as_bytes()).to_bytes());

        // Chữ ký khớp thân gốc -> hợp lệ
        assert!(verify_ed25519_signature(&pk_b64, orig_payload.as_bytes(), &sig_b64).is_ok());

        // Kịch bản ATK-08 (GAP #2): VPS Proxy bị chiếm root sửa body -> chữ ký bắt buộc THẤT BẠI!
        let tampered_payload = format!(
            "{node_id}\n{ts}\n{nonce}\nPOST\n/api/ssh/exec\n{}",
            sha256_hex(tampered_body)
        );
        assert!(verify_ed25519_signature(&pk_b64, tampered_payload.as_bytes(), &sig_b64).is_err());

        // Chống phát lại trong cửa sổ 120s (NonceCache)
        let cache = NonceCache::new();
        assert!(cache.check_and_insert(nonce));
        assert!(!cache.check_and_insert(nonce));
    }

    #[test]
    fn dns_rebinding_host_and_origin_guard_rejects_foreign_domains() {
        assert!(is_allowed_local_host("127.0.0.1"));
        assert!(is_allowed_local_host("localhost"));
        assert!(!is_allowed_local_host("evil.attacker.com"));
        assert!(!is_allowed_local_origin("https://evil.attacker.com"));
        assert!(is_allowed_local_origin("http://127.0.0.1:8788"));
    }

    #[test]
    fn local_otp_global_lockout_and_pop_verification() {
        let (_layer, io) = socketioxide::SocketIo::new_layer();
        let otp_mgr = crate::local_auth::otp::LocalOtpManager::new(io);
        let sk = SigningKey::from_bytes(&[0x44u8; 32]);
        let pk_b64 = URL_SAFE_NO_PAD.encode(sk.verifying_key().to_bytes());

        let (ch_id, _) = otp_mgr
            .start_challenge(
                "dev-1".into(),
                "u-1".into(),
                "a@gmail.com".into(),
                "Pixel 9".into(),
                "android".into(),
                "os-id-1".into(),
                "1.2.3.4".into(),
                pk_b64.clone(),
            )
            .unwrap();
        // Thiết bị thứ 2 không thể tạo challenge đè khi đã có 1 challenge active trên máy local
        let conflict = otp_mgr.start_challenge(
            "dev-2".into(),
            "u-1".into(),
            "a@gmail.com".into(),
            "Evil".into(),
            "linux".into(),
            "os-id-2".into(),
            "5.6.7.8".into(),
            pk_b64.clone(),
        );
        assert!(conflict.is_err());

        let code = otp_mgr.current_display().unwrap().otp_code;
        let pop_msg = format!("{ch_id}\n{code}\n{pk_b64}");
        let pop_sig = URL_SAFE_NO_PAD.encode(sk.sign(pop_msg.as_bytes()).to_bytes());

        // Sai OTP -> từ chối
        assert!(otp_mgr
            .verify_challenge("dev-1", &ch_id, "999999", &pop_sig)
            .is_err());
        // Đúng OTP + Đúng chữ ký PoP Ed25519 -> ghép cặp thành công & xóa OTP khỏi RAM ngay!
        let trusted = otp_mgr
            .verify_challenge("dev-1", &ch_id, &code, &pop_sig)
            .unwrap();
        assert_eq!(trusted.device_id, "dev-1");
        assert!(otp_mgr.current_display().is_none());
    }
}
