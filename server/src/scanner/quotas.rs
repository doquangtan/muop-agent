use super::*;

/// Kết quả lấy quota Antigravity gần nhất, kèm thời gian giữ.
/// Từ hub: 10 giây. Từ màn `/usage` (phải mở TUI): 5 phút. Lỗi: 10 giây.
pub(super) struct QuotaCache {
    pub(super) at: Instant,
    pub(super) ttl: Duration,
    pub(super) result: Result<Vec<ModelQuotaGroup>, String>,
}

pub(super) static QUOTA_CACHE: OnceLock<Mutex<QuotaCache>> = OnceLock::new();

/// Giữ kết quả từ hub và kết quả lỗi
const SHORT_TTL: Duration = Duration::from_secs(10);

/// Mục cache đã hết hạn (lần hỏi kế tiếp sẽ tính lại)
fn expired_entry() -> QuotaCache {
    QuotaCache {
        at: Instant::now() - Duration::from_secs(3600),
        ttl: Duration::ZERO,
        result: Ok(Vec::new()),
    }
}

/// Quota của mọi provider. `allow_host` = true cho phép mở TUI agy để đọc màn `/usage` khi không có hub.
/// Socket `quotas:update` và watcher định kỳ dùng `false` để không bao giờ mở TUI.
pub fn quota_snapshot(allow_host: bool) -> QuotaSnapshot {
    QuotaSnapshot {
        agy: agy_quota_report(allow_host),
        claude: claude_quota_report(),
    }
}

/// Quota Antigravity (`GET /api/quota/agy` dùng `allow_host` = true)
pub fn agy_quota_report(allow_host: bool) -> QuotaReport {
    agy_report_from(fetch_antigravity_model_quotas(allow_host))
}

/// Quota Claude Code CLI (`GET /api/quota/claude`)
pub fn claude_quota_report() -> QuotaReport {
    claude_report_from(crate::claude::code::fetch_limit_group())
}

/// Dựng báo cáo agy từ kết quả lấy quota: nhóm rỗng cũng là lỗi (không có dữ liệu để hiển thị).
/// Nếu tài khoản agy đang bị Google yêu cầu xác minh (`VALIDATION_REQUIRED`), gắn luôn `verification_url`.
pub(super) fn agy_report_from(result: Result<Vec<ModelQuotaGroup>, String>) -> QuotaReport {
    let verif = crate::agy_account::verification_required();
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

/// Khóa `app_settings` lưu dữ liệu Codex gần nhất (JSON dạng `{rateLimits: ...}` như `account/rateLimits/read`).
/// Lưu dữ liệu thô, không lưu báo cáo đã dựng: việc cửa sổ đã reset được tính lúc đọc, không lúc ghi.
const CODEX_QUOTA_KEY: &str = "codex_quota_state";

/// Bản RAM của dữ liệu thô Codex. `None` = chưa có (hoặc đã xóa khi đăng xuất); khi trống thì đọc lại DB.
static CODEX_QUOTA: Mutex<Option<Value>> = Mutex::new(None);

fn codex_quota_slot() -> std::sync::MutexGuard<'static, Option<Value>> {
    CODEX_QUOTA.lock().unwrap_or_else(|e| e.into_inner())
}

/// Dữ liệu Codex hiện có: RAM trước, rồi DB (sau khi khởi động lại server RAM trống).
fn codex_raw() -> Option<Value> {
    let mut slot = codex_quota_slot();
    if slot.is_none() {
        *slot = crate::infra::store::get_app_setting(CODEX_QUOTA_KEY)
            .filter(|raw| !raw.is_empty())
            .and_then(|raw| serde_json::from_str(&raw).ok());
    }
    slot.clone()
}

/// Ghi dữ liệu Codex vào RAM và DB. `None` xóa cả hai (đăng xuất).
fn store_codex_raw(raw: Option<Value>) {
    let text = raw
        .as_ref()
        .and_then(|v| serde_json::to_string(v).ok())
        .unwrap_or_default();
    *codex_quota_slot() = raw;
    crate::infra::store::set_app_setting(CODEX_QUOTA_KEY, &text);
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

/// Báo cáo Codex từ dữ liệu đã lưu (`GET /api/quota/codex`, socket, bot, retry). Chỉ đọc, không gọi app-server.
pub fn codex_quota_cached() -> QuotaReport {
    match codex_raw() {
        Some(raw) => codex_report_from_rate_limits(&raw),
        None => codex_error_report("Chưa có dữ liệu hạn mức Codex"),
    }
}

/// Lấy hạn mức từ app-server rồi ghi DB. Chỉ `scanner::quota_refresh` gọi (lượt chat, watcher).
/// Lỗi thì giữ dữ liệu đã lưu và trả lỗi; không xóa số cũ.
pub async fn refresh_codex_quota() -> Result<(), String> {
    let raw = crate::codex::shared()
        .rate_limits_read()
        .await
        .map_err(|e| format!("Không lấy được hạn mức Codex: {e}"))?;
    store_codex_raw(Some(raw));
    Ok(())
}

/// Ghi dữ liệu Codex từ notification `account/rateLimits/updated` (params có `rateLimits`) và lưu DB
pub fn set_codex_quota_from_notification(params: &serde_json::Value) {
    store_codex_raw(Some(params.clone()));
}

/// Xóa dữ liệu Codex (khi đăng xuất), cả RAM lẫn DB
pub fn clear_codex_quota() {
    store_codex_raw(None);
}

/// Đặt dữ liệu Codex chỉ trong RAM (test, không đụng DB thật)
#[cfg(test)]
pub(crate) fn apply_codex_raw_in_memory(raw: Value) {
    *codex_quota_slot() = Some(raw);
}

/// Xóa dữ liệu Codex chỉ trong RAM (test, không đụng DB thật)
#[cfg(test)]
pub(crate) fn forget_codex_raw_in_memory() {
    *codex_quota_slot() = None;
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
}

/// Xóa cache quota Antigravity (khi đăng xuất, hoặc khi đăng nhập xong để lấy số liệu tài khoản mới)
pub fn clear_antigravity_quota_cache() {
    if let Some(cache) = QUOTA_CACHE.get() {
        if let Ok(mut guard) = cache.lock() {
            *guard = expired_entry();
        }
    }
}

/// Tính quota agy và thời gian giữ kết quả. Quota lấy từ hub duy nhất của server (`agy_account`), lưu trong DB.
/// Chưa có trong DB thì khi `allow_host` hỏi hub ngay (hub được mở nếu chưa chạy), còn không thì báo lỗi.
fn compute_antigravity(allow_host: bool) -> (Result<Vec<ModelQuotaGroup>, String>, Duration) {
    if let Some(verif) = crate::agy_account::verification_required() {
        return (Err(verif.display_message()), SHORT_TTL);
    }
    let mut snap = crate::agy_account::snapshot().filter(|s| !s.quota.is_empty());
    if snap.is_none() && allow_host {
        if let Err(e) = crate::agy_account::refresh_now() {
            return (Err(e), SHORT_TTL);
        }
        snap = crate::agy_account::snapshot().filter(|s| !s.quota.is_empty());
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

/// Quota Antigravity, có cache. Chỉ dữ liệu thật: không dùng số cũ hay số mặc định.
/// Lỗi trong cache chỉ được trả lại khi không được phép mở TUI; khi được phép thì hỏi lại.
pub(super) fn fetch_antigravity_model_quotas(
    allow_host: bool,
) -> Result<Vec<ModelQuotaGroup>, String> {
    let cache = QUOTA_CACHE.get_or_init(|| Mutex::new(expired_entry()));
    if let Ok(guard) = cache.lock() {
        let usable = guard.result.is_ok() || !allow_host;
        if guard.at.elapsed() < guard.ttl && usable {
            return guard.result.clone();
        }
    }
    let (result, ttl) = compute_antigravity(allow_host);
    let Ok(mut guard) = cache.lock() else {
        return result;
    };
    // Lần hỏi không mở TUI (watcher định kỳ) không ghi đè kết quả thành công còn hạn bằng lỗi
    if result.is_err() && !allow_host && guard.result.is_ok() && guard.at.elapsed() < guard.ttl {
        return guard.result.clone();
    }
    *guard = QuotaCache {
        at: Instant::now(),
        ttl,
        result: result.clone(),
    };
    result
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
