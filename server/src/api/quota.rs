use crate::agy_account::AccountKey;
use crate::infra::store;
use crate::models::QuotaReport;
use crate::scanner;
use axum::{extract::Query, response::IntoResponse, Json};
use serde::{Deserialize, Serialize};

/// Quota của mọi provider: `GET /api/quota`. `agy` và `claude` giữ nguyên dạng `QuotaSnapshot`, thêm `codex`.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct QuotaAll {
    pub agy: QuotaReport,
    pub claude: QuotaReport,
    pub codex: QuotaReport,
}

/// Tham số của `GET /api/quota/agy`. `accountId` tùy chọn: thiếu hoặc rỗng = tài khoản Main.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgyQuotaQuery {
    pub account_id: Option<String>,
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

/// Báo cáo agy chỉ có lỗi (không có nhóm quota).
fn agy_error(error: &str) -> QuotaReport {
    QuotaReport {
        provider: "agy".to_string(),
        groups: Vec::new(),
        error: error.to_string(),
        verification_url: String::new(),
    }
}

/// Chọn tài khoản agy theo `accountId` mà không đụng DB. Thiếu/rỗng/`main` → Main; `sb-...` → sandbox
/// (chưa kiểm tra tồn tại); id sai định dạng → lỗi tiếng Việt.
fn agy_account_for_query(account_id: Option<&str>) -> Result<AccountKey, String> {
    AccountKey::from_account_id(account_id)
}

/// Quota agy theo `accountId` (đọc DB, gọi trong `spawn_blocking`).
/// Main giữ nguyên đường cũ. Sandbox: id không có trong DB → lỗi tiếng Việt (HTTP 200 như các lỗi quota khác).
pub fn agy_quota_report_for_query(account_id: Option<&str>) -> QuotaReport {
    match agy_account_for_query(account_id) {
        Ok(AccountKey::Main) => scanner::agy_quota_report(false),
        Ok(AccountKey::Sandbox(id)) => match store::get_agy_sandbox_account(&id) {
            Ok(Some(_)) => scanner::agy_quota_report_for_account(Some(&id), false),
            Ok(None) => agy_error("Không tìm thấy tài khoản agy sandbox này"),
            Err(e) => agy_error(&format!("Không đọc được tài khoản agy sandbox: {e}")),
        },
        Err(e) => agy_error(&e),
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

/// Quota Antigravity: `GET /api/quota/agy[?accountId=<id>]`. Đọc snapshot trong DB (không mở hub hay TUI khi đang đọc).
/// Không có `accountId` = tài khoản Main (như cũ); có `accountId` = quota của đúng tài khoản sandbox.
pub async fn handle_quota_agy(Query(q): Query<AgyQuotaQuery>) -> impl IntoResponse {
    Json(
        tokio::task::spawn_blocking(move || agy_quota_report_for_query(q.account_id.as_deref()))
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn agy_quota_query_reads_camel_case_account_id() {
        let q: AgyQuotaQuery =
            serde_json::from_value(serde_json::json!({ "accountId": "sb-0123456789ab" })).unwrap();
        assert_eq!(q.account_id.as_deref(), Some("sb-0123456789ab"));
    }

    #[test]
    fn agy_quota_query_without_account_id_is_none() {
        let q: AgyQuotaQuery = serde_json::from_value(serde_json::json!({})).unwrap();
        assert!(q.account_id.is_none());
    }

    #[test]
    fn missing_blank_or_main_account_id_selects_main() {
        assert!(matches!(agy_account_for_query(None), Ok(AccountKey::Main)));
        assert!(matches!(
            agy_account_for_query(Some("")),
            Ok(AccountKey::Main)
        ));
        assert!(matches!(
            agy_account_for_query(Some("   ")),
            Ok(AccountKey::Main)
        ));
        assert!(matches!(
            agy_account_for_query(Some("main")),
            Ok(AccountKey::Main)
        ));
    }

    #[test]
    fn well_formed_sandbox_id_selects_sandbox() {
        match agy_account_for_query(Some("sb-0123456789ab")) {
            Ok(AccountKey::Sandbox(id)) => assert_eq!(id, "sb-0123456789ab"),
            _ => panic!("sb- id phải chọn nhánh sandbox"),
        }
    }

    #[test]
    fn malformed_account_id_is_rejected_before_db() {
        // Lỗi định dạng được chặn trước khi chạm DB nên test không phụ thuộc DB toàn cục.
        assert!(agy_account_for_query(Some("../bad")).is_err());
        let r = agy_quota_report_for_query(Some("../bad"));
        assert_eq!(r.provider, "agy");
        assert!(r.groups.is_empty());
        assert!(!r.error.is_empty());
        assert!(r.verification_url.is_empty());
    }
}
