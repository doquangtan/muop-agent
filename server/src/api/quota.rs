use crate::agy_account::{self, AccountKey, AccountSnapshot};
use crate::infra::store;
use crate::models::{ModelQuotaGroup, QuotaReport};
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

/// Tham số truy vấn `GET /api/quota/overview`.
#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QuotaOverviewQuery {
    #[serde(default)]
    pub refresh: Option<bool>,
}

/// Tổng quan quota của mọi CLI và tài khoản (Main + Sandbox): `GET /api/quota/overview`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QuotaOverviewResponse {
    pub items: Vec<CliQuotaOverviewItem>,
}

/// Một phần tử quota trong `GET /api/quota/overview` (mỗi CLI + tài khoản Main/Sandbox).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CliQuotaOverviewItem {
    pub id: String,
    pub provider: String,
    pub cli_name: String,
    pub environment: String,
    pub account_id: String,
    pub account_label: String,
    pub account: String,
    pub plan: String,
    pub logged_in: bool,
    pub enabled: bool,
    pub groups: Vec<ModelQuotaGroup>,
    pub error: String,
    pub verification_url: String,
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

fn cli_display_name(provider: &str) -> &'static str {
    match provider {
        "agy" => "Antigravity",
        "claude" => "Claude Code",
        "codex" => "Codex",
        _ => "",
    }
}

/// Dựng một phần tử tổng quan quota cho tài khoản Main hoặc Sandbox (hàm thuần để dễ kiểm thử).
#[allow(clippy::too_many_arguments)]
fn build_overview_item(
    provider: &str,
    account_id: Option<&str>,
    account_label: &str,
    account: String,
    plan: String,
    logged_in: bool,
    enabled: bool,
    report: QuotaReport,
) -> CliQuotaOverviewItem {
    let trimmed_id = account_id.map(str::trim).filter(|s| !s.is_empty());
    let (id, environment, norm_account_id, norm_label) = match trimmed_id {
        None => (
            format!("{provider}:main"),
            "Main".to_string(),
            String::new(),
            String::new(),
        ),
        Some(sb_id) => (
            format!("{provider}:{sb_id}"),
            "Sandbox".to_string(),
            sb_id.to_string(),
            account_label.to_string(),
        ),
    };
    CliQuotaOverviewItem {
        id,
        provider: provider.to_string(),
        cli_name: cli_display_name(provider).to_string(),
        environment,
        account_id: norm_account_id,
        account_label: norm_label,
        account,
        plan,
        logged_in,
        enabled,
        groups: report.groups,
        error: report.error,
        verification_url: report.verification_url,
    }
}

/// Dựng phần tử tổng quan cho Antigravity (`Main` hoặc `Sandbox`), ưu tiên `row_email`/`row_plan` và fallback sang snapshot.
fn build_agy_overview_item(
    account_id: Option<&str>,
    account_label: &str,
    row_email: &str,
    row_plan: &str,
    snapshot: Option<&AccountSnapshot>,
    enabled: bool,
    report: QuotaReport,
) -> CliQuotaOverviewItem {
    let email = if !row_email.trim().is_empty() {
        row_email.to_string()
    } else {
        snapshot.map(|s| s.email.clone()).unwrap_or_default()
    };
    let plan = if !row_plan.trim().is_empty() {
        row_plan.to_string()
    } else {
        snapshot.map(|s| s.plan.clone()).unwrap_or_default()
    };
    let logged_in = !email.trim().is_empty() || !report.groups.is_empty();
    build_overview_item(
        "agy",
        account_id,
        account_label,
        email,
        plan,
        logged_in,
        enabled,
        report,
    )
}

#[derive(Deserialize)]
struct StoredClaudeAuth {
    #[serde(default)]
    logged_in: bool,
    #[serde(default)]
    email: String,
    #[serde(default)]
    subscription_type: String,
}

/// Đọc trạng thái đăng nhập Claude Code từ RAM (`claude_auth::current*`), fallback đọc cache DB khi vẫn đang `idle` (không chạy CLI).
fn claude_auth_snapshot(account_id: Option<&str>) -> (String, String, bool) {
    let cur = match account_id {
        None => crate::claude_auth::current(),
        Some(id) => crate::claude_auth::current_for(Some(id)),
    };
    if cur.event.phase != "idle"
        || cur.event.logged_in
        || !cur.event.email.trim().is_empty()
        || !cur.event.subscription_type.trim().is_empty()
    {
        return (
            cur.event.email,
            cur.event.subscription_type,
            cur.event.logged_in,
        );
    }
    let db_key = match account_id {
        None => "claude_auth_status".to_string(),
        Some(id) => format!("claude_auth_status@{id}"),
    };
    if let Some(stored) = store::get_app_setting(&db_key)
        .and_then(|raw| serde_json::from_str::<StoredClaudeAuth>(&raw).ok())
    {
        return (stored.email, stored.subscription_type, stored.logged_in);
    }
    (
        cur.event.email,
        cur.event.subscription_type,
        cur.event.logged_in,
    )
}

/// Thu thập tổng quan quota (5h và tuần nếu có) của tất cả CLI và tài khoản (Main + Sandbox).
/// Chỉ đọc từ DB/RAM, không chạy subprocess CLI. Gọi bên trong `tokio::task::spawn_blocking`.
pub fn build_quota_overview() -> QuotaOverviewResponse {
    let mut items = Vec::new();

    // 1. Antigravity (Main + Sandboxes)
    let agy_main_snap = agy_account::snapshot();
    let agy_main_report = scanner::agy_quota_report(false);
    items.push(build_agy_overview_item(
        None,
        "",
        "",
        "",
        agy_main_snap.as_ref(),
        true,
        agy_main_report,
    ));
    for row in store::list_agy_sandbox_accounts().unwrap_or_default() {
        let snap = if row.email.trim().is_empty() || row.plan.trim().is_empty() {
            agy_account::snapshot_for(&AccountKey::Sandbox(row.id.clone()))
        } else {
            None
        };
        let report = scanner::agy_quota_report_for_account(Some(&row.id), false);
        items.push(build_agy_overview_item(
            Some(&row.id),
            &row.label,
            &row.email,
            &row.plan,
            snap.as_ref(),
            row.enabled,
            report,
        ));
    }

    // 2. Claude Code (Main + Sandboxes)
    let (claude_email, claude_plan, claude_logged_in) = claude_auth_snapshot(None);
    let claude_main_report = scanner::claude_quota_report();
    items.push(build_overview_item(
        "claude",
        None,
        "",
        claude_email,
        claude_plan,
        claude_logged_in,
        true,
        claude_main_report,
    ));
    for row in store::list_cli_sandbox_accounts("claude-cli").unwrap_or_default() {
        let (email, plan, logged_in) = claude_auth_snapshot(Some(&row.id));
        let report = scanner::claude_quota_report_for(Some(&row.id));
        items.push(build_overview_item(
            "claude",
            Some(&row.id),
            &row.label,
            email,
            plan,
            logged_in,
            true,
            report,
        ));
    }

    // 3. Codex (Main + Sandboxes)
    let codex_main_auth = crate::codex_auth::current();
    let codex_main_report = scanner::codex_quota_cached();
    items.push(build_overview_item(
        "codex",
        None,
        "",
        codex_main_auth.email,
        codex_main_auth.plan_type,
        codex_main_auth.logged_in,
        true,
        codex_main_report,
    ));
    for row in store::list_cli_sandbox_accounts("codex").unwrap_or_default() {
        let auth = crate::codex_auth::current_for(Some(&row.id));
        let report = scanner::codex_quota_cached_for(Some(&row.id));
        items.push(build_overview_item(
            "codex",
            Some(&row.id),
            &row.label,
            auth.email,
            auth.plan_type,
            auth.logged_in,
            true,
            report,
        ));
    }

    QuotaOverviewResponse { items }
}

/// Tổng quan quota mọi CLI và tài khoản (Main + Sandbox): `GET /api/quota/overview[?refresh=true]`.
/// Đọc nhanh từ DB/RAM trong `spawn_blocking`, không chạy subprocess CLI.
pub async fn handle_quota_overview(Query(q): Query<QuotaOverviewQuery>) -> impl IntoResponse {
    let refresh = q.refresh == Some(true);
    let response = tokio::task::spawn_blocking(move || {
        if refresh {
            scanner::invalidate_quota_cache();
            for row in store::list_agy_sandbox_accounts().unwrap_or_default() {
                scanner::clear_antigravity_quota_cache_for(&AccountKey::Sandbox(row.id));
            }
        }
        build_quota_overview()
    })
    .await
    .unwrap_or(QuotaOverviewResponse { items: Vec::new() });
    Json(response)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::ModelQuotaBucket;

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

    fn sample_group_5h_and_weekly(name: &str) -> ModelQuotaGroup {
        ModelQuotaGroup {
            display_name: name.to_string(),
            description: "Hạn mức mẫu".to_string(),
            buckets: vec![
                ModelQuotaBucket {
                    bucket_id: "five_hour".to_string(),
                    display_name: "Phiên 5 giờ".to_string(),
                    description: "Đã dùng 20%".to_string(),
                    window: "5h".to_string(),
                    remaining_fraction: 0.8,
                    remaining_percent: 80.0,
                    reset_time: "2026-12-31T05:00:00Z".to_string(),
                },
                ModelQuotaBucket {
                    bucket_id: "seven_day".to_string(),
                    display_name: "Tuần".to_string(),
                    description: "Đã dùng 45%".to_string(),
                    window: "weekly".to_string(),
                    remaining_fraction: 0.55,
                    remaining_percent: 55.0,
                    reset_time: "2027-01-05T00:00:00Z".to_string(),
                },
            ],
        }
    }

    #[test]
    fn quota_overview_query_deserializes_refresh_option() {
        let empty: QuotaOverviewQuery = serde_json::from_value(serde_json::json!({})).unwrap();
        assert_eq!(empty.refresh, None);

        let yes: QuotaOverviewQuery =
            serde_json::from_value(serde_json::json!({ "refresh": true })).unwrap();
        assert_eq!(yes.refresh, Some(true));

        let no: QuotaOverviewQuery =
            serde_json::from_value(serde_json::json!({ "refresh": false })).unwrap();
        assert_eq!(no.refresh, Some(false));
    }

    #[test]
    fn quota_overview_response_serializes_camel_case_and_preserves_groups_and_verification_url() {
        let resp = QuotaOverviewResponse {
            items: vec![
                build_overview_item(
                    "claude",
                    None,
                    "",
                    "dev@example.com".to_string(),
                    "pro".to_string(),
                    true,
                    true,
                    QuotaReport {
                        provider: "claude".to_string(),
                        groups: vec![sample_group_5h_and_weekly("Claude Code (pro)")],
                        error: String::new(),
                        verification_url: String::new(),
                    },
                ),
                build_overview_item(
                    "agy",
                    Some("sb-0123456789ab"),
                    "Tài khoản phụ",
                    "alt@example.com".to_string(),
                    "Pro".to_string(),
                    true,
                    false,
                    QuotaReport {
                        provider: "agy".to_string(),
                        groups: Vec::new(),
                        error: "Cần xác minh tài khoản".to_string(),
                        verification_url: "https://accounts.google.com/verify".to_string(),
                    },
                ),
            ],
        };

        let val = serde_json::to_value(&resp).unwrap();
        let items = val["items"].as_array().unwrap();
        assert_eq!(items.len(), 2);

        let main = &items[0];
        assert_eq!(main["id"], "claude:main");
        assert_eq!(main["provider"], "claude");
        assert_eq!(main["cliName"], "Claude Code");
        assert_eq!(main["environment"], "Main");
        assert_eq!(main["accountId"], "");
        assert_eq!(main["accountLabel"], "");
        assert_eq!(main["account"], "dev@example.com");
        assert_eq!(main["plan"], "pro");
        assert_eq!(main["loggedIn"], true);
        assert_eq!(main["enabled"], true);
        assert_eq!(main["error"], "");
        assert_eq!(main["verificationUrl"], "");
        assert_eq!(main["groups"][0]["buckets"].as_array().unwrap().len(), 2);
        assert_eq!(main["groups"][0]["buckets"][0]["window"], "5h");
        assert_eq!(main["groups"][0]["buckets"][1]["window"], "weekly");
        assert!(main.get("cli_name").is_none());
        assert!(main.get("account_id").is_none());
        assert!(main.get("logged_in").is_none());
        assert!(main.get("verification_url").is_none());

        let sb = &items[1];
        assert_eq!(sb["id"], "agy:sb-0123456789ab");
        assert_eq!(sb["provider"], "agy");
        assert_eq!(sb["cliName"], "Antigravity");
        assert_eq!(sb["environment"], "Sandbox");
        assert_eq!(sb["accountId"], "sb-0123456789ab");
        assert_eq!(sb["accountLabel"], "Tài khoản phụ");
        assert_eq!(sb["account"], "alt@example.com");
        assert_eq!(sb["plan"], "Pro");
        assert_eq!(sb["loggedIn"], true);
        assert_eq!(sb["enabled"], false);
        assert_eq!(sb["error"], "Cần xác minh tài khoản");
        assert_eq!(sb["verificationUrl"], "https://accounts.google.com/verify");

        // Roundtrip Deserialize
        let parsed: QuotaOverviewResponse = serde_json::from_value(val).unwrap();
        assert_eq!(parsed.items.len(), 2);
        assert_eq!(parsed.items[0].groups[0].buckets[0].window, "5h");
        assert_eq!(parsed.items[0].groups[0].buckets[1].window, "weekly");
        assert_eq!(
            parsed.items[1].verification_url,
            "https://accounts.google.com/verify"
        );
    }

    #[test]
    fn build_overview_item_handles_codex_main_and_sandbox() {
        let main = build_overview_item(
            "codex",
            Some("   "),
            "ignored-on-main",
            "user@openai.test".to_string(),
            "plus".to_string(),
            true,
            true,
            QuotaReport {
                provider: "codex".to_string(),
                groups: vec![sample_group_5h_and_weekly("Codex (plus)")],
                error: String::new(),
                verification_url: String::new(),
            },
        );
        assert_eq!(main.id, "codex:main");
        assert_eq!(main.cli_name, "Codex");
        assert_eq!(main.environment, "Main");
        assert_eq!(main.account_id, "");
        assert_eq!(main.account_label, "");
        assert_eq!(main.groups[0].buckets.len(), 2);

        let sb = build_overview_item(
            "codex",
            Some("sb-abcdef012345"),
            "Codex Công ty",
            String::new(),
            String::new(),
            false,
            true,
            QuotaReport {
                provider: "codex".to_string(),
                groups: Vec::new(),
                error: "Chưa có dữ liệu hạn mức Codex".to_string(),
                verification_url: String::new(),
            },
        );
        assert_eq!(sb.id, "codex:sb-abcdef012345");
        assert_eq!(sb.cli_name, "Codex");
        assert_eq!(sb.environment, "Sandbox");
        assert_eq!(sb.account_id, "sb-abcdef012345");
        assert_eq!(sb.account_label, "Codex Công ty");
        assert!(!sb.logged_in);
        assert!(sb.enabled);
        assert_eq!(sb.error, "Chưa có dữ liệu hạn mức Codex");
    }

    #[test]
    fn build_agy_overview_item_uses_row_or_snapshot_and_infers_logged_in() {
        let snap = AccountSnapshot {
            email: "snap@example.com".to_string(),
            plan: "Ultra".to_string(),
            quota: Vec::new(),
        };

        // Sandbox có sẵn email/plan trong row → giữ nguyên row
        let from_row = build_agy_overview_item(
            Some("sb-111111111111"),
            "Work",
            "row@example.com",
            "Pro",
            Some(&snap),
            true,
            QuotaReport {
                provider: "agy".to_string(),
                groups: vec![sample_group_5h_and_weekly("Gemini (Pro)")],
                error: String::new(),
                verification_url: String::new(),
            },
        );
        assert_eq!(from_row.id, "agy:sb-111111111111");
        assert_eq!(from_row.environment, "Sandbox");
        assert_eq!(from_row.account, "row@example.com");
        assert_eq!(from_row.plan, "Pro");
        assert!(from_row.logged_in);
        assert!(from_row.enabled);

        // Sandbox thiếu email/plan trong row → fallback snapshot
        let from_snap = build_agy_overview_item(
            Some("sb-222222222222"),
            "Personal",
            "   ",
            "",
            Some(&snap),
            false,
            QuotaReport {
                provider: "agy".to_string(),
                groups: Vec::new(),
                error: "Cần xác minh".to_string(),
                verification_url: "https://example.com/verify".to_string(),
            },
        );
        assert_eq!(from_snap.account, "snap@example.com");
        assert_eq!(from_snap.plan, "Ultra");
        assert!(from_snap.logged_in);
        assert!(!from_snap.enabled);
        assert_eq!(from_snap.verification_url, "https://example.com/verify");

        // Không có email nhưng có groups → vẫn tính là logged_in
        let groups_only = build_agy_overview_item(
            None,
            "",
            "",
            "",
            None,
            true,
            QuotaReport {
                provider: "agy".to_string(),
                groups: vec![sample_group_5h_and_weekly("Gemini")],
                error: String::new(),
                verification_url: String::new(),
            },
        );
        assert_eq!(groups_only.id, "agy:main");
        assert_eq!(groups_only.environment, "Main");
        assert!(groups_only.account.is_empty());
        assert!(groups_only.logged_in);

        // Không có email và không có groups → logged_in = false
        let logged_out = build_agy_overview_item(
            None,
            "",
            "",
            "",
            None,
            true,
            QuotaReport {
                provider: "agy".to_string(),
                groups: Vec::new(),
                error: "Chưa có quota agy".to_string(),
                verification_url: String::new(),
            },
        );
        assert!(!logged_out.logged_in);
        assert_eq!(logged_out.error, "Chưa có quota agy");
    }
}
