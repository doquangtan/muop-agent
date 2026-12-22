//! Tự động gửi lại lượt chat khi CLI báo rate limit / hết quota.
//!
//! Luồng: lượt chat kết thúc với lỗi khớp `is_rate_limit_error` → `schedule` đọc cấu hình của
//! conversation (`conversation_retry_config`, mặc định nếu chưa đặt) → chọn thời điểm gửi lại →
//! một task nền chờ rồi gọi lại `start_chat_turn_attempt`. Thời điểm lấy theo thứ tự:
//! 1. `quota`: mốc reset muộn nhất của các cửa sổ quota đã hết (đọc từ quota của provider),
//!    cộng thêm `RESET_MARGIN_SECS`. Chỉ khi cấu hình bật `useQuotaReset`.
//! 2. `message`: thời gian CLI ghi trong thông điệp (`retry in 90s`, `retry-after`, epoch reset).
//! 3. `interval`: khoảng phút trong cấu hình.
//!
//! Lịch được đăng ký ngay (`Slot::Computing`) trước khi đọc quota, nên gửi tay trong lúc đó vẫn hủy
//! được lịch. Mỗi thay đổi phát `retry:update`. Gửi tin nhắn thủ công cho cùng conversation sẽ hủy lịch.

use crate::chat::AppState;
use crate::infra::store;
use crate::models::{
    ChatSendRequest, ModelQuotaGroup, PendingRetryDto, RetryConfigDto, RetryDecisionDto,
    RETRY_INTERVAL_MINUTES_MAX, RETRY_INTERVAL_MINUTES_MIN, RETRY_MAX_ATTEMPTS_LIMIT,
    RETRY_PROMPT_MAX_CHARS,
};
use chrono::{DateTime, Duration as ChronoDuration, Local, NaiveTime, TimeZone, Utc};
use regex::Regex;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

/// Chờ tối thiểu giữa hai lần gửi lại (tránh gọi liên tục khi thông điệp báo thời gian rất ngắn)
const MIN_DELAY_SECS: i64 = 15;
/// Trần cho thời gian chờ đọc từ thông điệp
const MAX_MESSAGE_DELAY_SECS: i64 = 6 * 3600;
/// Cộng thêm sau mốc reset để quota chắc chắn đã được cấp lại
const RESET_MARGIN_SECS: i64 = 60;

/// Lịch của một conversation: đang đọc quota (`Computing`) hoặc đang chờ (`Waiting`)
enum Slot {
    /// Đang đọc quota để tính giờ gửi lại (vẫn hủy được)
    Computing(u64),
    /// Đang chờ đến giờ
    Waiting(PendingRetry),
    /// Đã đến giờ, đang khởi tạo lượt chat (app hiện "Đang gửi lại…", không hủy được)
    Firing(PendingRetry),
}

/// Dạng lưu trong SQLite (`retry_waiting`) để lịch còn sau khi khởi động lại server
#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct StoredWaiting {
    request: ChatSendRequest,
    prompt: String,
    provider: String,
    reason: String,
    retry_at: String,
    attempt: u32,
    max_attempts: u32,
    wait_source: String,
    wait_detail: String,
    reset_at: Option<String>,
}

fn to_stored(r: &PendingRetry) -> StoredWaiting {
    StoredWaiting {
        request: r.request.clone(),
        prompt: r.prompt.clone(),
        provider: r.provider.clone(),
        reason: r.reason.clone(),
        retry_at: r.retry_at.to_rfc3339(),
        attempt: r.attempt,
        max_attempts: r.max_attempts,
        wait_source: r.wait_source.to_string(),
        wait_detail: r.wait_detail.clone(),
        reset_at: r.reset_at.map(|t| t.to_rfc3339()),
    }
}

fn static_source(s: &str) -> &'static str {
    match s {
        "quota" => "quota",
        "message" => "message",
        _ => "interval",
    }
}

fn from_stored(s: StoredWaiting, generation: u64) -> Option<PendingRetry> {
    let retry_at = DateTime::parse_from_rfc3339(&s.retry_at)
        .ok()?
        .with_timezone(&Utc);
    let reset_at = s
        .reset_at
        .as_deref()
        .and_then(|t| DateTime::parse_from_rfc3339(t).ok())
        .map(|t| t.with_timezone(&Utc));
    Some(PendingRetry {
        request: s.request,
        prompt: s.prompt,
        provider: s.provider,
        reason: s.reason,
        retry_at,
        attempt: s.attempt,
        max_attempts: s.max_attempts,
        wait_source: static_source(&s.wait_source),
        wait_detail: s.wait_detail,
        reset_at,
        generation,
    })
}

fn save_waiting(conversation_id: &str, r: &PendingRetry) {
    if let Ok(json) = serde_json::to_string(&to_stored(r)) {
        store::put_retry_waiting(conversation_id, &json);
    }
}

fn forget_waiting(conversation_id: &str) {
    store::delete_retry_waiting(conversation_id);
}

/// Lịch có thể hủy: đang tính giờ hoặc đang chờ. Đang gửi thì không hủy được (lượt đã được khởi tạo).
fn is_cancellable(slot: Option<&Slot>) -> bool {
    matches!(slot, Some(Slot::Computing(_)) | Some(Slot::Waiting(_)))
}

struct PendingRetry {
    /// Yêu cầu gốc của người dùng (nội dung và ảnh đính kèm)
    request: ChatSendRequest,
    /// Nội dung sẽ gửi khi đến giờ: cấu hình `prompt` nếu có, không thì là nội dung gốc
    prompt: String,
    provider: String,
    reason: String,
    retry_at: DateTime<Utc>,
    attempt: u32,
    max_attempts: u32,
    wait_source: &'static str,
    wait_detail: String,
    reset_at: Option<DateTime<Utc>>,
    /// Để task nền cũ không gửi lại khi lịch đã bị hủy hoặc thay thế
    generation: u64,
}

static RETRIES: OnceLock<Mutex<HashMap<String, Slot>>> = OnceLock::new();
static NEXT_GENERATION: AtomicU64 = AtomicU64::new(1);

fn retries() -> &'static Mutex<HashMap<String, Slot>> {
    RETRIES.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Thông điệp có phải lỗi giới hạn tốc độ / quota không.
/// Các chuỗi lấy từ thông điệp thật của Claude CLI và agy (`Usage limit reached`, `MODEL_CAPACITY_EXHAUSTED`...).
pub fn is_rate_limit_error(text: &str) -> bool {
    let lower = text.to_lowercase();
    const PATTERNS: [&str; 15] = [
        "rate limit",
        "rate_limit",
        "ratelimit",
        "resource_exhausted",
        "resource has been exhausted",
        "quota",
        "too many requests",
        "usage limit",
        "usage_limit",
        // Codex: `codexErrorInfo` = usageLimitExceeded (chuỗi viết liền, không có dấu cách hay gạch dưới)
        "usagelimit",
        "hit your limit",
        "out of extra usage",
        "overloaded",
        "model_capacity_exhausted",
        "model capacity",
    ];
    if PATTERNS.iter().any(|p| lower.contains(p)) {
        return true;
    }
    if Regex::new(r"(?i)\bhit your (?:\S+\s+){0,2}limit\b")
        .map(|re| re.is_match(text))
        .unwrap_or(false)
    {
        return true;
    }
    Regex::new(r"\b429\b")
        .map(|re| re.is_match(text))
        .unwrap_or(false)
}

/// Kiểm tra cấu hình trước khi lưu. Trả về thông báo lỗi tiếng Việt.
pub fn validate(cfg: &RetryConfigDto) -> Result<(), String> {
    if cfg.max_attempts > RETRY_MAX_ATTEMPTS_LIMIT {
        return Err(format!(
            "Số lần gửi lại tối đa là {RETRY_MAX_ATTEMPTS_LIMIT}"
        ));
    }
    if !(RETRY_INTERVAL_MINUTES_MIN..=RETRY_INTERVAL_MINUTES_MAX).contains(&cfg.interval_minutes) {
        return Err(format!(
            "Khoảng chờ phải từ {RETRY_INTERVAL_MINUTES_MIN} đến {RETRY_INTERVAL_MINUTES_MAX} phút"
        ));
    }
    if cfg.prompt.chars().count() > RETRY_PROMPT_MAX_CHARS {
        return Err(format!(
            "Nội dung gửi lại tối đa {RETRY_PROMPT_MAX_CHARS} ký tự"
        ));
    }
    Ok(())
}

/// Nội dung sẽ gửi khi đến giờ: prompt trong cấu hình, rỗng thì dùng nội dung gốc
fn effective_prompt(cfg: &RetryConfigDto, original: &str) -> String {
    let custom = cfg.prompt.trim();
    if custom.is_empty() {
        original.to_string()
    } else {
        custom.to_string()
    }
}

/// Thời gian chờ đọc được trong thông điệp: `retry in 30s`, `retry-after: 120`, epoch reset,
/// hoặc giờ reset kiểu Claude (`resets 2:30am (Asia/Ho_Chi_Minh)`). Không đọc được thì `None`.
/// Kết quả được giới hạn trong [MIN, MAX].
fn message_delay(text: &str, now: DateTime<Utc>) -> Option<ChronoDuration> {
    relative_delay_secs(text)
        .or_else(|| epoch_delay_secs(text, now))
        .or_else(|| reset_clock_delay_secs(text, now))
        .map(|secs| ChronoDuration::seconds(secs.clamp(MIN_DELAY_SECS, MAX_MESSAGE_DELAY_SECS)))
}

fn relative_delay_secs(text: &str) -> Option<i64> {
    let re = Regex::new(
        r"(?i)retry[ _-]?(?:in|after)\W{0,3}(\d+)\s*(ms|s|secs?|seconds?|m|mins?|minutes?)?",
    )
    .ok()?;
    let caps = re.captures(text)?;
    let value: i64 = caps.get(1)?.as_str().parse().ok()?;
    let unit = caps
        .get(2)
        .map(|m| m.as_str().to_lowercase())
        .unwrap_or_default();
    Some(match unit.as_str() {
        "ms" => value / 1000,
        "m" | "min" | "mins" | "minute" | "minutes" => value * 60,
        _ => value,
    })
}

fn epoch_delay_secs(text: &str, now: DateTime<Utc>) -> Option<i64> {
    let re = Regex::new(r"\b(1[0-9]{9})\b").ok()?;
    let epoch: i64 = re.captures(text)?.get(1)?.as_str().parse().ok()?;
    let delta = epoch - now.timestamp();
    (delta > 0).then_some(delta)
}

/// Đọc giờ reset dạng `resets 2:30am (Asia/Ho_Chi_Minh)` / `resets 3pm` / `resets 14:30`.
/// Trả về số giây từ `now` tới mốc reset tiếp theo cộng [`RESET_MARGIN_SECS`].
fn reset_clock_delay_secs(text: &str, now: DateTime<Utc>) -> Option<i64> {
    let re =
        Regex::new(r"(?i)\bresets\s+(\d{1,2})(?::(\d{2}))?\s*(am|pm)?(?:\s*\(([^)]+)\))?").ok()?;
    let caps = re.captures(text)?;
    let raw_hour: u32 = caps.get(1)?.as_str().parse().ok()?;
    let minute: u32 = caps
        .get(2)
        .and_then(|m| m.as_str().parse().ok())
        .unwrap_or(0);
    if minute >= 60 {
        return None;
    }
    let hour = match caps.get(3).map(|m| m.as_str().to_lowercase()).as_deref() {
        Some("am") => {
            if !(1..=12).contains(&raw_hour) {
                return None;
            }
            if raw_hour == 12 {
                0
            } else {
                raw_hour
            }
        }
        Some("pm") => {
            if !(1..=12).contains(&raw_hour) {
                return None;
            }
            if raw_hour == 12 {
                12
            } else {
                raw_hour + 12
            }
        }
        _ => {
            if raw_hour >= 24 {
                return None;
            }
            raw_hour
        }
    };
    let time = NaiveTime::from_hms_opt(hour, minute, 0)?;
    let is_utc = caps
        .get(4)
        .is_some_and(|m| m.as_str().trim().eq_ignore_ascii_case("utc"));
    let target = if is_utc {
        let today = now.date_naive();
        let candidate = Utc.from_utc_datetime(&today.and_time(time));
        if candidate > now {
            candidate
        } else {
            Utc.from_utc_datetime(&today.succ_opt()?.and_time(time))
        }
    } else {
        let now_local = now.with_timezone(&Local);
        let today = now_local.date_naive();
        let candidate = Local
            .from_local_datetime(&today.and_time(time))
            .earliest()
            .filter(|dt| *dt > now_local)
            .or_else(|| {
                today
                    .succ_opt()
                    .and_then(|d| Local.from_local_datetime(&d.and_time(time)).earliest())
            })?;
        candidate.with_timezone(&Utc)
    };
    let delta = (target - now).num_seconds();
    (delta > 0).then_some(delta + RESET_MARGIN_SECS)
}

/// Quota agy có nhóm theo họ model (Gemini; Claude và GPT). Trả về từ khóa để chọn nhóm khớp model.
pub(crate) fn agy_family_keywords(model: &str) -> Vec<&'static str> {
    let mut out = Vec::new();
    if model.contains("gemini") {
        out.push("gemini");
    }
    if model.contains("claude") {
        out.push("claude");
    }
    if model.contains("gpt") {
        out.push("gpt");
    }
    out
}

/// Cửa sổ Claude chỉ áp dụng cho model tương ứng (Sonnet/Opus/model cụ thể), các cửa sổ còn lại áp dụng cho mọi model.
fn claude_window_applies(bucket_id: &str, model_lower: &str) -> bool {
    match bucket_id {
        "seven_day_sonnet" => model_lower.contains("sonnet"),
        "seven_day_opus" => model_lower.contains("opus"),
        other => match other.strip_prefix("model:") {
            Some(name) if !name.is_empty() => model_lower.contains(&name.to_lowercase()),
            _ => true,
        },
    }
}

/// Mốc reset muộn nhất trong các cửa sổ đã hết quota (còn sau `now`) của provider, kèm tên cửa sổ.
/// Mọi cửa sổ đã hết đều phải reset thì lượt mới chạy được, nên lấy mốc muộn nhất.
/// `provider` là `claude-cli` hoặc `agy` (xem `chat::args::provider_source`).
pub(crate) fn quota_reset(
    groups: &[ModelQuotaGroup],
    provider: &str,
    model: &str,
    now: DateTime<Utc>,
) -> Option<(DateTime<Utc>, String)> {
    let model_lower = model.to_lowercase();
    let is_agy = provider == "agy";
    let candidates: Vec<&ModelQuotaGroup> = if is_agy {
        let keywords = agy_family_keywords(&model_lower);
        let matched: Vec<&ModelQuotaGroup> = groups
            .iter()
            .filter(|g| {
                let name = g.display_name.to_lowercase();
                keywords.iter().any(|k| name.contains(k))
            })
            .collect();
        if matched.is_empty() {
            groups.iter().collect()
        } else {
            matched
        }
    } else {
        groups.iter().collect()
    };

    let mut best: Option<(DateTime<Utc>, String)> = None;
    for group in candidates {
        for bucket in &group.buckets {
            if bucket.remaining_fraction > 0.0 || bucket.reset_time.trim().is_empty() {
                continue;
            }
            if !is_agy && !claude_window_applies(&bucket.bucket_id, &model_lower) {
                continue;
            }
            let Ok(reset) = DateTime::parse_from_rfc3339(bucket.reset_time.trim()) else {
                continue;
            };
            let reset = reset.with_timezone(&Utc);
            if reset <= now {
                continue;
            }
            if best.as_ref().map_or(true, |(t, _)| reset > *t) {
                best = Some((reset, bucket.display_name.clone()));
            }
        }
    }
    best
}

/// Kết quả chọn thời điểm gửi lại
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct WaitPlan {
    pub retry_at: DateTime<Utc>,
    pub source: &'static str,
    pub detail: String,
    pub reset_at: Option<DateTime<Utc>>,
}

/// Chọn thời điểm gửi lại theo cấu hình. `groups` là quota của provider (chỉ cần khi `use_quota_reset`).
pub(crate) fn plan_wait(
    cfg: &RetryConfigDto,
    provider: &str,
    model: &str,
    reason: &str,
    now: DateTime<Utc>,
    groups: &[ModelQuotaGroup],
) -> WaitPlan {
    if cfg.use_quota_reset {
        if let Some((reset_at, window)) = quota_reset(groups, provider, model, now) {
            return WaitPlan {
                retry_at: reset_at + ChronoDuration::seconds(RESET_MARGIN_SECS),
                source: "quota",
                detail: format!("Chờ reset quota · {window}"),
                reset_at: Some(reset_at),
            };
        }
        if let Some(delay) = message_delay(reason, now) {
            return WaitPlan {
                retry_at: now + delay,
                source: "message",
                detail: "Theo thời gian CLI báo".to_string(),
                reset_at: None,
            };
        }
    }
    let minutes = i64::from(cfg.interval_minutes.max(RETRY_INTERVAL_MINUTES_MIN));
    WaitPlan {
        retry_at: now + ChronoDuration::minutes(minutes),
        source: "interval",
        detail: format!("Chờ {minutes} phút (theo cấu hình)"),
        reset_at: None,
    }
}

/// Quota của provider để chọn thời điểm reset. Đọc trong luồng chặn vì có thể gọi HTTP.
fn quota_groups_for(provider: &str) -> Vec<ModelQuotaGroup> {
    // Codex chưa có snapshot hạn mức trong server: không dùng hạn mức của provider khác (Claude).
    // Thời điểm gửi lại lấy từ thông điệp lỗi hoặc khoảng chờ cấu hình.
    if provider == super::CODEX_SOURCE {
        return Vec::new();
    }
    let report = if provider == "agy" {
        // Không mở TUI: chỉ dùng snapshot đã lưu của server
        crate::scanner::agy_quota_report(false)
    } else {
        crate::scanner::claude_quota_report()
    };
    report.groups
}

/// Xử lý lượt bị giới hạn. Auto retry bật: xếp lịch gửi lại. Tắt (mặc định): lưu quyết định
/// để app hỏi người dùng (`decisions`), không hẹn giờ. `attempt` là lần gửi lại thứ mấy
/// (1 = lần đầu sau lượt bị giới hạn).
pub fn schedule(
    state: &AppState,
    request: ChatSendRequest,
    provider: &str,
    reason: &str,
    attempt: u32,
) {
    schedule_inner(state, request, provider, reason, attempt, false);
}

/// Kết quả quyết định cho một lượt bị giới hạn
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ScheduleDecision {
    /// Hẹn giờ gửi lại tự động
    Schedule,
    /// Hỏi người dùng (lưu `RetryDecisionDto`)
    Ask,
}

/// Auto retry có tự hẹn giờ không. Người dùng đã xác nhận (`confirmed`) thì luôn hẹn, bất kể
/// cấu hình. Auto retry tắt, hoặc đã dùng hết số lần tự gửi lại (`attempt > max_attempts`) thì
/// không tự hẹn: phải hỏi người dùng. Trước đây trường hợp hết số lần bị bỏ im lặng.
pub(crate) fn decide_schedule(
    enabled: bool,
    confirmed: bool,
    attempt: u32,
    max_attempts: u32,
) -> ScheduleDecision {
    if confirmed {
        return ScheduleDecision::Schedule;
    }
    if enabled && attempt <= max_attempts {
        ScheduleDecision::Schedule
    } else {
        ScheduleDecision::Ask
    }
}

/// Khi người dùng bật "lần sau tự động" mà số lần tự gửi lại còn quá thấp, nâng lên mức này
/// (khớp mặc định của cấu hình) để auto retry thực sự tự chạy được nhiều lần.
const AUTO_RETRY_MIN_ATTEMPTS: u32 = 8;

/// Dữ liệu để tính giờ gửi lại của một lượt bị giới hạn
struct ComputeInput {
    request: ChatSendRequest,
    provider: String,
    reason: String,
    attempt: u32,
}

/// Đăng ký lịch ở trạng thái `Computing` ngay (để hủy được trong lúc đọc quota). Trả về thế hệ.
fn begin_compute(conversation_id: &str) -> u64 {
    let generation = NEXT_GENERATION.fetch_add(1, Ordering::SeqCst);
    if let Ok(mut map) = retries().lock() {
        map.insert(conversation_id.to_string(), Slot::Computing(generation));
    }
    generation
}

/// Tính giờ gửi lại rồi chuyển lịch sang `Waiting` (lưu DB). `None` nếu lịch đã bị hủy hoặc thay trong lúc tính.
async fn finish_compute(
    state: &AppState,
    generation: u64,
    input: ComputeInput,
    cfg: &RetryConfigDto,
) -> Option<(DateTime<Utc>, PendingRetryDto)> {
    let cid = input.request.conversation_id.trim().to_string();
    let groups = if cfg.use_quota_reset {
        let provider = input.provider.clone();
        tokio::task::spawn_blocking(move || quota_groups_for(&provider))
            .await
            .unwrap_or_default()
    } else {
        Vec::new()
    };
    let now = Utc::now();
    let plan = plan_wait(
        cfg,
        &input.provider,
        &input.request.model,
        &input.reason,
        now,
        &groups,
    );
    let record = PendingRetry {
        prompt: effective_prompt(cfg, &input.request.prompt),
        provider: input.provider,
        reason: input.reason,
        retry_at: plan.retry_at,
        attempt: input.attempt,
        max_attempts: cfg.max_attempts,
        wait_source: plan.source,
        wait_detail: plan.detail,
        reset_at: plan.reset_at,
        generation,
        request: input.request,
    };
    let dto = dto_of(&cid, &record, false);
    let retry_at = record.retry_at;
    let registered = match retries().lock() {
        Ok(mut map) => {
            if matches!(map.get(&cid), Some(Slot::Computing(g)) if *g == generation) {
                save_waiting(&cid, &record);
                map.insert(cid.clone(), Slot::Waiting(record));
                true
            } else {
                false
            }
        }
        Err(_) => false,
    };
    if !registered {
        return None;
    }
    emit_update(state);
    Some((retry_at, dto))
}

/// `confirmed`: người dùng đã chọn hẹn gửi lại, nên không cần auto retry bật.
fn schedule_inner(
    state: &AppState,
    request: ChatSendRequest,
    provider: &str,
    reason: &str,
    attempt: u32,
    confirmed: bool,
) {
    let conversation_id = request.conversation_id.trim().to_string();
    if conversation_id.is_empty() {
        return;
    }
    let cfg =
        store::conversation_retry_config(&conversation_id).unwrap_or_else(|| RetryConfigDto {
            conversation_id: conversation_id.clone(),
            ..RetryConfigDto::default()
        });
    if decide_schedule(cfg.enabled, confirmed, attempt, cfg.max_attempts) == ScheduleDecision::Ask {
        ask_user(state, request, provider, reason, attempt, cfg.max_attempts);
        return;
    }

    let generation = begin_compute(&conversation_id);
    let state = state.clone();
    let input = ComputeInput {
        request,
        provider: provider.to_string(),
        reason: reason.to_string(),
        attempt,
    };
    tokio::spawn(async move {
        let Some((retry_at, _)) = finish_compute(&state, generation, input, &cfg).await else {
            return;
        };
        wait_then_fire(state, conversation_id, generation, retry_at).await;
    });
}

/// Ngủ đến giờ rồi gửi lại (nếu lịch vẫn đúng thế hệ)
async fn wait_then_fire(
    state: AppState,
    conversation_id: String,
    generation: u64,
    retry_at: DateTime<Utc>,
) {
    let delay = (retry_at - Utc::now()).to_std().unwrap_or_default();
    tokio::time::sleep(delay).await;
    fire(state, conversation_id, generation).await;
}

/// Lấy lịch đang chờ ra khỏi bảng nếu vẫn đúng thế hệ `generation`
fn take_waiting(conversation_id: &str, generation: u64) -> Option<PendingRetry> {
    let mut map = retries().lock().ok()?;
    match map.get(conversation_id) {
        Some(Slot::Waiting(r)) if r.generation == generation => match map.remove(conversation_id) {
            Some(Slot::Waiting(r)) => Some(r),
            _ => None,
        },
        _ => None,
    }
}

/// Bỏ trạng thái đang gửi của lịch (nếu vẫn đúng thế hệ)
fn clear_firing(conversation_id: &str, generation: u64) {
    if let Ok(mut map) = retries().lock() {
        if matches!(map.get(conversation_id), Some(Slot::Firing(r)) if r.generation == generation) {
            map.remove(conversation_id);
        }
    }
}

async fn fire(state: AppState, conversation_id: String, generation: u64) {
    let Some(pending) = take_waiting(&conversation_id, generation) else {
        return;
    };
    forget_waiting(&conversation_id);

    let mut request = pending.request.clone();
    request.conversation_id = conversation_id.clone();
    request.prompt = pending.prompt.clone();
    let attempt = pending.attempt;
    let provider = pending.provider.clone();
    let original = pending.request.clone();
    // Đang gửi: giữ lịch ở trạng thái Firing để app hiện "Đang gửi lại…" tới khi lượt được khởi tạo
    if let Ok(mut map) = retries().lock() {
        map.insert(conversation_id.clone(), Slot::Firing(pending));
    }
    emit_update(&state);

    let res = super::handoff::send_routed_attempt(state.clone(), request, attempt).await;
    clear_firing(&conversation_id, generation);
    emit_update(&state);
    state.broadcast_session_update(&res.conversation_id);
    if !res.ok && is_rate_limit_error(&res.error) {
        // Lịch kế tiếp vẫn dùng nội dung gốc; nội dung cấu hình được áp dụng lại khi xếp lịch
        schedule(&state, original, &provider, &res.error, attempt + 1);
    }
}

/// Lưu quyết định chờ người dùng xác nhận và báo app.
fn ask_user(
    state: &AppState,
    request: ChatSendRequest,
    provider: &str,
    reason: &str,
    attempt: u32,
    max_attempts: u32,
) {
    let dto = RetryDecisionDto {
        conversation_id: request.conversation_id.trim().to_string(),
        provider: provider.to_string(),
        reason: reason.to_string(),
        attempt,
        max_attempts,
        created_at: Utc::now().to_rfc3339(),
    };
    if store::set_retry_decision(&dto, &request) {
        emit_decision_update(state);
    }
}

/// Người dùng chọn hẹn gửi lại lượt bị giới hạn. `auto_retry` bật tự động cho các lần sau
/// (lưu vào cấu hình của conversation). Trả về lịch đã được tính giờ để app hiện ngay, không cần chờ event.
pub async fn confirm(
    state: &AppState,
    conversation_id: &str,
    auto_retry: bool,
) -> Result<PendingRetryDto, String> {
    let cid = conversation_id.trim();
    let (decision, mut request) = store::get_retry_decision(cid)
        .ok_or_else(|| "Không còn lượt nào đang chờ xác nhận".to_string())?;
    // Nhận quyết định: nếu đã bị xác nhận/bỏ qua ở nơi khác thì dừng
    if !store::delete_retry_decision(cid) {
        return Err("Lượt này đã được xử lý".to_string());
    }
    emit_decision_update(state);
    if auto_retry {
        let mut cfg = store::conversation_retry_config(cid).unwrap_or_else(|| RetryConfigDto {
            conversation_id: cid.to_string(),
            ..RetryConfigDto::default()
        });
        cfg.enabled = true;
        cfg.max_attempts = cfg
            .max_attempts
            .max(AUTO_RETRY_MIN_ATTEMPTS)
            .max(decision.attempt)
            .min(RETRY_MAX_ATTEMPTS_LIMIT);
        if !store::set_conversation_retry_config(&cfg) {
            return Err("Không lưu được cấu hình tự gửi lại".to_string());
        }
    }
    let cfg = store::conversation_retry_config(cid).unwrap_or_else(|| RetryConfigDto {
        conversation_id: cid.to_string(),
        ..RetryConfigDto::default()
    });
    request.conversation_id = cid.to_string();
    let generation = begin_compute(cid);
    let input = ComputeInput {
        request,
        provider: decision.provider.clone(),
        reason: decision.reason.clone(),
        attempt: decision.attempt,
    };
    let Some((retry_at, dto)) = finish_compute(state, generation, input, &cfg).await else {
        return Err("Lịch đã bị hủy trong lúc tính giờ gửi lại".to_string());
    };
    let st = state.clone();
    let owned = cid.to_string();
    tokio::spawn(async move {
        wait_then_fire(st, owned, generation, retry_at).await;
    });
    Ok(dto)
}

/// Bỏ qua quyết định chờ xác nhận. `false` nếu không có quyết định nào.
pub fn dismiss(state: &AppState, conversation_id: &str) -> bool {
    let removed = store::delete_retry_decision(conversation_id.trim());
    if removed {
        emit_decision_update(state);
    }
    removed
}

/// Danh sách quyết định đang chờ xác nhận, dùng cho `retry:decision:update`
pub fn decisions() -> Vec<RetryDecisionDto> {
    store::list_retry_decisions()
}

pub fn emit_decision_update(state: &AppState) {
    if let Ok(val) = serde_json::to_value(decisions()) {
        if let Some(ns) = state.io.of("/") {
            let _ = ns.emit("retry:decision:update", &val);
        }
    }
}

/// Gửi ngay lịch đang chờ của conversation, không đợi hết giờ. Lượt chạy nền; kết quả đi qua
/// `session:update` như lượt thường. Trả về false khi không có lịch `Waiting` (chưa có, hoặc còn đọc quota).
/// Task ngủ của lịch cũ thức dậy sau đó không làm gì, vì `take_waiting` không còn thấy đúng thế hệ.
pub fn send_now(state: &AppState, conversation_id: &str) -> bool {
    let cid = conversation_id.trim().to_string();
    let Some(generation) = waiting_generation(&cid) else {
        return false;
    };
    tokio::spawn(fire(state.clone(), cid, generation));
    true
}

/// Thế hệ của lịch đang ở trạng thái `Waiting`, `None` nếu không có hoặc còn `Computing`
fn waiting_generation(conversation_id: &str) -> Option<u64> {
    let map = retries().lock().ok()?;
    match map.get(conversation_id) {
        Some(Slot::Waiting(r)) => Some(r.generation),
        _ => None,
    }
}

/// Áp dụng cấu hình vừa lưu cho lịch đang chờ: tắt thì hủy, đổi nội dung hoặc số lần thì cập nhật.
pub fn apply_config(state: &AppState, cfg: &RetryConfigDto) {
    let cid = cfg.conversation_id.trim();
    if cid.is_empty() {
        return;
    }
    let changed = retries()
        .lock()
        .ok()
        .map(|mut map| {
            let keep = match map.get_mut(cid) {
                None => return false,
                Some(Slot::Computing(_)) => cfg.enabled,
                // Đang gửi: không đổi gì nữa
                Some(Slot::Firing(_)) => true,
                Some(Slot::Waiting(r)) => {
                    let keep = cfg.enabled && r.attempt <= cfg.max_attempts;
                    if keep {
                        r.prompt = effective_prompt(cfg, &r.request.prompt);
                        r.max_attempts = cfg.max_attempts;
                        save_waiting(cid, r);
                    }
                    keep
                }
            };
            if !keep {
                map.remove(cid);
                forget_waiting(cid);
            }
            true
        })
        .unwrap_or(false);
    if changed {
        emit_update(state);
    }
}

/// Hủy lịch gửi lại (và quyết định chờ xác nhận) của một conversation.
/// Trả về true nếu đã hủy được lịch đang tính giờ hoặc đang chờ. Lịch đang gửi thì không hủy được.
pub fn cancel(state: &AppState, conversation_id: &str) -> bool {
    let cid = conversation_id.trim();
    let removed = retries()
        .lock()
        .ok()
        .map(|mut map| {
            if is_cancellable(map.get(cid)) {
                map.remove(cid).is_some()
            } else {
                false
            }
        })
        .unwrap_or(false);
    if removed {
        forget_waiting(cid);
        emit_update(state);
    }
    if store::delete_retry_decision(cid) {
        emit_decision_update(state);
    }
    removed
}

/// Danh sách lịch đang chờ hoặc đang gửi, dùng cho snapshot và event `retry:update`
pub fn list() -> Vec<PendingRetryDto> {
    let Ok(map) = retries().lock() else {
        return Vec::new();
    };
    let mut items: Vec<PendingRetryDto> = map
        .iter()
        .filter_map(|(cid, slot)| match slot {
            Slot::Waiting(r) => Some(dto_of(cid, r, false)),
            Slot::Firing(r) => Some(dto_of(cid, r, true)),
            Slot::Computing(_) => None,
        })
        .collect();
    items.sort_by(|a, b| a.retry_at.cmp(&b.retry_at));
    items
}

fn dto_of(conversation_id: &str, r: &PendingRetry, sending: bool) -> PendingRetryDto {
    PendingRetryDto {
        conversation_id: conversation_id.to_string(),
        provider: r.provider.clone(),
        reason: r.reason.clone(),
        retry_at: r.retry_at.to_rfc3339(),
        attempt: r.attempt,
        max_attempts: r.max_attempts,
        wait_source: r.wait_source.to_string(),
        wait_detail: r.wait_detail.clone(),
        reset_at: r.reset_at.map(|t| t.to_rfc3339()),
        sending,
    }
}

/// Lịch đang chờ của một conversation. App đọc khi mở conversation, không chờ event.
pub fn pending_for(conversation_id: &str) -> Option<PendingRetryDto> {
    list()
        .into_iter()
        .find(|r| r.conversation_id == conversation_id)
}

/// Quyết định chờ xác nhận của một conversation (lưu trong SQLite nên còn sau khi khởi động lại)
pub fn decision_for(conversation_id: &str) -> Option<RetryDecisionDto> {
    store::list_retry_decisions()
        .into_iter()
        .find(|d| d.conversation_id == conversation_id)
}

pub fn emit_update(state: &AppState) {
    if let Ok(val) = serde_json::to_value(list()) {
        if let Some(ns) = state.io.of("/") {
            let _ = ns.emit("retry:update", &val);
        }
    }
}

/// Khi khởi động: nạp lại các lịch đang chờ đã lưu. Lịch đã quá giờ thì gửi ngay.
pub fn resume_all(state: &AppState) {
    for (conversation_id, json) in store::list_retry_waiting() {
        let generation = NEXT_GENERATION.fetch_add(1, Ordering::SeqCst);
        let record = serde_json::from_str::<StoredWaiting>(&json)
            .ok()
            .and_then(|stored| from_stored(stored, generation));
        let Some(record) = record else {
            eprintln!("Lịch gửi lại của {conversation_id} không đọc được, bỏ qua");
            store::delete_retry_waiting(&conversation_id);
            continue;
        };
        let retry_at = record.retry_at;
        if let Ok(mut map) = retries().lock() {
            map.insert(conversation_id.clone(), Slot::Waiting(record));
        }
        let st = state.clone();
        tokio::spawn(async move {
            wait_then_fire(st, conversation_id, generation, retry_at).await;
        });
    }
    emit_update(state);
}

#[cfg(test)]
mod tests {
    use super::*;
    const RETRY_DEFAULT_MAX_ATTEMPTS_FOR_TEST: u32 = 8;

    fn at(secs: i64) -> DateTime<Utc> {
        Utc.timestamp_opt(secs, 0).unwrap()
    }

    fn bucket(
        id: &str,
        name: &str,
        remaining: f64,
        reset: &str,
    ) -> crate::models::ModelQuotaBucket {
        crate::models::ModelQuotaBucket {
            bucket_id: id.to_string(),
            display_name: name.to_string(),
            description: String::new(),
            window: "5h".to_string(),
            remaining_fraction: remaining,
            remaining_percent: remaining * 100.0,
            reset_time: reset.to_string(),
        }
    }

    fn group(name: &str, buckets: Vec<crate::models::ModelQuotaBucket>) -> ModelQuotaGroup {
        ModelQuotaGroup {
            display_name: name.to_string(),
            description: String::new(),
            buckets,
        }
    }

    const NOW: i64 = 1_700_000_000;

    #[test]
    fn detects_rate_limit_messages() {
        // Mã lỗi của Codex (`codexErrorInfo`) viết liền, không có dấu cách
        assert!(is_rate_limit_error("usageLimitExceeded"));
        assert!(is_rate_limit_error("Usage limit reached · resets 3pm"));
        assert!(is_rate_limit_error(
            "You've hit your 5-hour limit · resets 2:30am (Asia/Ho_Chi_Minh)"
        ));
        assert!(is_rate_limit_error(
            "You've hit your weekly limit · resets Dec 4, 1pm (Asia/Ho_Chi_Minh)"
        ));
        assert!(is_rate_limit_error("usage_limit_reached"));
        assert!(is_rate_limit_error("API Error: 429 Too Many Requests"));
        assert!(is_rate_limit_error("MODEL_CAPACITY_EXHAUSTED"));
        assert!(is_rate_limit_error(
            "Resource has been exhausted (e.g. check quota)."
        ));
        assert!(!is_rate_limit_error("Tool Bash failed: exit code 1"));
        assert!(!is_rate_limit_error("file 1429 not found"));
    }

    #[test]
    fn reads_relative_and_epoch_delays_from_message() {
        let now = at(NOW);
        assert_eq!(
            message_delay("please retry in 90s", now),
            Some(ChronoDuration::seconds(90))
        );
        assert_eq!(
            message_delay("retry-after: 120", now),
            Some(ChronoDuration::seconds(120))
        );
        assert_eq!(
            message_delay("retry in 2 minutes", now),
            Some(ChronoDuration::seconds(120))
        );
        assert_eq!(
            message_delay("Usage limit reached|1700003600", now),
            Some(ChronoDuration::seconds(3600))
        );
        assert_eq!(message_delay("rate limited", now), None);
        assert_eq!(
            message_delay("retry in 1s", now),
            Some(ChronoDuration::seconds(MIN_DELAY_SECS))
        );
        // `NOW` = 1_700_000_000 = 2023-11-14T22:13:20Z -> 11:30pm UTC là 4600s sau + 60s margin
        assert_eq!(
            message_delay("You've hit your 5-hour limit · resets 11:30pm (UTC)", now),
            Some(ChronoDuration::seconds(4600 + RESET_MARGIN_SECS))
        );
        // 2:30am UTC qua nửa đêm sang ngày hôm sau
        assert_eq!(
            message_delay("You've hit your 5-hour limit · resets 2:30am (UTC)", now),
            Some(ChronoDuration::seconds(15400 + RESET_MARGIN_SECS))
        );
        // Ngày cụ thể không bị hiểu nhầm thành giờ trong ngày
        assert_eq!(
            reset_clock_delay_secs("You've hit your weekly limit · resets Dec 4, 1pm", now),
            None
        );
    }

    #[test]
    fn quota_reset_picks_latest_exhausted_window() {
        let groups = vec![group(
            "Claude Code CLI",
            vec![
                bucket("five_hour", "Phiên 5 giờ", 0.0, "2023-11-14T23:00:00Z"),
                bucket("seven_day", "Tuần", 0.0, "2023-11-16T00:00:00Z"),
                bucket(
                    "seven_day_sonnet",
                    "Tuần Sonnet",
                    0.0,
                    "2023-11-20T00:00:00Z",
                ),
            ],
        )];
        // Tuần Sonnet không áp dụng cho model Haiku; cửa sổ tuần còn lại hết quota và reset muộn nhất
        let (reset, window) = quota_reset(
            &groups,
            "claude-cli",
            "claude-cli:claude-haiku-5-5",
            at(NOW),
        )
        .unwrap();
        assert_eq!(window, "Tuần");
        assert_eq!(reset.to_rfc3339(), "2023-11-16T00:00:00+00:00");

        // Với model Sonnet thì cửa sổ Sonnet mới là mốc muộn nhất
        let (_, window) = quota_reset(
            &groups,
            "claude-cli",
            "claude-cli:claude-sonnet-5-5",
            at(NOW),
        )
        .unwrap();
        assert_eq!(window, "Tuần Sonnet");
    }

    #[test]
    fn quota_reset_ignores_windows_with_quota_left_or_past_reset() {
        let groups = vec![group(
            "Claude Code CLI",
            vec![
                bucket("five_hour", "Phiên 5 giờ", 0.4, "2023-11-14T23:00:00Z"),
                bucket("seven_day", "Tuần", 0.0, "2023-11-13T00:00:00Z"),
            ],
        )];
        assert!(quota_reset(&groups, "claude-cli", "haiku", at(NOW)).is_none());
    }

    #[test]
    fn agy_quota_reset_uses_matching_family_group() {
        let groups = vec![
            group(
                "Gemini Pro",
                vec![bucket("g-5h", "5h", 0.0, "2023-11-14T23:30:00Z")],
            ),
            group(
                "Claude and GPT models",
                vec![bucket("3p-weekly", "Tuần", 0.0, "2023-11-18T00:00:00Z")],
            ),
        ];
        let (reset, window) =
            quota_reset(&groups, "agy", "agy:gemini-4-argon-low", at(NOW)).unwrap();
        assert_eq!(window, "5h");
        assert_eq!(reset.to_rfc3339(), "2023-11-14T23:30:00+00:00");
    }

    #[test]
    fn plan_prefers_quota_then_message_then_interval() {
        let exhausted = vec![group(
            "Claude Code CLI",
            vec![bucket(
                "five_hour",
                "Phiên 5 giờ",
                0.0,
                "2023-11-14T23:00:00Z",
            )],
        )];
        let cfg = RetryConfigDto {
            interval_minutes: 7,
            ..RetryConfigDto::default()
        };

        let quota = plan_wait(
            &cfg,
            "claude-cli",
            "haiku",
            "Usage limit reached",
            at(NOW),
            &exhausted,
        );
        assert_eq!(quota.source, "quota");
        assert_eq!(quota.detail, "Chờ reset quota · Phiên 5 giờ");
        assert_eq!(
            quota.retry_at,
            DateTime::parse_from_rfc3339("2023-11-14T23:01:00Z")
                .unwrap()
                .with_timezone(&Utc)
        );

        // Không có quota hết: dùng thời gian CLI báo
        let msg = plan_wait(&cfg, "claude-cli", "haiku", "retry in 90s", at(NOW), &[]);
        assert_eq!(msg.source, "message");
        assert_eq!(msg.retry_at, at(NOW + 90));

        // Không có gì: khoảng phút cấu hình
        let interval = plan_wait(&cfg, "claude-cli", "haiku", "rate limited", at(NOW), &[]);
        assert_eq!(interval.source, "interval");
        assert_eq!(interval.retry_at, at(NOW + 7 * 60));
    }

    #[test]
    fn plan_skips_quota_when_disabled() {
        let exhausted = vec![group(
            "Claude Code CLI",
            vec![bucket(
                "five_hour",
                "Phiên 5 giờ",
                0.0,
                "2023-11-14T23:00:00Z",
            )],
        )];
        let cfg = RetryConfigDto {
            use_quota_reset: false,
            interval_minutes: 3,
            ..RetryConfigDto::default()
        };
        let plan = plan_wait(
            &cfg,
            "claude-cli",
            "haiku",
            "retry in 90s",
            at(NOW),
            &exhausted,
        );
        assert_eq!(plan.source, "interval");
        assert_eq!(plan.retry_at, at(NOW + 180));
    }

    #[test]
    fn validate_limits_config_values() {
        assert!(validate(&RetryConfigDto::default()).is_ok());
        let too_many = RetryConfigDto {
            max_attempts: RETRY_MAX_ATTEMPTS_LIMIT + 1,
            ..RetryConfigDto::default()
        };
        assert!(validate(&too_many).is_err());
        let zero_interval = RetryConfigDto {
            interval_minutes: 0,
            ..RetryConfigDto::default()
        };
        assert!(validate(&zero_interval).is_err());
        let long_prompt = RetryConfigDto {
            prompt: "x".repeat(RETRY_PROMPT_MAX_CHARS + 1),
            ..RetryConfigDto::default()
        };
        assert!(validate(&long_prompt).is_err());
    }

    #[test]
    fn firing_and_missing_slots_are_not_cancellable() {
        // Đang gửi thì không hủy được; chưa có lịch cũng không có gì để hủy
        assert!(!is_cancellable(None));
        assert!(is_cancellable(Some(&Slot::Computing(3))));
    }

    #[test]
    fn stored_source_maps_to_known_values_only() {
        assert_eq!(static_source("quota"), "quota");
        assert_eq!(static_source("message"), "message");
        assert_eq!(static_source("anything else"), "interval");
    }

    #[test]
    fn send_now_needs_a_waiting_slot() {
        let cid = "send-now-test-conversation";
        assert_eq!(waiting_generation(cid), None);
        retries()
            .lock()
            .unwrap()
            .insert(cid.to_string(), Slot::Computing(7));
        // Đang đọc quota thì chưa có giờ để gửi, không được gửi ngay
        assert_eq!(waiting_generation(cid), None);
        retries().lock().unwrap().remove(cid);
    }

    #[test]
    fn decide_schedule_asks_when_auto_is_off_or_exhausted() {
        // Auto bật, còn lượt: tự hẹn
        assert_eq!(
            decide_schedule(true, false, 1, 8),
            ScheduleDecision::Schedule
        );
        assert_eq!(
            decide_schedule(true, false, 8, 8),
            ScheduleDecision::Schedule
        );
        // Auto bật nhưng đã hết số lần: hỏi (trước đây bỏ im lặng)
        assert_eq!(decide_schedule(true, false, 2, 1), ScheduleDecision::Ask);
        // Auto tắt (mặc định): hỏi
        assert_eq!(decide_schedule(false, false, 1, 8), ScheduleDecision::Ask);
        // Người dùng đã xác nhận: hẹn bất kể cấu hình
        assert_eq!(
            decide_schedule(false, true, 1, 8),
            ScheduleDecision::Schedule
        );
        assert_eq!(
            decide_schedule(false, true, 3, 1),
            ScheduleDecision::Schedule
        );
        // Max 0 (không gửi lại tự động): hỏi
        assert_eq!(decide_schedule(true, false, 1, 0), ScheduleDecision::Ask);
    }

    #[test]
    fn auto_retry_is_off_by_default() {
        // Mặc định tắt: rate limit thì hỏi người dùng, không tự hẹn giờ
        assert!(!RetryConfigDto::default().enabled);
        let parsed: RetryConfigDto =
            serde_json::from_str(r#"{"conversationId":"c1"}"#).expect("config JSON");
        assert!(!parsed.enabled);
        assert_eq!(parsed.max_attempts, RETRY_DEFAULT_MAX_ATTEMPTS_FOR_TEST);
    }

    #[test]
    fn custom_prompt_overrides_original_only_when_set() {
        let mut cfg = RetryConfigDto::default();
        assert_eq!(effective_prompt(&cfg, "viết tiếp"), "viết tiếp");
        cfg.prompt = "  tiếp tục  ".to_string();
        assert_eq!(effective_prompt(&cfg, "viết tiếp"), "tiếp tục");
    }
}
