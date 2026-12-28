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

/// Tham số truy vấn quota theo tài khoản. `accountId` tùy chọn: thiếu hoặc rỗng hoặc `"main"` = Main.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QuotaAccountQuery {
    pub account_id: Option<String>,
}

/// Tên cũ giữ tương thích cho các caller/test `GET /api/quota/agy`.
#[allow(dead_code)]
pub type AgyQuotaQuery = QuotaAccountQuery;

/// Báo cáo khi tác vụ lấy quota không chạy xong (lỗi thread): để client hiện "không có dữ liệu"
fn unavailable(provider: &str) -> QuotaReport {
    QuotaReport {
        provider: provider.to_string(),
        groups: Vec::new(),
        error: "Không lấy được dữ liệu quota".to_string(),
        verification_url: String::new(),
    }
}

/// Báo cáo chỉ có lỗi (không có nhóm quota) cho `provider`.
fn provider_error(provider: &str, error: &str) -> QuotaReport {
    QuotaReport {
        provider: provider.to_string(),
        groups: Vec::new(),
        error: error.to_string(),
        verification_url: String::new(),
    }
}

/// Báo cáo agy chỉ có lỗi (không có nhóm quota).
fn agy_error(error: &str) -> QuotaReport {
    provider_error("agy", error)
}

/// Chọn tài khoản CLI (Claude/Codex) theo `accountId` mà không đụng DB.
/// Thiếu/rỗng/`main` (không phân biệt hoa thường) → `Ok(None)`; `sb-...` hợp lệ → `Ok(Some(id))`.
fn cli_account_for_query(account_id: Option<&str>) -> Result<Option<String>, String> {
    let Some(id) = crate::claude_auth::normalize_account_id(account_id) else {
        return Ok(None);
    };
    crate::cli_sandbox::validate_id(&id)?;
    Ok(Some(id))
}

/// Quota Claude theo `accountId` (đọc state/DB, gọi trong `spawn_blocking`).
/// Main giữ nguyên đường cũ. Sandbox: id sai định dạng hoặc không tồn tại → báo lỗi tiếng Việt (HTTP 200).
pub fn claude_quota_report_for_query(account_id: Option<&str>) -> QuotaReport {
    match cli_account_for_query(account_id) {
        Ok(None) => scanner::claude_quota_report(),
        Ok(Some(id)) => match store::get_cli_sandbox_account("claude-cli", &id) {
            Ok(Some(_)) => scanner::claude_quota_report_for(Some(&id)),
            Ok(None) => provider_error("claude", "Không tìm thấy tài khoản Claude sandbox này"),
            Err(e) => provider_error(
                "claude",
                &format!("Không đọc được tài khoản Claude sandbox: {e}"),
            ),
        },
        Err(e) => provider_error("claude", &e),
    }
}

/// Quota Codex theo `accountId` (đọc RAM/DB, gọi trong `spawn_blocking`).
/// Main giữ nguyên đường cũ. Sandbox: id sai định dạng hoặc không tồn tại → báo lỗi tiếng Việt (HTTP 200).
pub fn codex_quota_report_for_query(account_id: Option<&str>) -> QuotaReport {
    match cli_account_for_query(account_id) {
        Ok(None) => scanner::codex_quota_cached(),
        Ok(Some(id)) => match store::get_cli_sandbox_account("codex", &id) {
            Ok(Some(_)) => scanner::codex_quota_cached_for(Some(&id)),
            Ok(None) => provider_error("codex", "Không tìm thấy tài khoản Codex sandbox này"),
            Err(e) => provider_error(
                "codex",
                &format!("Không đọc được tài khoản Codex sandbox: {e}"),
            ),
        },
        Err(e) => provider_error("codex", &e),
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

/// Quota Codex (ChatGPT): `GET /api/quota/codex[?accountId=<id>]`. Đọc dữ liệu đã lưu, kèm thời điểm reset.
/// Không có `accountId` = tài khoản Main (như cũ); có `accountId` = quota của đúng tài khoản sandbox.
pub async fn handle_quota_codex(Query(q): Query<QuotaAccountQuery>) -> impl IntoResponse {
    Json(
        tokio::task::spawn_blocking(move || codex_quota_report_for_query(q.account_id.as_deref()))
            .await
            .unwrap_or_else(|_| unavailable("codex")),
    )
}

/// Quota Antigravity: `GET /api/quota/agy[?accountId=<id>]`. Đọc snapshot trong DB (không mở hub hay TUI khi đang đọc).
/// Không có `accountId` = tài khoản Main (như cũ); có `accountId` = quota của đúng tài khoản sandbox.
pub async fn handle_quota_agy(Query(q): Query<QuotaAccountQuery>) -> impl IntoResponse {
    Json(
        tokio::task::spawn_blocking(move || agy_quota_report_for_query(q.account_id.as_deref()))
            .await
            .unwrap_or_else(|_| unavailable("agy")),
    )
}

/// Quota Claude Code CLI: `GET /api/quota/claude[?accountId=<id>]`. Đọc trạng thái đã lưu, không chạy CLI.
/// Không có `accountId` = tài khoản Main (như cũ); có `accountId` = quota của đúng tài khoản sandbox.
pub async fn handle_quota_claude(Query(q): Query<QuotaAccountQuery>) -> impl IntoResponse {
    Json(
        tokio::task::spawn_blocking(move || claude_quota_report_for_query(q.account_id.as_deref()))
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

    #[test]
    fn cli_account_query_selects_main_or_valid_sandbox_and_rejects_bad_ids() {
        assert_eq!(cli_account_for_query(None).unwrap(), None);
        assert_eq!(cli_account_for_query(Some("")).unwrap(), None);
        assert_eq!(cli_account_for_query(Some("   ")).unwrap(), None);
        assert_eq!(cli_account_for_query(Some("main")).unwrap(), None);
        assert_eq!(cli_account_for_query(Some("MAIN")).unwrap(), None);
        assert_eq!(
            cli_account_for_query(Some(" sb-0123456789ab ")).unwrap(),
            Some("sb-0123456789ab".to_string())
        );

        let rc = claude_quota_report_for_query(Some("../bad"));
        assert_eq!(rc.provider, "claude");
        assert!(rc.groups.is_empty());
        assert!(!rc.error.is_empty());

        let rx = codex_quota_report_for_query(Some("../bad"));
        assert_eq!(rx.provider, "codex");
        assert!(rx.groups.is_empty());
        assert!(!rx.error.is_empty());
    }
}
