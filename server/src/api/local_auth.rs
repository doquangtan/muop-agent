//! API ghép cặp Lớp 3 (6 số OTP cục bộ + dẫn xuất `Key_X` -> Proxy băm thành `Edge_Token`)
//! và các route quản trị thiết bị tin cậy (CHỈ gắn trên cổng local/LAN, KHÔNG gắn trên tunnel router!).

use crate::chat::AppState;
use crate::local_auth::server_key::derive_key_x_b64;
use axum::{
    extract::State,
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    Json,
};
use serde::Deserialize;
use serde_json::json;
use zeroize::Zeroize;

fn err_resp(status: StatusCode, code: &str, error: &str) -> Response {
    (
        status,
        Json(json!({ "ok": false, "code": code, "error": error })),
    )
        .into_response()
}

fn header_val(headers: &HeaderMap, name: &str) -> String {
    headers
        .get(name)
        .and_then(|v| v.to_str().ok())
        .map(|s| s.trim().to_string())
        .unwrap_or_default()
}

/// `GET /api/local-auth/status` (đi qua được tunnel trước khi có `Edge_Token`):
/// chỉ báo xem `device_id` hiện tại đã ghép cặp trên máy local này hay chưa.
pub async fn handle_local_auth_status(
    State(state): State<AppState>,
    headers: HeaderMap,
) -> impl IntoResponse {
    let device_id = header_val(&headers, "x-muop-actor-device");
    let paired = !device_id.is_empty() && state.local_auth.store.get(&device_id).is_some();
    Json(json!({
        "ok": true,
        "paired": paired,
        "nodeId": state.proxy_tunnel.current_node_id(),
    }))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChallengeReq {
    #[serde(default)]
    pub device_name: String,
    #[serde(default)]
    pub platform: String,
    pub os_device_id: String,
    /// Khóa công khai Ed25519 (32 byte base64url) do Native App tạo và giữ Private Key trong Secure Storage
    pub ed25519_pubkey: String,
}

/// `POST /api/local-auth/challenge` (đi qua được tunnel):
/// sinh 6 chữ số OTP trong RAM (TTL 3p) hiển thị trên máy local, chỉ trả `challengeId` về Native App!
pub async fn handle_local_auth_challenge(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<ChallengeReq>,
) -> Response {
    let device_id = header_val(&headers, "x-muop-actor-device");
    let user_id = header_val(&headers, "x-muop-actor-user");
    let email = header_val(&headers, "x-muop-actor-email");
    let actor_ip = header_val(&headers, "x-muop-actor-ip");
    if device_id.is_empty() || user_id.is_empty() {
        return err_resp(
            StatusCode::BAD_REQUEST,
            "MISSING_ACTOR_CONTEXT",
            "Yêu cầu ghép cặp phải đi qua Proxy đã xác thực",
        );
    }
    let name = if req.device_name.trim().is_empty() {
        "Native Device".to_string()
    } else {
        req.device_name.trim().chars().take(64).collect()
    };
    let os_device_id: String = req.os_device_id.trim().chars().take(128).collect();
    if os_device_id.is_empty() {
        return err_resp(
            StatusCode::BAD_REQUEST,
            "MISSING_OS_DEVICE_ID",
            "Thiếu định danh thiết bị (osDeviceId)",
        );
    }

    match state.local_auth.otp.start_challenge(
        device_id,
        user_id,
        email,
        name,
        req.platform.trim().chars().take(32).collect(),
        os_device_id,
        if actor_ip.is_empty() { "unknown".into() } else { actor_ip },
        req.ed25519_pubkey,
    ) {
        Ok((challenge_id, expires_in_secs)) => Json(json!({
            "ok": true,
            "challengeId": challenge_id,
            "expiresInSecs": expires_in_secs,
            "message": "Đã hiển thị mã 6 số trên máy chủ local — hãy đọc mã và nhập để hoàn tất ghép cặp",
        }))
        .into_response(),
        Err((status, code, msg)) => err_resp(status, &code, &msg),
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VerifyChallengeReq {
    pub challenge_id: String,
    pub otp_code: String,
    /// Chữ ký Proof-of-Possession Ed25519 trên `challenge_id + "\n" + otp_code + "\n" + ed25519_pubkey`
    pub proof_signature: String,
}

/// `POST /api/local-auth/verify` (đi qua được tunnel):
/// 1. Xác minh 6 số OTP + chữ ký Ed25519 Proof-of-Possession.
/// 2. Dẫn xuất `Key_X = HMAC-SHA256(server_key, node_id || device_identity)` trong RAM.
/// 3. Gửi `Key_X` lên Proxy -> Proxy băm lại lần 2 với `proxy_secret_key` trả về `Edge_Token` (`mpet_...`).
/// 4. Lưu thiết bị vào `trusted_devices.json` (0600) và trả `Edge_Token` về cho Native App!
pub async fn handle_local_auth_verify(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<VerifyChallengeReq>,
) -> Response {
    let device_id = header_val(&headers, "x-muop-actor-device");
    if device_id.is_empty() {
        return err_resp(
            StatusCode::BAD_REQUEST,
            "MISSING_ACTOR_CONTEXT",
            "Thiếu định danh thiết bị từ Proxy",
        );
    }
    let Some(node_id) = state.proxy_tunnel.current_node_id() else {
        return err_resp(
            StatusCode::SERVICE_UNAVAILABLE,
            "NODE_NOT_REGISTERED",
            "Máy chủ local chưa đăng ký node với Proxy",
        );
    };

    let trusted = match state.local_auth.otp.verify_challenge(
        &device_id,
        req.challenge_id.trim(),
        req.otp_code.trim(),
        req.proof_signature.trim(),
    ) {
        Ok(t) => t,
        Err((status, code, msg)) => return err_resp(status, &code, &msg),
    };

    // Tính Key_X trong RAM, gửi lên Proxy băm tầng 2 thành Edge_Token rồi xóa Key_X & server_key khỏi RAM ngay
    let mut server_key = match state.local_auth.load_or_create_server_key() {
        Ok(k) => k,
        Err(e) => return err_resp(StatusCode::INTERNAL_SERVER_ERROR, "SERVER_KEY_ERROR", &e),
    };
    let mut key_x_b64 = derive_key_x_b64(&server_key, &node_id, &trusted.device_identity_hex);
    server_key.zeroize();

    let edge_token = match state
        .proxy_tunnel
        .register_device_key_x(&trusted.device_id, &key_x_b64)
        .await
    {
        Ok(t) => t,
        Err(e) => {
            key_x_b64.zeroize();
            return err_resp(StatusCode::BAD_GATEWAY, "PROXY_BINDING_FAILED", &e);
        }
    };
    key_x_b64.zeroize();

    if let Err(e) = state.local_auth.store.upsert(trusted.clone()) {
        let _ = state
            .proxy_tunnel
            .delete_device_key_on_proxy(&trusted.device_id)
            .await;
        return err_resp(StatusCode::INTERNAL_SERVER_ERROR, "STORE_ERROR", &e);
    }

    if let Some(ns) = state.io.of("/") {
        let _ = ns.emit(
            "local-auth:devices-updated",
            &json!({ "pairedDeviceId": trusted.device_id }),
        );
    }

    Json(json!({
        "ok": true,
        "paired": true,
        "nodeId": node_id,
        "deviceId": trusted.device_id,
        "edgeToken": edge_token,
    }))
    .into_response()
}

// ============================================================================
// Các route quản trị CHỈ CHẠY TRÊN CỔNG LOCAL (KHÔNG gắn trên tunnel router!)
// ============================================================================

pub async fn handle_local_pending_otp(State(state): State<AppState>) -> impl IntoResponse {
    Json(json!({
        "ok": true,
        "pending": state.local_auth.otp.current_display(),
    }))
}

pub async fn handle_local_reject_otp(State(state): State<AppState>) -> impl IntoResponse {
    let rejected = state.local_auth.otp.reject_active();
    Json(json!({ "ok": true, "rejected": rejected }))
}

pub async fn handle_local_list_devices(State(state): State<AppState>) -> impl IntoResponse {
    let devices = state.local_auth.store.list();
    Json(json!({ "ok": true, "devices": devices }))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RevokeDeviceReq {
    pub device_id: String,
}

pub async fn handle_local_revoke_device(
    State(state): State<AppState>,
    Json(req): Json<RevokeDeviceReq>,
) -> Response {
    let did = req.device_id.trim().to_string();
    if did.is_empty() {
        return err_resp(StatusCode::BAD_REQUEST, "INVALID_ID", "Thiếu deviceId");
    }
    if let Err(e) = state.local_auth.store.remove(&did) {
        return err_resp(StatusCode::INTERNAL_SERVER_ERROR, "STORE_ERROR", &e);
    }
    let _ = state.proxy_tunnel.delete_device_key_on_proxy(&did).await;
    // Kèm nodeId để thiết bị từ xa biết cần bỏ Edge_Token của node nào (mỗi node có token riêng)
    let node_id = state.proxy_tunnel.current_node_id().unwrap_or_default();
    if let Some(ns) = state.io.of("/") {
        // Socket của thiết bị từ xa đi qua tunnel cũng nằm trong namespace "/", nên sẽ nhận sự kiện này
        let _ = ns.emit(
            "local-auth:devices-updated",
            &json!({ "revokedDeviceId": did, "nodeId": node_id }),
        );
    }
    Json(json!({ "ok": true })).into_response()
}

pub async fn handle_local_rotate_key(State(state): State<AppState>) -> Response {
    if let Err(e) = state.local_auth.rotate_server_key() {
        return err_resp(StatusCode::INTERNAL_SERVER_ERROR, "ROTATE_ERROR", &e);
    }
    let _ = state.proxy_tunnel.clear_all_keys_on_proxy().await;
    Json(json!({
        "ok": true,
        "message": "Đã xoay khóa máy chủ local và vô hiệu hóa toàn bộ thiết bị cũ trên Proxy",
    }))
    .into_response()
}
