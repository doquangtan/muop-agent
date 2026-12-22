//! REST đăng nhập Codex: `/api/codex/auth/*`. Mọi route trả `CodexAuthEvent` với HTTP 200;
//! lỗi nghiệp vụ nằm trong `phase`/`error` (cùng quy ước với `/api/claude/auth/*`).

use crate::codex_auth::{self, CodexAuthEvent};
use axum::Json;

/// `GET /api/codex/auth/status`: trạng thái đăng nhập, email và gói
pub async fn handle_codex_auth_status() -> Json<CodexAuthEvent> {
    Json(codex_auth::status().await)
}

/// `POST /api/codex/auth/login/start` (alias `/api/codex/auth/start`): bắt đầu đăng nhập ChatGPT, trả link
pub async fn handle_codex_login_start() -> Json<CodexAuthEvent> {
    Json(codex_auth::start_login().await)
}

/// `POST /api/codex/auth/login/cancel` (alias `/api/codex/auth/cancel`): hủy lần đăng nhập đang chờ
pub async fn handle_codex_login_cancel() -> Json<CodexAuthEvent> {
    Json(codex_auth::cancel_login().await)
}

/// `POST /api/codex/auth/logout`: đăng xuất và xóa danh sách model Codex đã lưu
pub async fn handle_codex_logout() -> Json<CodexAuthEvent> {
    Json(codex_auth::logout().await)
}
