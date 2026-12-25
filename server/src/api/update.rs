//! REST API quản lý cập nhật OTA (`/api/update/*`).
//! Mọi tác vụ I/O (SQLite, curl, fs, systemd-run/launchctl) được bọc trong `spawn_blocking`.

use axum::{
    extract::State,
    http::StatusCode,
    response::{IntoResponse, Response},
    Extension, Json,
};
use serde::Deserialize;
use serde_json::json;

use crate::chat::AppState;
use crate::local_auth::verify::ProxyActorContext;
use crate::update::apply::ApplyRequest;
use crate::update::service;

fn is_viewer(actor: &Option<Extension<ProxyActorContext>>) -> bool {
    actor
        .as_ref()
        .is_some_and(|Extension(ctx)| ctx.role == "viewer")
}

fn viewer_forbidden() -> Response {
    (
        StatusCode::FORBIDDEN,
        Json(json!({
            "ok": false,
            "error": "Vai trò viewer không được phép thay đổi hoặc cài đặt bản cập nhật."
        })),
    )
        .into_response()
}

/// `GET /api/update/status`: đọc trạng thái cập nhật đã lưu (không gọi mạng).
pub async fn handle_update_status(State(state): State<AppState>) -> impl IntoResponse {
    let status =
        tokio::task::spawn_blocking(move || service::get_or_init().status_blocking(Some(&state)))
            .await
            .unwrap_or_else(|_| service::get_or_init().status_blocking(None));
    Json(status)
}

/// `POST /api/update/check`: kiểm tra bản phát hành mới trên VPS, xác minh chữ ký và trả status.
pub async fn handle_update_check(State(_state): State<AppState>) -> impl IntoResponse {
    let status = tokio::task::spawn_blocking(move || service::get_or_init().check_now_blocking())
        .await
        .unwrap_or_else(|_| service::get_or_init().status_blocking(None));
    Json(status)
}

/// `POST /api/update/download`: bắt đầu tải nền gói cập nhật, trả ngay `state=downloading`.
pub async fn handle_update_download(
    State(state): State<AppState>,
    actor: Option<Extension<ProxyActorContext>>,
) -> Response {
    if is_viewer(&actor) {
        return viewer_forbidden();
    }
    let res = tokio::task::spawn_blocking(move || {
        service::get_or_init().start_download_blocking(Some(&state))
    })
    .await;
    match res {
        Ok(Ok(status)) => (StatusCode::OK, Json(status)).into_response(),
        Ok(Err(status)) => (StatusCode::BAD_REQUEST, Json(status)).into_response(),
        Err(_) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({
                "ok": false,
                "error": "Không thể khởi chạy tác vụ tải bản cập nhật."
            })),
        )
            .into_response(),
    }
}

/// `POST /api/update/cancel`: hủy tải đang chạy hoặc hủy trạng thái `ready`.
pub async fn handle_update_cancel(
    State(state): State<AppState>,
    actor: Option<Extension<ProxyActorContext>>,
) -> Response {
    if is_viewer(&actor) {
        return viewer_forbidden();
    }
    let res =
        tokio::task::spawn_blocking(move || service::get_or_init().cancel_blocking(Some(&state)))
            .await;
    match res {
        Ok(Ok(status)) => (StatusCode::OK, Json(status)).into_response(),
        Ok(Err(status)) => (StatusCode::CONFLICT, Json(status)).into_response(),
        Err(_) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({
                "ok": false,
                "error": "Không thể hủy bản cập nhật."
            })),
        )
            .into_response(),
    }
}

/// `POST /api/update/apply`: kiểm tra điều kiện chặn, mật khẩu sudo, chạy `apply.sh` tách rời.
/// - Có lượt chat hoặc kế hoạch PM đang chạy mà không `force` -> HTTP 409 + `blockedReason`.
/// - Chưa có mật khẩu và máy cần -> HTTP 200 với `needsPassword: true, passwordKind: "sudo"`.
pub async fn handle_update_apply(
    State(state): State<AppState>,
    actor: Option<Extension<ProxyActorContext>>,
    body: Option<Json<ApplyRequest>>,
) -> Response {
    if is_viewer(&actor) {
        return viewer_forbidden();
    }
    let req = body.map(|b| b.0).unwrap_or_default();
    let res =
        tokio::task::spawn_blocking(move || service::get_or_init().apply_blocking(req, &state))
            .await;
    match res {
        Ok((code, payload)) => (code, Json(payload)).into_response(),
        Err(_) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({
                "ok": false,
                "error": "Không thể thực thi yêu cầu cài đặt bản cập nhật."
            })),
        )
            .into_response(),
    }
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateConfigRequest {
    /// Trường `url` cũ (nếu client còn gửi) bị bỏ qua: URL cập nhật cố định theo bản build.
    #[serde(default)]
    pub auto_check: Option<bool>,
}

/// `GET /api/update/config`: lấy cấu hình `{url, autoCheck}`.
pub async fn handle_update_config_get() -> impl IntoResponse {
    let cfg = service::get_or_init().config();
    Json(json!({
        "ok": true,
        "url": cfg.url,
        "autoCheck": cfg.auto_check,
    }))
}

/// `POST /api/update/config`: cập nhật `{url, autoCheck}`, validate http/https và lưu DB.
pub async fn handle_update_config_set(
    State(state): State<AppState>,
    actor: Option<Extension<ProxyActorContext>>,
    Json(req): Json<UpdateConfigRequest>,
) -> Response {
    if is_viewer(&actor) {
        return viewer_forbidden();
    }
    let res = tokio::task::spawn_blocking(move || {
        service::get_or_init().set_config_blocking(req.auto_check, Some(&state))
    })
    .await;
    match res {
        Ok(Ok((cfg, status))) => (
            StatusCode::OK,
            Json(json!({
                "ok": true,
                "url": cfg.url,
                "autoCheck": cfg.auto_check,
                "status": status,
            })),
        )
            .into_response(),
        Ok(Err(error)) => (
            StatusCode::BAD_REQUEST,
            Json(json!({
                "ok": false,
                "error": error,
            })),
        )
            .into_response(),
        Err(_) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({
                "ok": false,
                "error": "Không thể lưu cấu hình cập nhật."
            })),
        )
            .into_response(),
    }
}
