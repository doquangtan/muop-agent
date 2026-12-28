use super::*;
use serde::{Deserialize, Serialize};

use std::sync::Arc;

/// Chu kỳ lấy usage từ CLI (lấy limit qua API, nhóm 60 giây). Chỉ watcher nền (`scanner::quota_refresh`) đọc hằng này.
pub(super) const USAGE_REFRESH_EVERY: Duration = Duration::from_secs(60);
/// Sau lỗi khi lấy usage từ CLI (không chạy được, định dạng lạ...), chờ trước khi thử lại
pub(super) const USAGE_ERROR_BACKOFF: Duration = Duration::from_secs(60);
/// Khoá `app_settings` lưu trạng thái usage của tài khoản Main (giữ nguyên khoá cũ để tương thích ngược).
/// Tài khoản sandbox dùng khoá `claude_usage_state@<id>`.
const USAGE_STATE_KEY: &str = "claude_usage_state";

/// Chuẩn hóa mã tài khoản Claude: `None`, rỗng, `"main"` (không phân biệt hoa thường) đều là Main (`None`).
fn norm_account(account: Option<&str>) -> Option<String> {
    crate::claude_auth::normalize_account_id(account)
}

/// Khóa `app_settings` lưu trạng thái usage cho đúng tài khoản:
/// Main giữ khóa cũ `"claude_usage_state"`, sandbox là `"claude_usage_state@<id>"`.
pub(crate) fn usage_state_key(account: Option<&str>) -> String {
    match norm_account(account) {
        None => USAGE_STATE_KEY.to_string(),
        Some(id) => format!("{USAGE_STATE_KEY}@{id}"),
    }
}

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
static SANDBOX_LIMITS_STATES: OnceLock<Mutex<HashMap<String, Arc<Mutex<LimitsState>>>>> =
    OnceLock::new();

pub(super) fn limits_state() -> &'static Mutex<LimitsState> {
    LIMITS_STATE.get_or_init(|| Mutex::new(load_persisted_for(None)))
}

fn sandbox_limits_states() -> &'static Mutex<HashMap<String, Arc<Mutex<LimitsState>>>> {
    SANDBOX_LIMITS_STATES.get_or_init(|| Mutex::new(HashMap::new()))
}

enum StateSlot {
    Main(&'static Mutex<LimitsState>),
    Sandbox(Arc<Mutex<LimitsState>>),
}

impl StateSlot {
    fn for_account(account: Option<&str>) -> Self {
        match norm_account(account) {
            None => Self::Main(limits_state()),
            Some(id) => {
                let mut map = sandbox_limits_states()
                    .lock()
                    .unwrap_or_else(|e| e.into_inner());
                let arc = map
                    .entry(id.clone())
                    .or_insert_with(|| Arc::new(Mutex::new(load_persisted_for(Some(&id)))))
                    .clone();
                Self::Sandbox(arc)
            }
        }
    }

    fn lock(&self) -> std::sync::LockResult<std::sync::MutexGuard<'_, LimitsState>> {
        match self {
            Self::Main(m) => m.lock(),
            Self::Sandbox(m) => m.lock(),
        }
    }
}

/// Đọc trạng thái đã lưu trong DB của đúng tài khoản (lần đầu dùng sau khi khởi động)
fn load_persisted_for(account: Option<&str>) -> LimitsState {
    let key = usage_state_key(account);
    let saved: PersistedUsage = crate::infra::store::get_app_setting(&key)
        .filter(|raw| !raw.is_empty())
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

/// Ghi trạng thái hiện tại vào DB theo đúng tài khoản. Gọi khi đang giữ khoá của tài khoản đó.
fn persist_for(account: Option<&str>, s: &LimitsState) {
    let saved = PersistedUsage {
        windows: s.windows.clone(),
        backoff_until_ms: s.backoff_until_ms,
        last_error: s.last_error.clone(),
        last_error_at_ms: s.last_error_at_ms,
    };
    if let Ok(raw) = serde_json::to_string(&saved) {
        crate::infra::store::set_app_setting(&usage_state_key(account), &raw);
    }
}

/// Xóa trạng thái usage của một tài khoản sandbox (RAM và DB `claude_usage_state@<id>`).
/// Gọi với `""` hoặc `"main"` là no-op để không bao giờ xóa nhầm trạng thái Main.
#[allow(dead_code)]
pub fn forget_limits_state(id: &str) {
    let Some(id) = norm_account(Some(id)) else {
        return;
    };
    if let Ok(mut map) = sandbox_limits_states().lock() {
        map.remove(&id);
    }
    crate::infra::store::set_app_setting(&usage_state_key(Some(&id)), "");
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

/// Ghi nhận `rate_limit_info` vào bộ nhớ và DB của tài khoản chính Main
pub fn ingest_rate_limit_info(info: &Value) {
    ingest_rate_limit_info_for(None, info);
}

/// Ghi nhận `rate_limit_info` vào bộ nhớ và DB của đúng tài khoản (`None` / `"main"` = Main, `Some(id)` = sandbox).
#[allow(dead_code)]
pub fn ingest_rate_limit_info_for(account: Option<&str>, info: &Value) {
    let norm = norm_account(account);
    let now_ms = chrono::Utc::now().timestamp_millis();
    let windows = windows_from_rate_limit_info(info, now_ms);
    if windows.is_empty() {
        return;
    }
    let slot = StateSlot::for_account(norm.as_deref());
    if let Ok(mut s) = slot.lock() {
        for w in windows {
            upsert_window(&mut s.windows, w);
        }
        persist_for(norm.as_deref(), &s);
    };
}

/// Xử lý sự kiện `rate_limit_event` trong stream-json của tài khoản chính Main
pub fn ingest_rate_limit_event(event: &Value) {
    ingest_rate_limit_event_for(None, event);
}

/// Xử lý sự kiện `rate_limit_event` trong stream-json cho đúng tài khoản (`None` / `"main"` = Main, `Some(id)` = sandbox).
#[allow(dead_code)]
pub fn ingest_rate_limit_event_for(account: Option<&str>, event: &Value) {
    if let Some(info) = event.get("rate_limit_info") {
        ingest_rate_limit_info_for(account, info);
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

/// Đã đến lúc lấy usage từ CLI cho tài khoản chính Main chưa.
/// Chỉ watcher nền dùng hàm này. Đường đọc quota không bao giờ chạy CLI.
pub fn usage_refresh_due() -> bool {
    usage_refresh_due_for(None)
}

/// Đã đến lúc lấy usage từ CLI cho đúng tài khoản (`None` / `"main"` = Main, `Some(id)` = sandbox) chưa.
pub fn usage_refresh_due_for(account: Option<&str>) -> bool {
    let slot = StateSlot::for_account(account);
    let Ok(s) = slot.lock() else {
        return false;
    };
    if chrono::Utc::now().timestamp_millis() < s.backoff_until_ms {
        return false;
    }
    !s.usage_fetched_at
        .is_some_and(|t| t.elapsed() < USAGE_REFRESH_EVERY)
}

/// Lấy usage từ CLI cho tài khoản chính Main ngay rồi ghi state và DB.
pub fn refresh_usage_now() {
    refresh_usage_now_for(None);
}

/// Lấy usage từ CLI cho đúng tài khoản ngay rồi ghi state và DB (lượt chat gọi khi bắt đầu/kết thúc; watcher gọi khi đến hạn).
/// Không kiểm tra chu kỳ. Vẫn tôn trọng backoff (DB, còn hiệu lực sau restart) và bỏ qua khi chưa đăng nhập.
/// Không giữ lock khi chạy CLI.
pub fn refresh_usage_now_for(account: Option<&str>) {
    let norm = norm_account(account);
    let slot = StateSlot::for_account(norm.as_deref());
    if !claude_account_for(norm.as_deref()).0 {
        // Chưa đăng nhập: đánh dấu đã thử để watcher không hỏi `claude auth status` mỗi nhịp
        if let Ok(mut s) = slot.lock() {
            s.usage_fetched_at = Some(Instant::now());
        }
        return;
    }
    {
        let Ok(s) = slot.lock() else {
            return;
        };
        if chrono::Utc::now().timestamp_millis() < s.backoff_until_ms {
            return;
        }
    }
    let result = fetch_usage_for(norm.as_deref());
    let Ok(mut s) = slot.lock() else {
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
        Err(message) => {
            s.backoff_until_ms = now_ms + USAGE_ERROR_BACKOFF.as_millis() as i64;
            s.last_error = message;
            s.last_error_at_ms = now_ms;
        }
    }
    persist_for(norm.as_deref(), &s);
}

fn init_reports_unauthenticated(init: &Value) -> bool {
    init.get("tokenSource")
        .or_else(|| init.get("account").and_then(|a| a.get("tokenSource")))
        .and_then(Value::as_str)
        == Some("none")
}

/// `rate_limits` của `get_usage` cho tài khoản chính Main.
#[cfg(test)]
pub(super) fn fetch_usage() -> Result<Value, String> {
    fetch_usage_for(None)
}

/// `rate_limits` của `get_usage` (kênh điều khiển của CLI, cùng nguồn với `/usage` của Claude Code)
/// cho đúng tài khoản (`None` / `"main"` = Main, `Some(id)` = sandbox bọc bwrap qua `control::query_for`).
/// Không gọi model và không đọc token OAuth: CLI tự giữ đăng nhập và tự làm mới token.
pub(super) fn fetch_usage_for(account: Option<&str>) -> Result<Value, String> {
    let replies = super::control::query_for(account, &["get_usage"])?;
    // Spike S1 §6.1: kênh control trả `success` ngay cả khi chưa đăng nhập (`tokenSource: none`, `rate_limits: null`).
    if init_reports_unauthenticated(&replies.init) {
        return Err("Chưa đăng nhập Claude Code CLI".to_string());
    }
    let (_, reply) = replies
        .replies
        .into_iter()
        .next()
        .ok_or("CLI không trả lời get_usage")?;
    let response = reply?;
    response
        .get("rate_limits")
        .filter(|v| v.is_object())
        .cloned()
        .ok_or_else(|| "CLI không trả giới hạn sử dụng".to_string())
}

/// Danh sách model đầy đủ (`claude-cli:<base>[-<effort>]`) từ `initialize` của kênh điều khiển cho đúng tài khoản.
/// Dùng cho `scanner::catalog` vì `mod control` là riêng tư trong `claude::code`.
/// Khi chưa đăng nhập (`tokenSource: none`), trả lỗi thay vì danh sách giả.
pub fn fetch_claude_models_for(account: Option<&str>) -> Result<Vec<String>, String> {
    let norm = norm_account(account);
    let replies = super::control::query_for(norm.as_deref(), &[])?;
    if init_reports_unauthenticated(&replies.init) {
        return Err("Chưa đăng nhập Claude Code CLI".to_string());
    }
    let base = super::cli::parse_init_model_ids(&replies.init);
    if base.is_empty() {
        return Err("CLI trả danh sách model rỗng".to_string());
    }
    let levels = super::cli::effort_levels_for(norm.as_deref());
    let mut ids = Vec::new();
    for model in base {
        if levels.is_empty() {
            ids.push(format!("claude-cli:{model}"));
        } else {
            for level in &levels {
                ids.push(format!("claude-cli:{model}-{level}"));
            }
        }
    }
    Ok(ids)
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

/// Claude Code CLI tài khoản chính đã đăng nhập chưa, và gói (ví dụ "pro").
pub fn claude_account() -> (bool, String) {
    claude_account_for(None)
}

/// Claude Code CLI của tài khoản `account` (`None` / `"main"` = Main, `Some(id)` = sandbox) đã đăng nhập chưa, và gói.
pub fn claude_account_for(account: Option<&str>) -> (bool, String) {
    // Hỏi `claude auth status --json` qua cache chung của `claude_auth` để không spawn CLI mỗi lần.
    match crate::claude_auth::cli_auth_status_for(account) {
        Ok(info) if info.logged_in => (true, info.subscription_type),
        _ => (false, String::new()),
    }
}

/// Limit Claude Code CLI tài khoản chính dưới dạng `ModelQuotaGroup`.
pub fn fetch_limit_group() -> Option<ModelQuotaGroup> {
    fetch_limit_group_for(None)
}

/// Limit Claude Code CLI của đúng tài khoản (`None` / `"main"` = Main, `Some(id)` = sandbox) dưới dạng `ModelQuotaGroup`.
/// Dữ liệu gộp từ hai nguồn đã lưu: sự kiện `rate_limit_event` của các lượt chat và `get_usage` của CLI
/// (ghi bởi `refresh_usage_now_for`). Chỉ đọc state, không chạy CLI.
/// Với tài khoản sandbox: chưa đăng nhập thì luôn trả `None` (không trả quota của tài khoản đã đăng xuất).
pub fn fetch_limit_group_for(account: Option<&str>) -> Option<ModelQuotaGroup> {
    let norm = norm_account(account);
    let (logged_in, plan) = claude_account_for(norm.as_deref());
    if norm.is_some() && !logged_in {
        return None;
    }
    let slot = StateSlot::for_account(norm.as_deref());
    let (windows, last_error) = match slot.lock() {
        Ok(s) => (s.windows.clone(), s.last_error.clone()),
        Err(_) => (Vec::new(), String::new()),
    };
    if !logged_in && windows.is_empty() {
        return None;
    }
    let mut group = build_limit_group(&windows, &plan, chrono::Utc::now());
    if group.buckets.is_empty() {
        group.description = if !logged_in {
            "Claude Code CLI chưa đăng nhập".to_string()
        } else if !last_error.is_empty() {
            last_error
        } else {
            "Chưa có dữ liệu limit — hãy chạy một lượt Claude Code CLI để cập nhật".to_string()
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

    /// Lấy usage thật từ Claude Code CLI (không gọi model). Chạy: `cargo test live_ -- --ignored`
    #[test]
    #[ignore = "chạy Claude Code CLI thật"]
    fn live_usage_comes_from_cli_get_usage() {
        let usage = fetch_usage().expect("get_usage");
        eprintln!(
            "live rate_limits keys: {:?}",
            usage.as_object().map(|o| o.keys().collect::<Vec<_>>())
        );
        let windows = windows_from_usage(&usage, chrono::Utc::now().timestamp_millis());
        assert!(windows.iter().any(|w| w.key == "five_hour"));
    }

    #[test]
    fn usage_state_db_key_separates_main_and_sandbox_accounts() {
        assert_eq!(usage_state_key(None), "claude_usage_state");
        assert_eq!(usage_state_key(Some("")), "claude_usage_state");
        assert_eq!(usage_state_key(Some("   ")), "claude_usage_state");
        assert_eq!(usage_state_key(Some("main")), "claude_usage_state");
        assert_eq!(usage_state_key(Some("MAIN")), "claude_usage_state");
        assert_eq!(
            usage_state_key(Some("sb-0123456789ab")),
            "claude_usage_state@sb-0123456789ab"
        );
        assert_eq!(
            usage_state_key(Some(" sb-aaaaaaaaaaaa ")),
            "claude_usage_state@sb-aaaaaaaaaaaa"
        );
    }

    #[test]
    fn rate_limit_event_routes_to_matching_account_only() {
        let acc_a = format!("sb-qt-a-{}", std::process::id());
        let acc_b = format!("sb-qt-b-{}", std::process::id());
        forget_limits_state(&acc_a);
        forget_limits_state(&acc_b);

        let main_before = limits_state().lock().unwrap().windows.clone();

        let ev_a = serde_json::json!({
            "type": "rate_limit_event",
            "rate_limit_info": {
                "unifiedWindows": {
                    "five_hour": {"utilization": 0.42, "resetsAt": 4_102_444_800i64, "status": "allowed"}
                }
            }
        });
        let ev_b = serde_json::json!({
            "type": "rate_limit_event",
            "rate_limit_info": {
                "unifiedWindows": {
                    "five_hour": {"utilization": 0.87, "resetsAt": 4_102_444_800i64, "status": "allowed"}
                }
            }
        });

        ingest_rate_limit_event_for(Some(&acc_a), &ev_a);
        ingest_rate_limit_event_for(Some(&acc_b), &ev_b);

        let slot_a = StateSlot::for_account(Some(&acc_a));
        let slot_b = StateSlot::for_account(Some(&acc_b));
        let wa = slot_a.lock().unwrap().windows.clone();
        let wb = slot_b.lock().unwrap().windows.clone();
        let main_after = limits_state().lock().unwrap().windows.clone();

        assert_eq!(wa.len(), 1);
        assert!((wa[0].utilization - 42.0).abs() < 1e-9);
        assert_eq!(wb.len(), 1);
        assert!((wb[0].utilization - 87.0).abs() < 1e-9);
        assert_eq!(
            main_after, main_before,
            "sự kiện của sandbox không được ghi vào state của Main"
        );

        // Xóa state của A không ảnh hưởng B
        forget_limits_state(&acc_a);
        let slot_a_after = StateSlot::for_account(Some(&acc_a));
        assert!(slot_a_after.lock().unwrap().windows.is_empty());
        assert!((slot_b.lock().unwrap().windows[0].utilization - 87.0).abs() < 1e-9);

        forget_limits_state(&acc_a);
        forget_limits_state(&acc_b);
    }

    #[test]
    fn unauthenticated_control_init_is_detected() {
        let unauth = serde_json::json!({ "account": { "tokenSource": "none" }, "models": [] });
        assert!(init_reports_unauthenticated(&unauth));
        let top = serde_json::json!({ "tokenSource": "none" });
        assert!(init_reports_unauthenticated(&top));
        let auth = serde_json::json!({ "account": { "tokenSource": "claude.ai" } });
        assert!(!init_reports_unauthenticated(&auth));
    }
}
