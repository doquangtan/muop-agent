use crate::models::QuotaReport;
use crate::scanner;
use axum::{response::IntoResponse, Json};
use serde::Serialize;

/// Quota của mọi provider: `GET /api/quota`. `agy` và `claude` giữ nguyên dạng `QuotaSnapshot`, thêm `codex`.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct QuotaAll {
    pub agy: QuotaReport,
    pub claude: QuotaReport,
    pub codex: QuotaReport,
}

/// Báo cáo khi tác vụ lấy quota không chạy xong (lỗi thread): để client hiện "không có dữ liệu"
fn unavailable(provider: &str) -> QuotaReport {
    QuotaReport {
        provider: provider.to_string(),
        groups: Vec::new(),
        error: "Không lấy được dữ liệu quota".to_string(),
        verification_url: String::new(),
    }
}

/// Quota của cả ba provider: `GET /api/quota`.
/// Chỉ đọc DB (agy, Claude, Codex đều ghi bởi watcher và lượt chat, xem `scanner::quota_refresh`), không chờ CLI hay RPC.
pub async fn handle_quota_all() -> impl IntoResponse {
    let (agy, claude) = tokio::join!(
        tokio::task::spawn_blocking(|| scanner::agy_quota_report(false)),
        tokio::task::spawn_blocking(scanner::claude_quota_report),
    );
    Json(QuotaAll {
        agy: agy.unwrap_or_else(|_| unavailable("agy")),
        claude: claude.unwrap_or_else(|_| unavailable("claude")),
        codex: scanner::codex_quota_cached(),
    })
}

/// Quota Codex (ChatGPT): `GET /api/quota/codex`. Đọc dữ liệu đã lưu, kèm thời điểm reset.
pub async fn handle_quota_codex() -> impl IntoResponse {
    Json(scanner::codex_quota_cached())
}

/// Quota Antigravity: `GET /api/quota/agy`. Đọc snapshot trong DB (không mở hub hay TUI khi đang đọc).
pub async fn handle_quota_agy() -> impl IntoResponse {
    Json(
        tokio::task::spawn_blocking(|| scanner::agy_quota_report(false))
            .await
            .unwrap_or_else(|_| unavailable("agy")),
    )
}

/// Quota Claude Code CLI: `GET /api/quota/claude`. Đọc trạng thái đã lưu, không chạy CLI.
pub async fn handle_quota_claude() -> impl IntoResponse {
    Json(
        tokio::task::spawn_blocking(scanner::claude_quota_report)
            .await
            .unwrap_or_else(|_| unavailable("claude")),
    )
}
