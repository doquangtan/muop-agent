use super::*;
use crate::agy_account::AccountKey;

/// Kết quả lấy quota Antigravity gần nhất theo từng tài khoản, kèm thời gian giữ.
/// Từ hub: 10 giây. Lỗi: 10 giây.
pub(super) struct QuotaCache {
    pub(super) at: Instant,
    pub(super) ttl: Duration,
    pub(super) result: Result<Vec<ModelQuotaGroup>, String>,
}

/// Cache quota Antigravity cho tài khoản Main (giữ tên `QUOTA_CACHE` để `scanner::watch::invalidate_quota_cache`
/// tiếp tục xóa hạn cache Main).
pub(super) static QUOTA_CACHE: OnceLock<Mutex<QuotaCache>> = OnceLock::new();
/// Cache quota Antigravity riêng cho từng tài khoản sandbox theo `account_id`.
static SANDBOX_QUOTA_CACHES: OnceLock<Mutex<HashMap<String, QuotaCache>>> = OnceLock::new();

/// Giữ kết quả từ hub và kết quả lỗi
const SHORT_TTL: Duration = Duration::from_secs(10);

fn sandbox_quota_caches() -> &'static Mutex<HashMap<String, QuotaCache>> {
    SANDBOX_QUOTA_CACHES.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Mục cache đã hết hạn (lần hỏi kế tiếp sẽ tính lại)
fn expired_entry() -> QuotaCache {
    QuotaCache {
        at: Instant::now() - Duration::from_secs(3600),
        ttl: Duration::ZERO,
        result: Ok(Vec::new()),
    }
}

/// Quota của mọi provider (tài khoản Main cho agy). `allow_host` = true cho phép hỏi hub ngay khi DB trống.
/// Socket `quotas:update` và watcher định kỳ dùng `false` để không bao giờ mở hub khi đang đọc.
pub fn quota_snapshot(allow_host: bool) -> QuotaSnapshot {
    QuotaSnapshot {
        agy: agy_quota_report(allow_host),
        claude: claude_quota_report(),
    }
}

/// Quota Antigravity tài khoản Main (`GET /api/quota/agy` không có `accountId`)
pub fn agy_quota_report(allow_host: bool) -> QuotaReport {
    agy_quota_report_for(&AccountKey::Main, allow_host)
}

/// Quota Antigravity của một tài khoản cụ thể (`Main` hoặc `Sandbox`).
pub fn agy_quota_report_for(account: &AccountKey, allow_host: bool) -> QuotaReport {
    agy_report_from_for(
        account,
        fetch_antigravity_model_quotas_for(account, allow_host),
    )
}

/// Quota Antigravity theo tham số `accountId` (`GET /api/quota/agy?accountId=<id>`).
/// `None`, chuỗi rỗng hoặc `"main"` trả về tài khoản Main; mã sandbox không hợp lệ trả báo cáo lỗi.
pub fn agy_quota_report_for_account(account_id: Option<&str>, allow_host: bool) -> QuotaReport {
    match AccountKey::from_account_id(account_id) {
        Ok(key) => agy_quota_report_for(&key, allow_host),
        Err(error) => QuotaReport {
            provider: "agy".to_string(),
            groups: Vec::new(),
            error,
            verification_url: String::new(),
        },
    }
}

/// Báo cáo quota của một tài khoản sandbox (dùng cho Claude/Codex tương tự `SandboxQuota` của agy
/// trong `delegation::quota_guard::ProviderReports`).
#[allow(dead_code)]
#[derive(Debug, Clone)]
pub struct CliSandboxQuotaReport {
    pub account_id: String,
    pub label: String,
    pub report: QuotaReport,
}

/// Quota Claude Code CLI tài khoản Main (`GET /api/quota/claude` không có `accountId`)
pub fn claude_quota_report() -> QuotaReport {
    claude_report_from(crate::claude::code::fetch_limit_group())
}

/// Quota Claude Code CLI theo tham số `accountId` (`GET /api/quota/claude?accountId=<id>`).
/// `None`, chuỗi rỗng hoặc `"main"` trả về Main; mã sandbox không hợp lệ trả báo cáo lỗi.
pub fn claude_quota_report_for(account_id: Option<&str>) -> QuotaReport {
    let Some(id) = crate::claude_auth::normalize_account_id(account_id) else {
        return claude_quota_report();
    };
    if let Err(error) = crate::cli_sandbox::validate_id(&id) {
        return QuotaReport {
            provider: "claude".to_string(),
            groups: Vec::new(),
            error,
            verification_url: String::new(),
        };
    }
    claude_report_from(crate::claude::code::fetch_limit_group_for(Some(&id)))
}

/// Quota của mọi tài khoản Claude sandbox đang đăng nhập (chỉ đọc state đã lưu, không chạy CLI).
/// Phục vụ tích hợp vào `delegation::quota_guard::ProviderReports`.
#[allow(dead_code)]
pub fn claude_sandbox_quota_reports() -> Vec<CliSandboxQuotaReport> {
    let Ok(rows) = crate::infra::store::list_cli_sandbox_accounts(
        crate::cli_sandbox::CliKind::Claude.provider_key(),
    ) else {
        return Vec::new();
    };
    rows.into_iter()
        .filter_map(|row| {
            let report = claude_quota_report_for(Some(&row.id));
            if report.groups.is_empty() {
                return None;
            }
            Some(CliSandboxQuotaReport {
                account_id: row.id,
                label: row.label,
                report,
            })
        })
        .collect()
}

/// Dựng báo cáo agy cho tài khoản Main từ kết quả lấy quota.
#[cfg(test)]
pub(super) fn agy_report_from(result: Result<Vec<ModelQuotaGroup>, String>) -> QuotaReport {
    agy_report_from_for(&AccountKey::Main, result)
}

/// Dựng báo cáo agy cho đúng `account`: nhóm rỗng cũng là lỗi (không có dữ liệu để hiển thị).
/// Nếu tài khoản đang bị Google yêu cầu xác minh (`VALIDATION_REQUIRED`), gắn luôn `verification_url`.
pub(super) fn agy_report_from_for(
    account: &AccountKey,
    result: Result<Vec<ModelQuotaGroup>, String>,
) -> QuotaReport {
    let verif = crate::agy_account::verification_required_for(account);
    let (groups, mut error) = match result {
        Ok(groups) if !groups.is_empty() => (groups, String::new()),
        Ok(_) => (Vec::new(), "Chưa có quota agy nào".to_string()),
        Err(msg) => (Vec::new(), msg),
    };
    let verification_url = if groups.is_empty() {
        if let Some(v) = verif {
            error = v.display_message();
            v.url
        } else {
            String::new()
        }
    } else {
        String::new()
    };
    QuotaReport {
        provider: "agy".to_string(),
        groups,
        error,
        verification_url,
    }
}

/// Dựng báo cáo Claude từ nhóm limit (`None` là chưa đăng nhập Claude Code CLI).
/// Nhóm không có cửa sổ nào thì `description` của nhóm là lý do không có dữ liệu.
pub(super) fn claude_report_from(group: Option<ModelQuotaGroup>) -> QuotaReport {
    let (groups, error) = match group {
        None => (Vec::new(), "Chưa đăng nhập Claude Code CLI".to_string()),
        Some(g) if g.buckets.is_empty() => (Vec::new(), g.description),
        Some(g) => (vec![g], String::new()),
    };
    QuotaReport {
        provider: "claude".to_string(),
        groups,
        error,
        verification_url: String::new(),
    }
}

/// Khóa `app_settings` lưu dữ liệu Codex Main gần nhất (JSON dạng `{rateLimits: ...}` như `account/rateLimits/read`).
/// Tài khoản sandbox dùng khóa `codex_quota_state@<id>`.
/// Lưu dữ liệu thô, không lưu báo cáo đã dựng: việc cửa sổ đã reset được tính lúc đọc, không lúc ghi.
const CODEX_QUOTA_KEY: &str = "codex_quota_state";

/// Bản RAM của dữ liệu thô Codex Main. `None` = chưa có (hoặc đã xóa khi đăng xuất); khi trống thì đọc lại DB.
static CODEX_QUOTA: Mutex<Option<Value>> = Mutex::new(None);
/// Bản RAM dữ liệu thô Codex riêng cho từng tài khoản sandbox theo `account_id`.
static CODEX_SANDBOX_QUOTAS: OnceLock<Mutex<HashMap<String, Option<Value>>>> = OnceLock::new();

fn codex_sandbox_quotas() -> &'static Mutex<HashMap<String, Option<Value>>> {
    CODEX_SANDBOX_QUOTAS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn codex_account_id(account: Option<&str>) -> Option<String> {
    crate::codex_auth::normalize_account_id(account)
}

/// Khóa `app_settings` cho quota Codex: Main giữ khóa cũ `"codex_quota_state"`, sandbox là `"codex_quota_state@<id>"`.
pub(crate) fn codex_quota_key(account: Option<&str>) -> String {
    match codex_account_id(account) {
        None => CODEX_QUOTA_KEY.to_string(),
        Some(id) => format!("{CODEX_QUOTA_KEY}@{id}"),
    }
}

fn codex_quota_slot() -> std::sync::MutexGuard<'static, Option<Value>> {
    CODEX_QUOTA.lock().unwrap_or_else(|e| e.into_inner())
}

fn load_codex_raw_from_db(key: &str) -> Option<Value> {
    crate::infra::store::get_app_setting(key)
        .filter(|raw| !raw.is_empty())
        .and_then(|raw| serde_json::from_str(&raw).ok())
}

/// Dữ liệu Codex hiện có của đúng tài khoản: RAM trước, rồi DB (sau khi khởi động lại server RAM trống).
fn codex_raw_for(account: Option<&str>) -> Option<Value> {
    match codex_account_id(account) {
        None => {
            let mut slot = codex_quota_slot();
            if slot.is_none() {
                *slot = load_codex_raw_from_db(CODEX_QUOTA_KEY);
            }
            slot.clone()
        }
        Some(id) => {
            let mut map = codex_sandbox_quotas()
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            let entry = map
                .entry(id.clone())
                .or_insert_with(|| load_codex_raw_from_db(&codex_quota_key(Some(&id))));
            entry.clone()
        }
    }
}

/// Ghi dữ liệu Codex của đúng tài khoản vào RAM và DB. `None` xóa cả hai (đăng xuất / quên tài khoản).
fn store_codex_raw_for(account: Option<&str>, raw: Option<Value>) {
    let norm = codex_account_id(account);
    let text = raw
        .as_ref()
        .and_then(|v| serde_json::to_string(v).ok())
        .unwrap_or_default();
    let db_key = codex_quota_key(norm.as_deref());
    match norm {
        None => {
            *codex_quota_slot() = raw;
        }
        Some(id) => {
            let mut map = codex_sandbox_quotas()
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if raw.is_some() {
                map.insert(id, raw);
            } else {
                map.remove(&id);
            }
        }
    }
    crate::infra::store::set_app_setting(&db_key, &text);
}

/// Báo cáo Codex khi không lấy được dữ liệu: nhóm rỗng và lý do trong `error`
fn codex_error_report(error: impl Into<String>) -> QuotaReport {
    QuotaReport {
        provider: "codex".to_string(),
        groups: Vec::new(),
        error: error.into(),
        verification_url: String::new(),
    }
}

/// Dựng báo cáo Codex từ đối tượng có trường `rateLimits` (`RateLimitSnapshot`): kết quả
/// `account/rateLimits/read` hoặc params của `account/rateLimits/updated`.
/// Cửa sổ `windowDurationMins` ≤ 6 giờ là phiên 5 giờ, ≥ 7 ngày là tuần; không có thì theo vị trí primary/secondary.
pub fn codex_report_from_rate_limits(v: &serde_json::Value) -> QuotaReport {
    let snap = &v["rateLimits"];
    let now = chrono::Utc::now().timestamp();
    let buckets: Vec<ModelQuotaBucket> = [
        ("primary", &snap["primary"]),
        ("secondary", &snap["secondary"]),
    ]
    .into_iter()
    .filter_map(|(slot, window)| codex_bucket(slot, window, now))
    .collect();
    if buckets.is_empty() {
        return codex_error_report("Chưa có dữ liệu hạn mức Codex");
    }
    let plan = snap["planType"].as_str().unwrap_or_default();
    let display_name = if plan.is_empty() {
        "Codex".to_string()
    } else {
        format!("Codex ({plan})")
    };
    QuotaReport {
        provider: "codex".to_string(),
        groups: vec![ModelQuotaGroup {
            display_name,
            description: "Hạn mức tài khoản Codex (ChatGPT)".to_string(),
            buckets,
        }],
        error: String::new(),
        verification_url: String::new(),
    }
}

/// Một cửa sổ `RateLimitWindow` thành bucket. `id` theo quy ước của bot/Claude: `five_hour`, `seven_day`.
fn codex_bucket(slot: &str, window: &serde_json::Value, now: i64) -> Option<ModelQuotaBucket> {
    let used_raw = window["usedPercent"].as_f64()?;
    let (bucket_id, display_name, window_key): (String, String, &str) =
        match window["windowDurationMins"].as_i64() {
            Some(m) if m <= 360 => ("five_hour".into(), "Phiên 5 giờ".into(), "5h"),
            Some(m) if m >= 10_000 => ("seven_day".into(), "Tuần".into(), "weekly"),
            Some(m) => (format!("window_{m}"), format!("Hạn mức {m} phút"), "other"),
            None if slot == "secondary" => ("seven_day".into(), "Tuần".into(), "weekly"),
            None => ("five_hour".into(), "Phiên 5 giờ".into(), "5h"),
        };
    // Cửa sổ đã reset (thời điểm reset đã qua) coi như chưa dùng, giống Claude
    let reset_secs = window["resetsAt"].as_i64();
    let expired = reset_secs.is_some_and(|t| t <= now);
    let used = if expired {
        0.0
    } else {
        used_raw.clamp(0.0, 100.0)
    };
    let remaining = 100.0 - used;
    let reset_time = match (expired, reset_secs) {
        (false, Some(t)) => chrono::DateTime::from_timestamp(t, 0)
            .map(|d| d.to_rfc3339())
            .unwrap_or_default(),
        _ => String::new(),
    };
    Some(ModelQuotaBucket {
        bucket_id,
        display_name,
        description: format!("Đã dùng {used:.0}%"),
        window: window_key.to_string(),
        remaining_fraction: remaining / 100.0,
        remaining_percent: remaining,
        reset_time,
    })
}

/// Báo cáo Codex tài khoản Main từ dữ liệu đã lưu (`GET /api/quota/codex`, socket, bot, retry).
/// Chỉ đọc, không gọi app-server.
pub fn codex_quota_cached() -> QuotaReport {
    codex_quota_cached_for(None)
}

/// Báo cáo Codex theo `accountId` (`None`, rỗng hoặc `"main"` = Main; `Some(id)` = sandbox).
/// Chỉ đọc dữ liệu đã lưu, không gọi app-server.
pub fn codex_quota_cached_for(account_id: Option<&str>) -> QuotaReport {
    let norm = codex_account_id(account_id);
    if let Some(ref id) = norm {
        if let Err(error) = crate::cli_sandbox::validate_id(id) {
            return codex_error_report(error);
        }
    }
    match codex_raw_for(norm.as_deref()) {
        Some(raw) => codex_report_from_rate_limits(&raw),
        None => codex_error_report("Chưa có dữ liệu hạn mức Codex"),
    }
}

/// Quota của mọi tài khoản Codex sandbox đã có dữ liệu hạn mức (chỉ đọc DB/RAM, không gọi app-server).
/// Phục vụ tích hợp vào `delegation::quota_guard::ProviderReports`.
#[allow(dead_code)]
pub fn codex_sandbox_quota_reports() -> Vec<CliSandboxQuotaReport> {
    let Ok(rows) = crate::infra::store::list_cli_sandbox_accounts(
        crate::cli_sandbox::CliKind::Codex.provider_key(),
    ) else {
        return Vec::new();
    };
    rows.into_iter()
        .filter_map(|row| {
            let report = codex_quota_cached_for(Some(&row.id));
            if report.groups.is_empty() {
                return None;
            }
            Some(CliSandboxQuotaReport {
                account_id: row.id,
                label: row.label,
                report,
            })
        })
        .collect()
}

/// Lấy hạn mức Codex Main từ app-server rồi ghi DB. Chỉ `scanner::quota_refresh` gọi.
pub async fn refresh_codex_quota() -> Result<(), String> {
    refresh_codex_quota_for(None).await
}

/// Lấy hạn mức Codex của đúng tài khoản qua `account/rateLimits/read` của client tài khoản đó rồi ghi DB.
/// Lỗi thì giữ dữ liệu đã lưu và trả lỗi; không xóa số cũ.
pub async fn refresh_codex_quota_for(account_id: Option<&str>) -> Result<(), String> {
    let norm = codex_account_id(account_id);
    if let Some(ref id) = norm {
        crate::cli_sandbox::validate_id(id)?;
    }
    let raw = crate::codex::client_for(norm.as_deref())
        .rate_limits_read()
        .await
        .map_err(|e| format!("Không lấy được hạn mức Codex: {e}"))?;
    store_codex_raw_for(norm.as_deref(), Some(raw));
    Ok(())
}

/// Ghi dữ liệu Codex Main từ notification `account/rateLimits/updated` (params có `rateLimits`) và lưu DB
pub fn set_codex_quota_from_notification(params: &serde_json::Value) {
    set_codex_quota_from_notification_for(None, params);
}

/// Ghi dữ liệu Codex của đúng tài khoản từ notification `account/rateLimits/updated` và lưu DB.
#[allow(dead_code)]
pub fn set_codex_quota_from_notification_for(account_id: Option<&str>, params: &serde_json::Value) {
    store_codex_raw_for(account_id, Some(params.clone()));
}

/// Xóa dữ liệu Codex Main (khi đăng xuất), cả RAM lẫn DB
pub fn clear_codex_quota() {
    clear_codex_quota_for(None);
}

/// Xóa dữ liệu Codex của đúng tài khoản (khi đăng xuất hoặc xóa tài khoản sandbox), cả RAM lẫn DB.
pub fn clear_codex_quota_for(account_id: Option<&str>) {
    store_codex_raw_for(account_id, None);
}

/// Xóa dữ liệu Codex của tài khoản sandbox (no-op nếu truyền `""` hoặc `"main"`).
#[allow(dead_code)]
pub fn forget_codex_quota(id: &str) {
    let Some(id) = codex_account_id(Some(id)) else {
        return;
    };
    store_codex_raw_for(Some(&id), None);
}

/// Đặt dữ liệu Codex chỉ trong RAM (test, không đụng DB thật)
#[cfg(test)]
pub(crate) fn apply_codex_raw_in_memory(raw: Value) {
    *codex_quota_slot() = Some(raw);
}

/// Đặt dữ liệu Codex theo tài khoản chỉ trong RAM (test, không đụng DB thật)
#[cfg(test)]
pub(crate) fn apply_codex_raw_in_memory_for(account_id: Option<&str>, raw: Value) {
    match codex_account_id(account_id) {
        None => apply_codex_raw_in_memory(raw),
        Some(id) => {
            codex_sandbox_quotas()
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert(id, Some(raw));
        }
    }
}

/// Xóa dữ liệu Codex chỉ trong RAM (test, không đụng DB thật)
#[cfg(test)]
pub(crate) fn forget_codex_raw_in_memory() {
    *codex_quota_slot() = None;
}

/// Xóa dữ liệu Codex theo tài khoản chỉ trong RAM (test, không đụng DB thật)
#[cfg(test)]
pub(crate) fn forget_codex_raw_in_memory_for(account_id: Option<&str>) {
    match codex_account_id(account_id) {
        None => forget_codex_raw_in_memory(),
        Some(id) => {
            codex_sandbox_quotas()
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&id);
        }
    }
}

/// Payload `quotas:update` cho một tài khoản sandbox (luôn mang `accountId` và `provider`).
pub fn sandbox_quota_update_payload(
    provider: &str,
    account_id: &str,
    report: &QuotaReport,
) -> serde_json::Value {
    let mut payload = serde_json::json!({
        "accountId": account_id,
        "provider": provider,
    });
    payload[provider] = serde_json::to_value(report).unwrap_or_default();
    payload
}

/// Quota mọi provider dạng JSON cho `quotas:update`: `agy` và `claude` như `QuotaSnapshot`, thêm `codex` từ cache
pub fn quota_payload() -> serde_json::Value {
    let mut payload =
        serde_json::to_value(quota_snapshot(false)).unwrap_or_else(|_| serde_json::json!({}));
    payload["codex"] = serde_json::to_value(codex_quota_cached()).unwrap_or_default();
    payload
}

#[cfg(test)]
mod codex_quota_tests {
    use super::*;
    use serde_json::json;

    /// 4102444800 = 2100-01-01T00:00:00Z (reset còn xa, luôn chưa qua)
    const FUTURE_RESET: i64 = 4_102_444_800;

    #[test]
    fn maps_primary_and_secondary_to_five_hour_and_week() {
        let v = json!({"rateLimits": {
            "planType": "plus",
            "primary": {"usedPercent": 25, "windowDurationMins": 300, "resetsAt": FUTURE_RESET},
            "secondary": {"usedPercent": 60, "windowDurationMins": 10080, "resetsAt": FUTURE_RESET}
        }});
        let r = codex_report_from_rate_limits(&v);
        assert!(r.error.is_empty());
        assert_eq!(r.provider, "codex");
        let g = &r.groups[0];
        assert_eq!(g.display_name, "Codex (plus)");
        assert_eq!(g.buckets[0].bucket_id, "five_hour");
        assert_eq!(g.buckets[0].window, "5h");
        assert!((g.buckets[0].remaining_percent - 75.0).abs() < 1e-9);
        assert_eq!(g.buckets[1].bucket_id, "seven_day");
        assert_eq!(g.buckets[1].window, "weekly");
        assert!((g.buckets[1].remaining_fraction - 0.4).abs() < 1e-9);
        assert!(g.buckets[0].reset_time.starts_with("2100-"));
    }

    #[test]
    fn expired_window_counts_as_unused_without_reset() {
        let v = json!({"rateLimits": {
            "primary": {"usedPercent": 90, "windowDurationMins": 300, "resetsAt": 1000}
        }});
        let b = &codex_report_from_rate_limits(&v).groups[0].buckets[0];
        assert_eq!(b.remaining_percent, 100.0);
        assert!(b.reset_time.is_empty());
    }

    #[test]
    fn quota_payload_carries_codex_next_to_agy_and_claude() {
        apply_codex_raw_in_memory(json!({"rateLimits": {
            "primary": {"usedPercent": 5, "windowDurationMins": 300}
        }}));
        let v = quota_payload();
        assert_eq!(v["codex"]["provider"], "codex");
        assert_eq!(
            v["codex"]["groups"][0]["buckets"][0]["bucketId"],
            "five_hour"
        );
        assert!(v.get("agy").is_some() && v.get("claude").is_some());
        forget_codex_raw_in_memory();
    }

    #[test]
    fn null_snapshot_is_an_error_without_groups() {
        let r = codex_report_from_rate_limits(&json!({"rateLimits": null}));
        assert!(r.groups.is_empty());
        assert!(!r.error.is_empty());
    }

    #[test]
    fn missing_duration_falls_back_to_slot_position() {
        let v = json!({"rateLimits": {"secondary": {"usedPercent": 10}}});
        let r = codex_report_from_rate_limits(&v);
        assert_eq!(r.groups[0].buckets[0].bucket_id, "seven_day");
    }

    #[test]
    fn codex_quota_key_and_cache_isolate_main_and_sandboxes() {
        assert_eq!(codex_quota_key(None), "codex_quota_state");
        assert_eq!(codex_quota_key(Some("")), "codex_quota_state");
        assert_eq!(codex_quota_key(Some("main")), "codex_quota_state");
        assert_eq!(
            codex_quota_key(Some("sb-0123456789ab")),
            "codex_quota_state@sb-0123456789ab"
        );

        let sb_a = "sb-00000000aa01";
        let sb_b = "sb-00000000bb02";
        apply_codex_raw_in_memory_for(
            None,
            json!({"rateLimits": {"primary": {"usedPercent": 10, "windowDurationMins": 300, "resetsAt": FUTURE_RESET}}}),
        );
        apply_codex_raw_in_memory_for(
            Some(sb_a),
            json!({"rateLimits": {"primary": {"usedPercent": 40, "windowDurationMins": 300, "resetsAt": FUTURE_RESET}}}),
        );
        apply_codex_raw_in_memory_for(
            Some(sb_b),
            json!({"rateLimits": {"primary": {"usedPercent": 75, "windowDurationMins": 300, "resetsAt": FUTURE_RESET}}}),
        );

        let r_main = codex_quota_cached_for(None);
        let r_a = codex_quota_cached_for(Some(sb_a));
        let r_b = codex_quota_cached_for(Some(sb_b));
        assert!((r_main.groups[0].buckets[0].remaining_percent - 90.0).abs() < 1e-9);
        assert!((r_a.groups[0].buckets[0].remaining_percent - 60.0).abs() < 1e-9);
        assert!((r_b.groups[0].buckets[0].remaining_percent - 25.0).abs() < 1e-9);

        let payload = sandbox_quota_update_payload("codex", sb_a, &r_a);
        assert_eq!(payload["accountId"], sb_a);
        assert_eq!(payload["provider"], "codex");
        assert_eq!(payload["codex"]["provider"], "codex");

        // Xóa sb_a không ảnh hưởng Main và sb_b
        forget_codex_raw_in_memory_for(Some(sb_a));
        assert!(
            (codex_quota_cached_for(None).groups[0].buckets[0].remaining_percent - 90.0).abs()
                < 1e-9
        );
        assert!(
            (codex_quota_cached_for(Some(sb_b)).groups[0].buckets[0].remaining_percent - 25.0)
                .abs()
                < 1e-9
        );

        forget_codex_raw_in_memory_for(None);
        forget_codex_raw_in_memory_for(Some(sb_b));
    }

    #[test]
    fn claude_and_codex_quota_reject_malformed_sandbox_id() {
        let rc = claude_quota_report_for(Some("../bad"));
        assert_eq!(rc.provider, "claude");
        assert!(rc.groups.is_empty());
        assert!(!rc.error.is_empty());

        let rx = codex_quota_cached_for(Some("../bad"));
        assert_eq!(rx.provider, "codex");
        assert!(rx.groups.is_empty());
        assert!(!rx.error.is_empty());
    }
}

/// Xóa cache quota Antigravity của tài khoản Main (khi đăng xuất, hoặc đăng nhập xong)
pub fn clear_antigravity_quota_cache() {
    clear_antigravity_quota_cache_for(&AccountKey::Main);
}

/// Xóa cache quota Antigravity của một tài khoản cụ thể (`Main` hoặc `Sandbox`).
pub fn clear_antigravity_quota_cache_for(account: &AccountKey) {
    match account {
        AccountKey::Main => {
            if let Some(cache) = QUOTA_CACHE.get() {
                if let Ok(mut guard) = cache.lock() {
                    *guard = expired_entry();
                }
            }
        }
        AccountKey::Sandbox(id) => {
            if let Some(caches) = SANDBOX_QUOTA_CACHES.get() {
                if let Ok(mut guard) = caches.lock() {
                    guard.insert(id.clone(), expired_entry());
                }
            }
        }
    }
}

/// Tính quota agy cho đúng `account` và thời gian giữ kết quả. Quota lấy từ hub của tài khoản đó (`agy_account`),
/// lưu trong bảng `agy_account` theo cột `account_id`.
/// Chưa có trong DB thì khi `allow_host` hỏi hub ngay (hub được mở nếu chưa chạy), còn không thì báo lỗi.
fn compute_antigravity_for(
    account: &AccountKey,
    allow_host: bool,
) -> (Result<Vec<ModelQuotaGroup>, String>, Duration) {
    if let Some(verif) = crate::agy_account::verification_required_for(account) {
        return (Err(verif.display_message()), SHORT_TTL);
    }
    let mut snap = crate::agy_account::snapshot_for(account).filter(|s| !s.quota.is_empty());
    if snap.is_none() && allow_host {
        if let Err(e) = crate::agy_account::refresh_now_for(account) {
            return (Err(e), SHORT_TTL);
        }
        snap = crate::agy_account::snapshot_for(account).filter(|s| !s.quota.is_empty());
    }
    let Some(snap) = snap else {
        return (
            Err("Chưa có quota agy (đang chờ server lấy từ hub)".to_string()),
            SHORT_TTL,
        );
    };
    let mut groups = snap.quota;
    // Gắn gói của tài khoản vào tên nhóm, giống nhãn "(pro)" của Claude
    if !snap.plan.is_empty() {
        for g in &mut groups {
            g.display_name = format!("{} ({})", g.display_name, snap.plan);
        }
    }
    (Ok(groups), SHORT_TTL)
}

/// Quota Antigravity của một tài khoản, có cache riêng theo [`AccountKey`].
/// Chỉ dữ liệu thật: không dùng số cũ hay số mặc định.
pub(super) fn fetch_antigravity_model_quotas_for(
    account: &AccountKey,
    allow_host: bool,
) -> Result<Vec<ModelQuotaGroup>, String> {
    match account {
        AccountKey::Main => {
            let cache = QUOTA_CACHE.get_or_init(|| Mutex::new(expired_entry()));
            if let Ok(guard) = cache.lock() {
                let usable = guard.result.is_ok() || !allow_host;
                if guard.at.elapsed() < guard.ttl && usable {
                    return guard.result.clone();
                }
            }
            let (result, ttl) = compute_antigravity_for(account, allow_host);
            let Ok(mut guard) = cache.lock() else {
                return result;
            };
            // Lần hỏi không mở hub (watcher định kỳ) không ghi đè kết quả thành công còn hạn bằng lỗi
            if result.is_err()
                && !allow_host
                && guard.result.is_ok()
                && guard.at.elapsed() < guard.ttl
            {
                return guard.result.clone();
            }
            *guard = QuotaCache {
                at: Instant::now(),
                ttl,
                result: result.clone(),
            };
            result
        }
        AccountKey::Sandbox(id) => {
            let caches = sandbox_quota_caches();
            if let Ok(guard) = caches.lock() {
                if let Some(entry) = guard.get(id) {
                    let usable = entry.result.is_ok() || !allow_host;
                    if entry.at.elapsed() < entry.ttl && usable {
                        return entry.result.clone();
                    }
                }
            }
            let (result, ttl) = compute_antigravity_for(account, allow_host);
            let Ok(mut guard) = caches.lock() else {
                return result;
            };
            if result.is_err() && !allow_host {
                if let Some(entry) = guard.get(id) {
                    if entry.result.is_ok() && entry.at.elapsed() < entry.ttl {
                        return entry.result.clone();
                    }
                }
            }
            guard.insert(
                id.clone(),
                QuotaCache {
                    at: Instant::now(),
                    ttl,
                    result: result.clone(),
                },
            );
            result
        }
    }
}

#[cfg(test)]
mod quota_report_tests {
    use super::*;

    fn group(name: &str, buckets: usize) -> ModelQuotaGroup {
        ModelQuotaGroup {
            display_name: name.to_string(),
            description: "mô tả".to_string(),
            buckets: (0..buckets)
                .map(|i| ModelQuotaBucket {
                    bucket_id: format!("b{i}"),
                    display_name: "b".to_string(),
                    description: String::new(),
                    window: "weekly".to_string(),
                    remaining_fraction: 0.5,
                    remaining_percent: 50.0,
                    reset_time: String::new(),
                })
                .collect(),
        }
    }

    #[test]
    fn agy_error_or_empty_has_no_groups() {
        let err = agy_report_from(Err("Chưa đăng nhập agy".to_string()));
        assert_eq!(err.provider, "agy");
        assert!(err.groups.is_empty());
        assert_eq!(err.error, "Chưa đăng nhập agy");

        let empty = agy_report_from(Ok(Vec::new()));
        assert!(empty.groups.is_empty());
        assert!(!empty.error.is_empty());
    }

    #[test]
    fn agy_groups_are_returned_without_error() {
        let ok = agy_report_from(Ok(vec![group("Gemini", 2)]));
        assert_eq!(ok.groups.len(), 1);
        assert!(ok.error.is_empty());
    }

    #[test]
    fn claude_missing_login_or_no_windows_reports_error() {
        let none = claude_report_from(None);
        assert_eq!(none.provider, "claude");
        assert!(none.groups.is_empty());
        assert!(none.error.contains("Chưa đăng nhập"));

        let mut empty = group("Claude Code CLI", 0);
        empty.description = "Chưa có dữ liệu limit".to_string();
        let r = claude_report_from(Some(empty));
        assert!(r.groups.is_empty());
        assert_eq!(r.error, "Chưa có dữ liệu limit");
    }

    #[test]
    fn claude_with_windows_has_one_group() {
        let r = claude_report_from(Some(group("Claude Code CLI (pro)", 2)));
        assert_eq!(r.groups.len(), 1);
        assert!(r.error.is_empty());
    }

    #[test]
    fn agy_quota_rejects_invalid_sandbox_account_id() {
        let r = agy_quota_report_for_account(Some("../bad"), false);
        assert_eq!(r.provider, "agy");
        assert!(r.groups.is_empty());
        assert!(!r.error.is_empty());
    }

    #[test]
    fn agy_report_uses_verification_of_matching_account_only() {
        let a = AccountKey::Sandbox(format!("q-verif-a-{}", std::process::id()));
        let b = AccountKey::Sandbox(format!("q-verif-b-{}", std::process::id()));
        let _ = crate::agy_account::verification::clear_for(&a);
        let _ = crate::agy_account::verification::clear_for(&b);
        crate::agy_account::verification::set_for(
            &a,
            crate::agy_account::AgyVerificationRequired {
                url: "https://accounts.google.com/v3/signin/continue?plt=qa".into(),
                message: "Verify QA".into(),
                link_text: "Verify".into(),
                detected_at: chrono::Utc::now().to_rfc3339(),
            },
        );

        let ra = agy_report_from_for(&a, Ok(Vec::new()));
        assert_eq!(
            ra.verification_url,
            "https://accounts.google.com/v3/signin/continue?plt=qa"
        );
        assert!(ra.error.contains("Verify QA"));

        let rb = agy_report_from_for(&b, Ok(Vec::new()));
        assert!(rb.verification_url.is_empty());
        assert_eq!(rb.error, "Chưa có quota agy nào");

        let _ = crate::agy_account::verification::clear_for(&a);
    }
}

pub(crate) fn call_retrieve_user_quota_summary(
    client: &crate::agy_hub::HubClient,
) -> Option<Vec<ModelQuotaGroup>> {
    let root = client
        .call(
            "RetrieveUserQuotaSummary",
            &serde_json::json!({}),
            Duration::from_secs(5),
        )
        .ok()?;
    parse_quota_groups(&root)
}

/// Nhóm quota từ JSON của `RetrieveUserQuotaSummary`. Hub bọc kết quả trong `response`; API trực tiếp
/// (`v1internal:retrieveUserQuotaSummary`, xem `agy_account::oauth`) trả ở cấp cao nhất. Chấp nhận cả hai.
pub(crate) fn parse_quota_groups(root: &Value) -> Option<Vec<ModelQuotaGroup>> {
    let groups_arr = root
        .get("response")
        .unwrap_or(root)
        .get("groups")
        .and_then(|g| g.as_array())?;

    let mut result = Vec::new();
    for g in groups_arr {
        let display_name = g
            .get("displayName")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let description = g
            .get("description")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let mut buckets = Vec::new();
        if let Some(b_arr) = g.get("buckets").and_then(|v| v.as_array()) {
            for b in b_arr {
                let bucket_id = b
                    .get("bucketId")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let b_name = b
                    .get("displayName")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let b_desc = b
                    .get("description")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let window = b
                    .get("window")
                    .and_then(|v| v.as_str())
                    .unwrap_or("weekly")
                    .to_string();
                let frac = b
                    .get("remainingFraction")
                    .and_then(|v| v.as_f64())
                    .unwrap_or(1.0)
                    .clamp(0.0, 1.0);
                let pct = (frac * 100.0).round();
                let reset_time = b
                    .get("resetTime")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                buckets.push(ModelQuotaBucket {
                    bucket_id,
                    display_name: b_name,
                    description: b_desc,
                    window,
                    remaining_fraction: frac,
                    remaining_percent: pct,
                    reset_time,
                });
            }
        }
        result.push(ModelQuotaGroup {
            display_name,
            description,
            buckets,
        });
    }
    Some(result)
}
