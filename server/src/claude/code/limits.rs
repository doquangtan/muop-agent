use super::*;
use serde::{Deserialize, Serialize};

/// Thời gian giữ dữ liệu usage lấy từ endpoint OAuth trước khi gọi lại
pub(super) const LIMITS_CACHE_TTL: Duration = Duration::from_secs(60);
/// Sau khi endpoint usage trả rate limit, không gọi lại trong khoảng này
pub(super) const USAGE_RATE_LIMIT_BACKOFF: Duration = Duration::from_secs(300);
/// Sau lỗi khác (mạng, định dạng), chờ ngắn trước khi thử lại
pub(super) const USAGE_ERROR_BACKOFF: Duration = Duration::from_secs(60);
pub(super) const USAGE_URL: &str = "https://api.anthropic.com/api/oauth/usage";
/// Khoá `app_settings` lưu trạng thái usage (cửa sổ đã biết, backoff, lỗi gần nhất) để sống qua khởi động lại
const USAGE_STATE_KEY: &str = "claude_usage_state";
/// Giới hạn cho thời gian chờ đọc từ `retry-after` của server
const RETRY_AFTER_MIN_MS: i64 = 60_000;
const RETRY_AFTER_MAX_MS: i64 = 6 * 3600 * 1000;

/// Một cửa sổ limit của tài khoản Claude (phiên 5 giờ, tuần, tuần Sonnet, theo model...)
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LimitWindow {
    /// `five_hour`, `seven_day`, `seven_day_sonnet`, `seven_day_opus`, hoặc `model:<tên>`
    pub key: String,
    pub label: String,
    /// `5h` hoặc `weekly`, khớp với `ModelQuotaBucket.window` phía Flutter
    pub window: String,
    /// Phần trăm đã dùng (0–100)
    pub utilization: f64,
    /// Thời điểm reset dạng RFC3339 (UTC), None nếu chưa có
    pub resets_at: Option<String>,
    /// Thời điểm dữ liệu được lấy (ms, epoch). Bản mới hơn thay bản cũ của cùng cửa sổ.
    pub updated_at_ms: i64,
}

#[derive(Default)]
pub(super) struct LimitsState {
    pub(super) windows: Vec<LimitWindow>,
    /// Lần cuối gọi endpoint usage (chỉ trong bộ nhớ, để giữ TTL)
    pub(super) usage_fetched_at: Option<Instant>,
    /// Epoch ms: trước thời điểm này không gọi endpoint usage (0 = không backoff). Lưu DB.
    pub(super) backoff_until_ms: i64,
    pub(super) last_error: String,
    /// Epoch ms của lỗi gần nhất (0 = chưa có). Lưu DB.
    pub(super) last_error_at_ms: i64,
}

/// Trạng thái usage lưu trong `app_settings`. Cửa sổ là bản cuối đã lấy được, nên khi endpoint
/// bị rate limit vẫn trả về số này thay vì rỗng.
#[derive(Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct PersistedUsage {
    windows: Vec<LimitWindow>,
    backoff_until_ms: i64,
    last_error: String,
    last_error_at_ms: i64,
}

pub(super) static LIMITS_STATE: OnceLock<Mutex<LimitsState>> = OnceLock::new();

pub(super) fn limits_state() -> &'static Mutex<LimitsState> {
    LIMITS_STATE.get_or_init(|| Mutex::new(load_persisted()))
}

/// Đọc trạng thái đã lưu trong DB (lần đầu dùng sau khi khởi động)
fn load_persisted() -> LimitsState {
    let saved: PersistedUsage = crate::infra::store::get_app_setting(USAGE_STATE_KEY)
        .and_then(|raw| serde_json::from_str(&raw).ok())
        .unwrap_or_default();
    LimitsState {
        windows: saved.windows,
        usage_fetched_at: None,
        backoff_until_ms: saved.backoff_until_ms,
        last_error: saved.last_error,
        last_error_at_ms: saved.last_error_at_ms,
    }
}

/// Ghi trạng thái hiện tại vào DB. Gọi khi đang giữ khoá `LIMITS_STATE`.
fn persist(s: &LimitsState) {
    let saved = PersistedUsage {
        windows: s.windows.clone(),
        backoff_until_ms: s.backoff_until_ms,
        last_error: s.last_error.clone(),
        last_error_at_ms: s.last_error_at_ms,
    };
    if let Ok(raw) = serde_json::to_string(&saved) {
        crate::infra::store::set_app_setting(USAGE_STATE_KEY, &raw);
    }
}

/// Xoá TTL của usage để lần lấy kế tiếp gọi lại API (dùng sau mỗi lượt chat Claude).
/// Không xoá backoff: lượt chat không làm endpoint usage hết bị giới hạn.
pub fn invalidate_limits_cache() {
    if let Ok(mut s) = limits_state().lock() {
        s.usage_fetched_at = None;
    }
}

/// Lỗi khi gọi endpoint usage
pub(super) struct UsageError {
    pub(super) message: String,
    pub(super) rate_limited: bool,
    /// Thời gian chờ do server yêu cầu (`retry-after`), ms
    pub(super) retry_after_ms: Option<i64>,
}

/// Nhãn và loại cửa sổ theo khoá của `rate_limit_info.unifiedWindows` / `rate_limits`
pub(super) fn window_meta(key: &str) -> (String, String) {
    match key {
        "five_hour" => ("Phiên 5 giờ".to_string(), "5h".to_string()),
        "seven_day" => ("Tuần (tất cả model)".to_string(), "weekly".to_string()),
        "seven_day_sonnet" => ("Tuần (Sonnet)".to_string(), "weekly".to_string()),
        "seven_day_opus" => ("Tuần (Opus)".to_string(), "weekly".to_string()),
        other => (other.replace('_', " "), "weekly".to_string()),
    }
}

pub(super) fn epoch_secs_to_rfc3339(secs: i64) -> Option<String> {
    chrono::DateTime::<chrono::Utc>::from_timestamp(secs, 0).map(|t| t.to_rfc3339())
}

pub(super) fn iso_to_rfc3339(s: &str) -> Option<String> {
    chrono::DateTime::parse_from_rfc3339(s)
        .ok()
        .map(|t| t.with_timezone(&chrono::Utc).to_rfc3339())
}

/// Ghi một cửa sổ vào danh sách; bản mới hơn (theo `updated_at_ms`) thay bản cũ
pub(super) fn upsert_window(windows: &mut Vec<LimitWindow>, w: LimitWindow) {
    match windows.iter_mut().find(|x| x.key == w.key) {
        Some(existing) => {
            if w.updated_at_ms >= existing.updated_at_ms {
                *existing = w;
            }
        }
        None => windows.push(w),
    }
}

/// Các cửa sổ từ object `rate_limit_info` (dùng cho `rate_limit_event` và `api_error_params.rate_limit_info`).
/// Khi cửa sổ hoặc `rate_limit_info` có `status == "rejected"`, ép `utilization = 100.0` để
/// `quota_reset` luôn nhận diện được cửa sổ đã cạn.
pub fn windows_from_rate_limit_info(info: &Value, now_ms: i64) -> Vec<LimitWindow> {
    let top_status = info.get("status").and_then(|x| x.as_str()).unwrap_or("");
    let top_type = info
        .get("rateLimitType")
        .and_then(|x| x.as_str())
        .unwrap_or("");
    let top_resets_at = info.get("resetsAt").and_then(|x| x.as_i64());

    let mut out = Vec::new();
    if let Some(windows) = info.get("unifiedWindows").and_then(|w| w.as_object()) {
        for (key, v) in windows {
            let win_status = v.get("status").and_then(|x| x.as_str()).unwrap_or("");
            let rejected =
                win_status == "rejected" || (top_status == "rejected" && top_type == key);
            let utilization = if rejected {
                100.0
            } else {
                let Some(fraction) = v.get("utilization").and_then(|x| x.as_f64()) else {
                    continue;
                };
                (fraction * 100.0).clamp(0.0, 100.0)
            };
            let resets_at = v
                .get("resetsAt")
                .and_then(|x| x.as_i64())
                .or_else(|| (top_type == key).then_some(top_resets_at).flatten())
                .and_then(epoch_secs_to_rfc3339);
            let (label, window) = window_meta(key);
            out.push(LimitWindow {
                key: key.clone(),
                label,
                window,
                utilization,
                resets_at,
                updated_at_ms: now_ms,
            });
        }
    }

    if top_status == "rejected" && !top_type.is_empty() && out.iter().all(|w| w.key != top_type) {
        let (label, window) = window_meta(top_type);
        out.push(LimitWindow {
            key: top_type.to_string(),
            label,
            window,
            utilization: 100.0,
            resets_at: top_resets_at.and_then(epoch_secs_to_rfc3339),
            updated_at_ms: now_ms,
        });
    }
    out
}

/// Các cửa sổ từ sự kiện `rate_limit_event` của stream-json (CLI gửi sau mỗi lượt chat).
/// `utilization` là phân số 0–1 và `resetsAt` là epoch giây. Cửa sổ thiếu dữ liệu bị bỏ qua.
#[cfg(test)]
pub fn windows_from_rate_limit_event(event: &Value, now_ms: i64) -> Vec<LimitWindow> {
    let Some(info) = event.get("rate_limit_info") else {
        return Vec::new();
    };
    windows_from_rate_limit_info(info, now_ms)
}

/// Ghi nhận `rate_limit_info` vào bộ nhớ và DB (dùng cho `rate_limit_event` và `api_error_params`)
pub fn ingest_rate_limit_info(info: &Value) {
    let now_ms = chrono::Utc::now().timestamp_millis();
    let windows = windows_from_rate_limit_info(info, now_ms);
    if windows.is_empty() {
        return;
    }
    if let Ok(mut s) = limits_state().lock() {
        for w in windows {
            upsert_window(&mut s.windows, w);
        }
        persist(&s);
    }
}

/// Xử lý sự kiện `rate_limit_event` trong stream-json của Claude CLI (gọi sau mỗi lượt chat)
pub fn ingest_rate_limit_event(event: &Value) {
    if let Some(info) = event.get("rate_limit_info") {
        ingest_rate_limit_info(info);
    }
}

/// Các cửa sổ từ phản hồi endpoint usage. Định dạng mới: `five_hour`, `seven_day`,
/// `seven_day_sonnet`, `model_scoped` với `utilization` là phần trăm và `resets_at` là ISO.
/// Định dạng cũ (mảng `limits` với `kind`, `group`, `percent`) được đọc khi không có định dạng mới.
pub fn windows_from_usage(usage: &Value, now_ms: i64) -> Vec<LimitWindow> {
    let mut out = Vec::new();
    for key in [
        "five_hour",
        "seven_day",
        "seven_day_sonnet",
        "seven_day_opus",
    ] {
        let Some(obj) = usage.get(key).filter(|v| v.is_object()) else {
            continue;
        };
        let Some(util) = obj.get("utilization").and_then(|x| x.as_f64()) else {
            continue;
        };
        let (label, window) = window_meta(key);
        out.push(LimitWindow {
            key: key.to_string(),
            label,
            window,
            utilization: util.clamp(0.0, 100.0),
            resets_at: obj
                .get("resets_at")
                .and_then(|x| x.as_str())
                .and_then(iso_to_rfc3339),
            updated_at_ms: now_ms,
        });
    }
    if let Some(scoped) = usage.get("model_scoped").and_then(|x| x.as_array()) {
        for item in scoped {
            let Some(util) = item.get("utilization").and_then(|x| x.as_f64()) else {
                continue;
            };
            let name = item
                .get("display_name")
                .and_then(|x| x.as_str())
                .unwrap_or("model")
                .to_string();
            out.push(LimitWindow {
                key: format!("model:{name}"),
                label: format!("Tuần ({name})"),
                window: "weekly".to_string(),
                utilization: util.clamp(0.0, 100.0),
                resets_at: item
                    .get("resets_at")
                    .and_then(|x| x.as_str())
                    .and_then(iso_to_rfc3339),
                updated_at_ms: now_ms,
            });
        }
    }
    if !out.is_empty() {
        return out;
    }
    // Định dạng cũ
    if let Some(items) = usage.get("limits").and_then(|x| x.as_array()) {
        for item in items {
            let kind = item.get("kind").and_then(|x| x.as_str()).unwrap_or("limit");
            let group = item.get("group").and_then(|x| x.as_str()).unwrap_or("");
            let Some(percent) = item.get("percent").and_then(|x| x.as_f64()) else {
                continue;
            };
            let label = match kind {
                "session" => "Phiên 5 giờ".to_string(),
                "weekly_all" => "Tuần (tất cả model)".to_string(),
                other => other.replace('_', " "),
            };
            out.push(LimitWindow {
                key: kind.to_string(),
                label,
                window: if group == "session" {
                    "5h".to_string()
                } else {
                    "weekly".to_string()
                },
                utilization: percent.clamp(0.0, 100.0),
                resets_at: item
                    .get("resets_at")
                    .and_then(|x| x.as_str())
                    .and_then(iso_to_rfc3339),
                updated_at_ms: now_ms,
            });
        }
    }
    out
}

/// Gọi endpoint usage nếu đã đến lúc: không trong TTL, không trong backoff. Backoff nằm trong DB nên
/// còn hiệu lực sau khi server khởi động lại. Không giữ lock khi gọi mạng (curl có thể mất tới 15 giây).
pub(super) fn refresh_usage_if_due(token: &str) {
    let now = Instant::now();
    {
        let Ok(s) = limits_state().lock() else {
            return;
        };
        if chrono::Utc::now().timestamp_millis() < s.backoff_until_ms {
            return;
        }
        if s.usage_fetched_at
            .is_some_and(|t| now.duration_since(t) < LIMITS_CACHE_TTL)
        {
            return;
        }
    }
    let result = fetch_usage_json(token);
    let Ok(mut s) = limits_state().lock() else {
        return;
    };
    s.usage_fetched_at = Some(Instant::now());
    let now_ms = chrono::Utc::now().timestamp_millis();
    match result {
        Ok(usage) => {
            for w in windows_from_usage(&usage, now_ms) {
                upsert_window(&mut s.windows, w);
            }
            s.backoff_until_ms = 0;
            s.last_error.clear();
            s.last_error_at_ms = 0;
        }
        Err(err) => {
            // Bị rate limit: chờ đúng `retry-after` nếu server cho biết, không thì 5 phút
            let wait_ms = if err.rate_limited {
                err.retry_after_ms
                    .unwrap_or(USAGE_RATE_LIMIT_BACKOFF.as_millis() as i64)
            } else {
                USAGE_ERROR_BACKOFF.as_millis() as i64
            };
            s.backoff_until_ms = now_ms + wait_ms;
            s.last_error = err.message;
            s.last_error_at_ms = now_ms;
        }
    }
    persist(&s);
}

/// Đọc accessToken OAuth của Claude Code CLI, cùng nguồn với danh sách model (`cli::claude_oauth_token`):
/// trên macOS thử Keychain trước, rồi tới `~/.claude/.credentials.json`. Trả về `(token, subscriptionType)`.
/// Không ghi log token.
pub(super) fn read_oauth_credentials() -> Result<(String, String), String> {
    let mut sources: Vec<String> = Vec::new();
    if crate::infra::platform::IS_MACOS {
        sources.extend(super::cli::keychain_credentials());
    }
    if let Ok(raw) = fs::read_to_string(home_dir().join(".claude/.credentials.json")) {
        sources.push(raw);
    }
    if sources.is_empty() {
        return Err("Chưa đăng nhập Claude Code CLI (không tìm thấy credentials)".to_string());
    }
    let now_ms = chrono::Utc::now().timestamp_millis();
    let mut last_err = String::new();
    for raw in &sources {
        match parse_oauth_credentials(raw, now_ms) {
            Ok(found) => return Ok(found),
            Err(e) => last_err = e,
        }
    }
    Err(last_err)
}

/// Phân tích một nguồn credentials (hàm thuần): token, gói; lỗi nếu thiếu hoặc đã hết hạn
pub(super) fn parse_oauth_credentials(raw: &str, now_ms: i64) -> Result<(String, String), String> {
    let v: Value = serde_json::from_str(raw)
        .map_err(|_| "File credentials của Claude Code CLI không hợp lệ".to_string())?;
    let oauth = v
        .get("claudeAiOauth")
        .ok_or_else(|| "Không có thông tin OAuth của Claude Code CLI".to_string())?;
    let token = oauth
        .get("accessToken")
        .and_then(|x| x.as_str())
        .ok_or_else(|| "Thiếu accessToken của Claude Code CLI".to_string())?
        .to_string();
    let expires_at = oauth.get("expiresAt").and_then(|x| x.as_i64()).unwrap_or(0);
    if expires_at > 0 && expires_at <= now_ms {
        return Err("Token Claude đã hết hạn — mở Claude Code CLI một lần để làm mới".to_string());
    }
    let plan = oauth
        .get("subscriptionType")
        .and_then(|x| x.as_str())
        .unwrap_or("")
        .to_string();
    Ok((token, plan))
}

#[cfg(test)]
mod oauth_source_tests {
    use super::*;

    #[test]
    fn expired_source_is_rejected_and_fresh_one_returns_plan() {
        let expired =
            r#"{"claudeAiOauth":{"accessToken":"a","expiresAt":1000,"subscriptionType":"pro"}}"#;
        let fresh =
            r#"{"claudeAiOauth":{"accessToken":"b","expiresAt":9000,"subscriptionType":"max"}}"#;
        assert!(parse_oauth_credentials(expired, 5000).is_err());
        assert_eq!(
            parse_oauth_credentials(fresh, 5000),
            Ok(("b".to_string(), "max".to_string()))
        );
    }
}

/// Tách đầu ra của `curl -i -w "\n%{http_code}"`: mã HTTP, header, body
pub(super) fn split_usage_response(raw: &str) -> (u16, String, String) {
    let (rest, code) = raw.rsplit_once('\n').unwrap_or(("", raw));
    let status = code.trim().parse().unwrap_or(0);
    let (headers, body) = rest
        .split_once("\r\n\r\n")
        .or_else(|| rest.split_once("\n\n"))
        .unwrap_or(("", rest));
    (status, headers.to_string(), body.to_string())
}

/// `retry-after` (số giây) trong header, đổi sang ms và giới hạn trong [1 phút, 6 giờ]
pub(super) fn parse_retry_after_ms(headers: &str) -> Option<i64> {
    let value = headers.lines().find_map(|line| {
        let (name, value) = line.split_once(':')?;
        name.trim()
            .eq_ignore_ascii_case("retry-after")
            .then(|| value.trim().to_string())
    })?;
    let secs: i64 = value.parse().ok()?;
    Some((secs * 1000).clamp(RETRY_AFTER_MIN_MS, RETRY_AFTER_MAX_MS))
}

/// Gọi endpoint usage (cùng nguồn với `/usage` của Claude Code). Token được đưa qua stdin của curl
/// (`-K -`) để không lộ trên dòng lệnh. Đọc cả mã HTTP và header để nhận rate limit (429) và `retry-after`.
pub(super) fn fetch_usage_json(token: &str) -> Result<Value, UsageError> {
    let config = format!(
        "header = \"Authorization: Bearer {}\"\nheader = \"anthropic-beta: oauth-2025-04-20\"\nuser-agent = \"muop-agent\"\n",
        token
    );
    let failure = |message: String, rate_limited: bool, retry_after_ms: Option<i64>| UsageError {
        message,
        rate_limited,
        retry_after_ms,
    };
    let mut child = Command::new("curl")
        .args([
            "-s",
            "-i",
            "-m",
            "15",
            "-K",
            "-",
            "-w",
            "\n%{http_code}",
            USAGE_URL,
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| failure(format!("Không chạy được curl: {}", e), false, None))?;
    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(config.as_bytes());
    }
    let out = child
        .wait_with_output()
        .map_err(|e| failure(format!("curl lỗi: {}", e), false, None))?;
    let raw = String::from_utf8_lossy(&out.stdout);
    let (status, headers, body) = split_usage_response(&raw);
    let parsed: Option<Value> = serde_json::from_str(&body).ok();
    let error_type: Option<String> = parsed
        .as_ref()
        .and_then(|v| v.pointer("/error/type"))
        .and_then(|x| x.as_str())
        .map(str::to_string);
    if status == 429 || error_type.as_deref() == Some("rate_limit_error") {
        return Err(failure(
            "Anthropic API bị rate limit (usage), thử lại sau".to_string(),
            true,
            parse_retry_after_ms(&headers),
        ));
    }
    let Some(v) = parsed else {
        return Err(failure(
            format!(
                "Không đọc được phản hồi usage từ Anthropic (HTTP {})",
                status
            ),
            false,
            None,
        ));
    };
    if let Some(err) = v.get("error") {
        let error_msg = err
            .get("message")
            .and_then(|x| x.as_str())
            .or(error_type.as_deref())
            .unwrap_or("unknown");
        return Err(failure(
            format!("Lỗi từ Anthropic: {}", error_msg),
            false,
            None,
        ));
    }
    if status >= 400 {
        return Err(failure(
            format!("Anthropic trả HTTP {}", status),
            false,
            None,
        ));
    }
    Ok(v)
}

/// Thứ tự hiển thị các cửa sổ: phiên 5 giờ, tuần tất cả model, tuần Sonnet/Opus, theo model
pub(super) fn window_rank(key: &str) -> u8 {
    match key {
        "five_hour" => 0,
        "seven_day" => 1,
        "seven_day_sonnet" => 2,
        "seven_day_opus" => 3,
        _ => 4,
    }
}

/// Dựng nhóm quota từ danh sách cửa sổ tại thời điểm `now`. Cửa sổ đã qua thời điểm reset
/// được coi là vừa reset (0% đã dùng, không còn thời gian reset).
pub fn build_limit_group(
    windows: &[LimitWindow],
    plan: &str,
    now: chrono::DateTime<chrono::Utc>,
) -> ModelQuotaGroup {
    let mut sorted: Vec<&LimitWindow> = windows.iter().collect();
    sorted.sort_by_key(|w| window_rank(&w.key));
    let buckets = sorted
        .into_iter()
        .map(|w| {
            let reset_at = w
                .resets_at
                .as_deref()
                .and_then(|r| chrono::DateTime::parse_from_rfc3339(r).ok())
                .map(|t| t.with_timezone(&chrono::Utc));
            let expired = reset_at.is_some_and(|t| t <= now);
            let used = if expired { 0.0 } else { w.utilization };
            let remaining = (100.0 - used).clamp(0.0, 100.0);
            ModelQuotaBucket {
                bucket_id: w.key.clone(),
                display_name: w.label.clone(),
                description: format!("Đã dùng {:.0}%", used),
                window: w.window.clone(),
                remaining_fraction: remaining / 100.0,
                remaining_percent: remaining,
                reset_time: if expired {
                    String::new()
                } else {
                    w.resets_at.clone().unwrap_or_default()
                },
            }
        })
        .collect();
    let plan_label = if plan.is_empty() {
        String::new()
    } else {
        format!(" ({})", plan)
    };
    ModelQuotaGroup {
        display_name: format!("{}{}", CLAUDE_LIMIT_GROUP_PREFIX, plan_label),
        description: "Limit tài khoản Claude đồng bộ từ Claude Code CLI".to_string(),
        buckets,
    }
}

/// Claude Code CLI đã đăng nhập chưa, và gói (ví dụ "pro") từ `~/.claude/.credentials.json`
pub fn claude_account() -> (bool, String) {
    // Hỏi `claude auth status --json` (native, đúng cả trên macOS: token nằm trong Keychain, không có file
    // credentials). Cache ngắn để mở màn Tài khoản không chạy CLI mỗi lần.
    static CACHE: Mutex<Option<(Instant, (bool, String))>> = Mutex::new(None);
    const TTL: Duration = Duration::from_secs(10);
    if let Ok(guard) = CACHE.lock() {
        if let Some((at, value)) = guard.as_ref() {
            if at.elapsed() < TTL {
                return value.clone();
            }
        }
    }
    let value = match crate::claude_auth::cli_auth_status() {
        Ok(info) if info.logged_in => (true, info.subscription_type),
        _ => (false, String::new()),
    };
    if let Ok(mut guard) = CACHE.lock() {
        *guard = Some((Instant::now(), value.clone()));
    }
    value
}

/// Limit Claude Code CLI dưới dạng `ModelQuotaGroup` để dùng chung luồng quota với Antigravity.
/// Dữ liệu gộp từ hai nguồn: sự kiện `rate_limit_event` của các lượt chat và endpoint usage
/// (gọi tối đa mỗi `LIMITS_CACHE_TTL`). Trả về `None` nếu chưa từng đăng nhập Claude Code CLI.
pub fn fetch_limit_group() -> Option<ModelQuotaGroup> {
    let has_creds_file = home_dir().join(".claude/.credentials.json").exists();
    if !has_creds_file && !crate::infra::platform::IS_MACOS {
        let has_windows = limits_state()
            .lock()
            .map(|s| !s.windows.is_empty())
            .unwrap_or(false);
        if !has_windows {
            return None;
        }
    }
    let creds = read_oauth_credentials();
    let plan = match &creds {
        Ok((_, plan)) => plan.clone(),
        Err(_) => String::new(),
    };
    if let Ok((token, _)) = &creds {
        refresh_usage_if_due(token);
    }
    let (windows, last_error) = match limits_state().lock() {
        Ok(s) => (s.windows.clone(), s.last_error.clone()),
        Err(_) => (Vec::new(), String::new()),
    };
    if windows.is_empty() && creds.is_err() && !has_creds_file {
        return None;
    }
    let mut group = build_limit_group(&windows, &plan, chrono::Utc::now());
    if group.buckets.is_empty() {
        group.description = match creds {
            Err(msg) => msg,
            Ok(_) if !last_error.is_empty() => last_error,
            Ok(_) => {
                "Chưa có dữ liệu limit — hãy chạy một lượt Claude Code CLI để cập nhật".to_string()
            }
        };
    }
    Some(group)
}

#[cfg(test)]
mod claude_limits_tests {
    use super::*;

    fn at(s: &str) -> chrono::DateTime<chrono::Utc> {
        chrono::DateTime::parse_from_rfc3339(s)
            .unwrap()
            .with_timezone(&chrono::Utc)
    }

    #[test]
    fn rate_limit_event_gives_percent_and_iso_reset() {
        let event = serde_json::json!({
            "type": "rate_limit_event",
            "rate_limit_info": {
                "unifiedWindows": {
                    "five_hour": {"utilization": 0.13, "resetsAt": 1795051800, "status": "allowed"},
                    "seven_day": {"utilization": 0.78, "resetsAt": 1795154400, "status": "allowed_warning"}
                }
            }
        });
        let ws = windows_from_rate_limit_event(&event, 1);
        let five = ws.iter().find(|w| w.key == "five_hour").unwrap();
        assert!((five.utilization - 13.0).abs() < 1e-9);
        assert_eq!(five.window, "5h");
        assert_eq!(five.resets_at.as_deref(), Some("2026-11-19T01:30:00+00:00"));
        let week = ws.iter().find(|w| w.key == "seven_day").unwrap();
        assert!((week.utilization - 78.0).abs() < 1e-9);
        assert_eq!(week.window, "weekly");
    }

    #[test]
    fn rejected_rate_limit_event_forces_full_utilization_and_synthesizes_missing_window() {
        let event = serde_json::json!({
            "type": "rate_limit_event",
            "rate_limit_info": {
                "status": "rejected",
                "resetsAt": 1796153400,
                "rateLimitType": "five_hour",
                "unifiedWindows": {
                    "five_hour": {"utilization": 0.99, "resetsAt": 1796153400, "status": "rejected"},
                    "seven_day": {"utilization": 0.57, "resetsAt": 1796364000, "status": "allowed"}
                }
            }
        });
        let ws = windows_from_rate_limit_event(&event, 1);
        let five = ws.iter().find(|w| w.key == "five_hour").unwrap();
        assert!((five.utilization - 100.0).abs() < 1e-9);
        assert_eq!(five.resets_at.as_deref(), Some("2026-12-01T19:30:00+00:00"));

        let fallback_info = serde_json::json!({
            "status": "rejected",
            "resetsAt": 1796153400,
            "rateLimitType": "five_hour"
        });
        let ws2 = windows_from_rate_limit_info(&fallback_info, 1);
        assert_eq!(ws2.len(), 1);
        assert_eq!(ws2[0].key, "five_hour");
        assert!((ws2[0].utilization - 100.0).abs() < 1e-9);
        assert_eq!(
            ws2[0].resets_at.as_deref(),
            Some("2026-12-01T19:30:00+00:00")
        );
    }

    #[test]
    fn usage_object_shape_is_parsed() {
        let usage = serde_json::json!({
            "five_hour": {"utilization": 13.0, "resets_at": "2026-11-19T01:30:00.000Z"},
            "seven_day": {"utilization": 78.0, "resets_at": null},
            "seven_day_sonnet": {"utilization": 5.0, "resets_at": "2026-11-20T06:00:00Z"},
            "model_scoped": [{"display_name": "Opus", "utilization": 40.0, "resets_at": "2026-11-20T06:00:00Z"}]
        });
        let ws = windows_from_usage(&usage, 1);
        let keys: Vec<&str> = ws.iter().map(|w| w.key.as_str()).collect();
        assert_eq!(
            keys,
            ["five_hour", "seven_day", "seven_day_sonnet", "model:Opus"]
        );
        assert!((ws[0].utilization - 13.0).abs() < 1e-9);
        assert_eq!(ws[1].resets_at, None);
        assert_eq!(ws[3].label, "Tuần (Opus)");
    }

    #[test]
    fn legacy_limits_array_still_parsed() {
        let usage = serde_json::json!({
            "limits": [
                {"kind": "session", "group": "session", "percent": 20.0, "resets_at": "2026-11-19T01:30:00Z"},
                {"kind": "weekly_all", "group": "weekly", "percent": 60.0, "resets_at": null}
            ]
        });
        let ws = windows_from_usage(&usage, 1);
        assert_eq!(ws.len(), 2);
        assert_eq!(ws[0].window, "5h");
        assert_eq!(ws[1].window, "weekly");
    }

    #[test]
    fn newer_data_replaces_older_for_same_window() {
        let mut ws = Vec::new();
        upsert_window(
            &mut ws,
            LimitWindow {
                key: "five_hour".into(),
                label: "a".into(),
                window: "5h".into(),
                utilization: 10.0,
                resets_at: None,
                updated_at_ms: 100,
            },
        );
        upsert_window(
            &mut ws,
            LimitWindow {
                key: "five_hour".into(),
                label: "a".into(),
                window: "5h".into(),
                utilization: 50.0,
                resets_at: None,
                updated_at_ms: 50,
            },
        );
        assert_eq!(ws[0].utilization, 10.0, "bản cũ không được ghi đè");
        upsert_window(
            &mut ws,
            LimitWindow {
                key: "five_hour".into(),
                label: "a".into(),
                window: "5h".into(),
                utilization: 70.0,
                resets_at: None,
                updated_at_ms: 200,
            },
        );
        assert_eq!(ws.len(), 1);
        assert_eq!(ws[0].utilization, 70.0);
    }

    #[test]
    fn expired_window_counts_as_reset() {
        let ws = vec![LimitWindow {
            key: "five_hour".into(),
            label: "Phiên 5 giờ".into(),
            window: "5h".into(),
            utilization: 90.0,
            resets_at: Some("2026-11-19T01:30:00+00:00".into()),
            updated_at_ms: 1,
        }];
        let before = build_limit_group(&ws, "pro", at("2026-11-19T01:00:00Z"));
        assert!((before.buckets[0].remaining_percent - 10.0).abs() < 1e-9);
        assert_eq!(before.buckets[0].reset_time, "2026-11-19T01:30:00+00:00");

        let after = build_limit_group(&ws, "pro", at("2026-11-19T02:00:00Z"));
        assert!((after.buckets[0].remaining_percent - 100.0).abs() < 1e-9);
        assert_eq!(after.buckets[0].reset_time, "");
        assert_eq!(after.display_name, "Claude Code CLI (pro)");
    }

    #[test]
    fn groups_are_ordered_five_hour_first() {
        let mk = |k: &str| LimitWindow {
            key: k.into(),
            label: k.into(),
            window: "weekly".into(),
            utilization: 1.0,
            resets_at: None,
            updated_at_ms: 1,
        };
        let ws = vec![mk("model:Opus"), mk("seven_day"), mk("five_hour")];
        let g = build_limit_group(&ws, "", at("2026-11-19T00:00:00Z"));
        let ids: Vec<&str> = g.buckets.iter().map(|b| b.bucket_id.as_str()).collect();
        assert_eq!(ids, ["five_hour", "seven_day", "model:Opus"]);
    }
}

#[cfg(test)]
mod usage_persistence_tests {
    use super::*;

    #[test]
    fn curl_output_is_split_into_status_headers_and_body() {
        let raw = "HTTP/2 429 \r\ncontent-type: application/json\r\nretry-after: 120\r\n\r\n{\"error\":{\"type\":\"rate_limit_error\"}}\n429";
        let (status, headers, body) = split_usage_response(raw);
        assert_eq!(status, 429);
        assert!(headers.contains("retry-after: 120"));
        assert_eq!(body, "{\"error\":{\"type\":\"rate_limit_error\"}}");
    }

    #[test]
    fn retry_after_seconds_are_read_and_clamped() {
        assert_eq!(parse_retry_after_ms("Retry-After: 120\r\n"), Some(120_000));
        assert_eq!(
            parse_retry_after_ms("retry-after: 1"),
            Some(RETRY_AFTER_MIN_MS)
        );
        assert_eq!(
            parse_retry_after_ms("retry-after: 999999"),
            Some(RETRY_AFTER_MAX_MS)
        );
        assert_eq!(parse_retry_after_ms("content-type: json"), None);
        assert_eq!(
            parse_retry_after_ms("retry-after: Wed, 21 Oct 2026 07:28:00 GMT"),
            None
        );
    }

    #[test]
    fn persisted_state_keeps_windows_backoff_and_error() {
        let saved = PersistedUsage {
            windows: vec![LimitWindow {
                key: "five_hour".into(),
                label: "Phiên 5 giờ".into(),
                window: "5h".into(),
                utilization: 29.0,
                resets_at: Some("2026-11-28T09:30:00+00:00".into()),
                updated_at_ms: 42,
            }],
            backoff_until_ms: 1_000,
            last_error: "Anthropic API bị rate limit (usage), thử lại sau".into(),
            last_error_at_ms: 500,
        };
        let raw = serde_json::to_string(&saved).unwrap();
        let back: PersistedUsage = serde_json::from_str(&raw).unwrap();
        assert_eq!(back.windows, saved.windows);
        assert_eq!(back.backoff_until_ms, 1_000);
        assert_eq!(back.last_error_at_ms, 500);
        assert!(back.last_error.contains("rate limit"));
    }

    #[test]
    fn missing_or_old_state_loads_as_empty() {
        let back: PersistedUsage = serde_json::from_str("{}").unwrap();
        assert!(back.windows.is_empty());
        assert_eq!(back.backoff_until_ms, 0);
    }
}
