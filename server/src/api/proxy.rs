//! API quản trị kết nối Reverse Tunnel Proxy (CHỈ gắn trên cổng local/LAN, KHÔNG gắn trên tunnel router!).

use crate::chat::AppState;
use crate::proxy_tunnel::client::{self, PollNodeLoginResult};
use axum::{
    extract::State,
    http::StatusCode,
    response::{IntoResponse, Response},
    Json,
};
use serde::Deserialize;
use serde_json::json;

fn err_resp(status: StatusCode, error: &str) -> Response {
    (status, Json(json!({ "ok": false, "error": error }))).into_response()
}

pub async fn handle_proxy_status(State(state): State<AppState>) -> impl IntoResponse {
    let status = state.proxy_tunnel.status();
    let pending = state.proxy_tunnel.get_pending_login();
    Json(json!({
        "ok": true,
        "status": status,
        "pendingLogin": pending,
    }))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProxyLoginStartReq {
    pub proxy_url: String,
    #[serde(default)]
    pub node_name: String,
}

pub async fn handle_proxy_login_start(
    State(state): State<AppState>,
    Json(req): Json<ProxyLoginStartReq>,
) -> Response {
    if req.proxy_url.trim().is_empty() {
        return err_resp(
            StatusCode::BAD_REQUEST,
            "Vui lòng nhập địa chỉ máy chủ Proxy",
        );
    }
    let hostname = crate::scanner::detect_hostname();
    let node_name = if req.node_name.trim().is_empty() {
        hostname.clone()
    } else {
        req.node_name.trim().to_string()
    };
    match client::start_google_device_flow(&req.proxy_url, &node_name, &hostname).await {
        Ok(pending) => {
            state.proxy_tunnel.set_pending_login(Some(pending.clone()));
            state.proxy_tunnel.emit_status("login_started", None);
            state
                .proxy_tunnel
                .start_pending_login_watcher(pending.clone());
            Json(json!({
                "ok": true,
                "pendingLogin": pending,
            }))
            .into_response()
        }
        Err(e) => err_resp(StatusCode::BAD_GATEWAY, &e),
    }
}

pub async fn handle_proxy_login_poll(State(state): State<AppState>) -> Response {
    let Some(pending) = state.proxy_tunnel.get_pending_login() else {
        let status = state.proxy_tunnel.status();
        // Nếu watcher nền vừa hoàn tất đăng nhập xong -> trả thành công luôn thay vì 404
        if status.configured {
            return Json(json!({
                "ok": true,
                "pending": false,
                "connected": status.connected,
                "status": status,
            }))
            .into_response();
        }
        return err_resp(
            StatusCode::NOT_FOUND,
            "Không có phiên đăng nhập Proxy nào đang chờ xác nhận",
        );
    };
    match client::poll_google_device_flow(&pending).await {
        PollNodeLoginResult::Pending => Json(json!({
            "ok": true,
            "pending": true,
            "status": state.proxy_tunnel.status(),
        }))
        .into_response(),
        PollNodeLoginResult::Approved(cfg) => {
            if let Err(e) = state.proxy_tunnel.save_and_activate(cfg) {
                return err_resp(StatusCode::INTERNAL_SERVER_ERROR, &e);
            }
            Json(json!({
                "ok": true,
                "pending": false,
                "connected": true,
                "status": state.proxy_tunnel.status(),
            }))
            .into_response()
        }
        PollNodeLoginResult::Failed(e) => {
            state.proxy_tunnel.set_pending_login(None);
            err_resp(StatusCode::FORBIDDEN, &e)
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProxyToggleReq {
    pub enabled: bool,
}

pub async fn handle_proxy_toggle(
    State(state): State<AppState>,
    Json(req): Json<ProxyToggleReq>,
) -> Response {
    match state.proxy_tunnel.set_enabled(req.enabled) {
        Ok(()) => {
            Json(json!({ "ok": true, "status": state.proxy_tunnel.status() })).into_response()
        }
        Err(e) => err_resp(StatusCode::BAD_REQUEST, &e),
    }
}

pub async fn handle_proxy_logout(State(state): State<AppState>) -> Response {
    if let Err(e) = state.proxy_tunnel.unregister_node_on_proxy().await {
        tracing::warn!("⚠️ Không thể xóa node trên Proxy (tiếp tục dọn cục bộ): {e}");
    }
    state.local_auth.otp.clear_active();
    if let Err(e) = state.local_auth.store.clear_all() {
        return err_resp(
            StatusCode::INTERNAL_SERVER_ERROR,
            &format!("Không xóa được danh sách thiết bị đã ghép cặp: {e}"),
        );
    }
    match state.proxy_tunnel.logout() {
        Ok(()) => {
            Json(json!({ "ok": true, "status": state.proxy_tunnel.status() })).into_response()
        }
        Err(e) => err_resp(StatusCode::INTERNAL_SERVER_ERROR, &e),
    }
}
