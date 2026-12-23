//! Thông tin tài khoản agy (email, gói, quota) lưu vào DB, watcher nền cập nhật định kỳ.
//!
//! Mọi thông tin đi qua hub dùng chung của server (`hub.rs`), giống extension Antigravity: `GetUserStatus` (email),
//! `RetrieveUserQuotaSummary` (quota), `GetAuthStatus` (xác minh). Client chỉ đọc DB, không gọi hub hay API.
//! Đăng xuất: xóa dữ liệu trong DB và dừng hub. Đăng nhập lại: watcher lấy thông tin của tài khoản mới.

mod hub;

pub(crate) use hub::recorded_pids as recorded_hub_pids;
pub mod verification;

pub use verification::AgyVerificationRequired;

use crate::agy_hub::HubClient;
use crate::infra::store;
use crate::models::ModelQuotaGroup;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::{Duration, Instant};

/// Chu kỳ kiểm tra của watcher
const TICK: Duration = Duration::from_secs(5);
/// Lấy lại quota qua hub sau khoảng này (khi vẫn đăng nhập). Nhóm lấy limit qua API: 60 giây.
/// Hub đo quota theo lúc nó khởi động, nên mỗi lần làm mới cũng dựng lại hub tài khoản (xem `refresh`).
const LIMIT_REFRESH_EVERY: Duration = Duration::from_secs(60);
/// Sau lỗi thì chờ trước khi thử lại (ngắn để màn Tài khoản có dữ liệu sớm sau khi đăng nhập)
const RETRY_AFTER: Duration = Duration::from_secs(15);
/// Sau khi hub không khởi động được, chờ bấy lâu mới thử lại (watcher không bị chặn liên tục)
const HUB_RETRY_AFTER: Duration = RETRY_AFTER;
/// Yêu cầu lấy lại thông tin ngay (sau khi đăng nhập, hoặc khi server vừa khởi động)
static FORCE: AtomicBool = AtomicBool::new(true);

/// Thông tin tài khoản đã lưu
pub struct AccountSnapshot {
    pub email: String,
    pub plan: String,
    pub quota: Vec<ModelQuotaGroup>,
}

/// Thông tin tài khoản từ DB (không hỏi hub)
pub fn snapshot() -> Option<AccountSnapshot> {
    let row = store::load_agy_account()?;
    let quota = serde_json::from_str(&row.quota_json).unwrap_or_default();
    Some(AccountSnapshot {
        email: row.email,
        plan: row.plan,
        quota,
    })
}

/// Khởi động watcher nền. Gọi một lần khi khởi tạo socket.
pub fn start() {
    thread::spawn(watch);
}

/// Gọi khi trạng thái đăng nhập agy đổi. Dựng lại hub tài khoản, hub lượt chat dựng lại khi không còn lượt chờ
/// (không ngắt lượt hay câu hỏi đang chờ trả lời). Khi đăng nhập thì watcher lấy thông tin của tài khoản mới ở
/// lượt kế tiếp. KHÔNG xóa DB khi báo chưa đăng nhập: trạng thái tạm thời lúc khởi động (agy chưa sẵn sàng) từng
/// làm mất email và gói đã lưu. Xóa thông tin chỉ khi đăng xuất thành công (`clear_on_logout`).
pub fn on_login_changed(logged_in: bool) {
    hub::shutdown_account();
    hub::request_chat_restart();
    if logged_in {
        FORCE.store(true, Ordering::SeqCst);
    }
}

/// Xóa thông tin tài khoản đã lưu sau khi đăng xuất thành công
pub fn clear_on_logout() {
    verification::clear();
    store::clear_agy_account();
}

/// Thông tin yêu cầu xác minh tài khoản agy hiện hành (None nếu tài khoản bình thường)
pub fn verification_required() -> Option<AgyVerificationRequired> {
    verification::current()
}

/// Xóa trạng thái cần xác minh khi lượt chat agy vừa chạy thành công.
/// Đẩy `agy:auth:update` và `quotas:update` nếu trước đó đang có cảnh báo.
pub fn clear_verification_required() -> bool {
    if !verification::clear() {
        return false;
    }
    crate::scanner::clear_antigravity_quota_cache();
    request_refresh();
    crate::agy_auth::republish_logged_in();
    crate::agy_auth::push_quotas();
    true
}

/// Kiểm tra một lượt chat agy thất bại (hoặc không có câu trả lời) có phải do Google yêu cầu
/// xác minh tài khoản (`VALIDATION_REQUIRED` / Verification Required) không.
/// Nếu đúng: ghi nhận trạng thái toàn cục, lấy URL mới nhất từ Google/log, và phát sự kiện tới client.
pub fn detect_for_chat_turn(
    cid: &str,
    started_at: &str,
    raw_error: &str,
) -> Option<AgyVerificationRequired> {
    let since = chrono::DateTime::parse_from_rfc3339(started_at)
        .map(|dt| std::time::SystemTime::from(dt.with_timezone(&chrono::Utc)))
        .unwrap_or_else(|_| std::time::SystemTime::now());
    let mut detected = verification::parse_from_text(raw_error).or_else(|| {
        let target_cid = (!cid.is_empty()).then_some(cid);
        verification::find_recent_in_logs(since, target_cid)
    })?;

    if detected.url.is_empty() {
        if let Ok(Some(fresh)) = probe_hub_verification() {
            if !fresh.url.is_empty() {
                detected = fresh;
            }
        }
    }
    if detected.url.is_empty() {
        if let Some(from_logs) =
            verification::find_recent_in_logs(std::time::SystemTime::now(), None)
        {
            if !from_logs.url.is_empty() {
                detected.url = from_logs.url;
            }
        }
    }
    verification::set(detected);
    let stored = verification::current()?;
    crate::scanner::clear_antigravity_quota_cache();
    crate::agy_auth::republish_logged_in();
    crate::agy_auth::push_quotas();
    Some(stored)
}

/// Kiểm tra lại trạng thái xác minh tài khoản agy theo yêu cầu người dùng (sau khi đã mở link xác minh).
/// - `Ok(None)`: đã xác minh thành công (không còn lỗi `VALIDATION_REQUIRED`).
/// - `Ok(Some(info))`: vẫn cần xác minh, kèm URL mới nhất để người dùng mở lại.
/// - `Err(e)`: không kiểm tra được (mất mạng, chưa đăng nhập, lỗi hệ thống).
pub fn recheck_verification() -> Result<Option<AgyVerificationRequired>, String> {
    crate::scanner::clear_antigravity_quota_cache();
    match probe_hub_verification() {
        Ok(None) => {
            verification::clear();
            let _ = refresh();
            crate::scanner::clear_antigravity_quota_cache();
            crate::agy_auth::republish_logged_in();
            crate::agy_auth::push_quotas();
            Ok(None)
        }
        Ok(Some(info)) => {
            verification::set(info);
            let stored = verification::current();
            crate::scanner::clear_antigravity_quota_cache();
            crate::agy_auth::republish_logged_in();
            crate::agy_auth::push_quotas();
            Ok(stored)
        }
        Err(_) => match refresh() {
            Ok(()) => {
                verification::clear();
                crate::scanner::clear_antigravity_quota_cache();
                crate::agy_auth::republish_logged_in();
                crate::agy_auth::push_quotas();
                Ok(None)
            }
            Err(e) => {
                crate::scanner::clear_antigravity_quota_cache();
                crate::agy_auth::republish_logged_in();
                crate::agy_auth::push_quotas();
                if let Some(info) = verification::current() {
                    Ok(Some(info))
                } else {
                    Err(e)
                }
            }
        },
    }
}

fn watch() {
    let mut last_ok: Option<Instant> = None;
    let mut last_try: Option<Instant> = None;
    // Sau khi hub không khởi động được thì chờ tới mốc này mới thử lại (tránh chặn watcher 60 giây mỗi nhịp)
    let mut hub_retry_at: Option<Instant> = None;
    loop {
        thread::sleep(TICK);
        // Hub dùng chung: giữ sống khi đã đăng nhập, dựng lại nếu tiến trình hub đã chết. Hỏi đăng nhập qua ACP
        // (có cache) chứ không đọc trạng thái đã lưu: lúc khởi động trạng thái là "idle" tới khi `watch_status` chạy.
        if hub_retry_at.is_none_or(|t| Instant::now() >= t) {
            let signed_in = matches!(crate::agy_auth::status(), Ok(true));
            if signed_in {
                match hub::account_client() {
                    Ok(_) => hub_retry_at = None,
                    Err(e) => {
                        eprintln!("agy_account: hub chưa sẵn sàng: {e}");
                        hub_retry_at = Some(Instant::now() + HUB_RETRY_AFTER);
                    }
                }
            } else {
                hub_retry_at = Some(Instant::now() + HUB_RETRY_AFTER);
            }
        }
        if !crate::agy_auth::current().logged_in {
            continue;
        }
        let forced = FORCE.swap(false, Ordering::SeqCst);
        let fresh = last_ok.is_some_and(|t| t.elapsed() < LIMIT_REFRESH_EVERY);
        let retry_ok = last_try.is_none_or(|t| t.elapsed() >= RETRY_AFTER);
        if !(forced || (!fresh && retry_ok)) {
            continue;
        }
        last_try = Some(Instant::now());
        match refresh() {
            Ok(()) => {
                last_ok = Some(Instant::now());
                // Client tải lại email/gói và quota của tài khoản mới
                crate::agy_auth::republish_logged_in();
                crate::agy_auth::push_quotas();
            }
            Err(e) => {
                // Thử lại sau RETRY_AFTER (không đặt lại FORCE: nếu không sẽ thử lại mỗi nhịp và khởi động hub liên tục)
                eprintln!("agy_account: lấy thông tin tài khoản thất bại: {e}");
            }
        }
    }
}

/// Hub tài khoản (mở nếu chưa có): quota, email, quyền, context window. Lượt chat không dùng hub này.
/// `None` khi chưa đăng nhập hoặc hub không lên.
pub fn hub_client() -> Option<HubClient> {
    // Hỏi đăng nhập qua ACP (có cache), không đọc trạng thái đã lưu: lúc khởi động trạng thái đó chưa được cập nhật
    if !logged_in_for_hub() {
        return None;
    }
    hub::account_client().ok()
}

/// Hub lượt chat đang chạy (không mở hub mới). Dùng để hủy lượt hoặc câu hỏi đang chờ, khi hub đó còn giữ bước.
pub(crate) fn chat_hub_running() -> Option<HubClient> {
    hub::chat_client_running()
}

/// Hub nào đang chạy (ưu tiên hub lượt chat, rồi hub tài khoản). Dùng để hỏi trạng thái cascade:
/// mọi hub đọc được cascade đã lưu. Không mở hub mới.
pub(crate) fn any_hub_running() -> Option<HubClient> {
    hub::chat_client_running().or_else(hub::account_client_running)
}

/// Hub lượt chat (mở nếu chưa có). Chỉ dùng để bắt đầu lượt agy qua RPC Cascade. `None` khi chưa đăng nhập.
pub(crate) fn chat_hub_client() -> Option<HubClient> {
    if !logged_in_for_hub() {
        return None;
    }
    hub::chat_client().ok()
}

fn logged_in_for_hub() -> bool {
    !crate::infra::isolation::is_isolated() && matches!(crate::agy_auth::status(), Ok(true))
}

/// Client của hub tài khoản để đăng nhập qua RPC: không cần đang đăng nhập (hub được mở nếu chưa có)
pub(crate) fn login_hub_client() -> Result<HubClient, String> {
    if crate::infra::isolation::is_isolated() {
        return Err("Hub agy bị tắt trong chế độ cô lập.".into());
    }
    hub::account_client()
}

/// Lấy tài khoản và quota ngay (không chờ watcher), ghi DB. Dùng khi client cần quota mà DB chưa có.
pub fn refresh_now() -> Result<(), String> {
    refresh()
}

/// Yêu cầu watcher lấy lại thông tin tài khoản ở nhịp kế tiếp (khi màn Tài khoản thấy DB chưa có dữ liệu)
pub fn request_refresh() {
    FORCE.store(true, Ordering::SeqCst);
}

/// Lấy email, gói và quota rồi ghi DB, đều qua hub (như extension Antigravity):
/// - gói: ACP `authenticate` (native, chỉ để kiểm tra đăng nhập và lấy tên gói);
/// - email: RPC `GetUserStatus`;
/// - quota: RPC `RetrieveUserQuotaSummary` (có cả nhóm Gemini và Claude/GPT);
/// - xác minh tài khoản: RPC `GetAuthStatus` (`authResult.verificationRequired`).
/// Hub được dựng lại nếu đã sống quá `LIMIT_REFRESH_EVERY`, vì số quota của hub là số lúc nó khởi động.
fn refresh() -> Result<(), String> {
    if crate::infra::isolation::is_isolated() {
        return Err("Làm mới quota agy qua hub bị tắt trong chế độ cô lập.".into());
    }
    let state = crate::agy_auth::acp::account_state()?;
    if !state.logged_in {
        return Err("agy chưa đăng nhập".into());
    }
    let client = hub::account_fresh_client(LIMIT_REFRESH_EVERY)?;
    if let Some(info) = hub_verification(&client)? {
        // Tài khoản cần xác minh: ghi email và gói để màn Tài khoản hiện ngay, quota để trống
        let msg = info.display_message();
        verification::set(info);
        if let Some(email) = hub_email(&client) {
            let _ = save_account(&email, &state.tier, &[]);
        }
        crate::scanner::clear_antigravity_quota_cache();
        crate::agy_auth::republish_logged_in();
        crate::agy_auth::push_quotas();
        return Err(msg);
    }
    let email = hub_email(&client).ok_or("Chưa đọc được email tài khoản")?;
    // Lần đầu (hoặc đổi tài khoản): ghi email và gói trước để màn Tài khoản hiện ngay, quota để trống.
    // Làm mới cùng tài khoản thì giữ quota cũ trong lúc hub khởi động lại, không xóa để tránh báo lỗi nhấp nháy.
    let same_account =
        store::load_agy_account().is_some_and(|a| a.email == email && a.plan == state.tier);
    if !same_account {
        save_account(&email, &state.tier, &[])?;
    }
    match crate::scanner::call_retrieve_user_quota_summary(&client) {
        Some(quota) => {
            verification::clear();
            save_account(&email, &state.tier, &quota)
        }
        None => {
            // Không dùng số cũ khi lấy được số mới thất bại: xóa quota để báo lỗi thay vì hiện con số sai
            save_account(&email, &state.tier, &[])?;
            if let Some(info) =
                verification::find_recent_in_logs(std::time::SystemTime::now(), None)
            {
                let msg = info.display_message();
                verification::set(info);
                crate::scanner::clear_antigravity_quota_cache();
                crate::agy_auth::republish_logged_in();
                crate::agy_auth::push_quotas();
                return Err(msg);
            }
            Err("Hub chưa trả quota".into())
        }
    }
}

/// Email của tài khoản đang đăng nhập, từ `GetUserStatus` của hub
fn hub_email(client: &crate::agy_hub::HubClient) -> Option<String> {
    let v = client
        .call(
            "GetUserStatus",
            &serde_json::json!({}),
            Duration::from_secs(10),
        )
        .ok()?;
    v.pointer("/userStatus/email")
        .and_then(serde_json::Value::as_str)
        .filter(|e| !e.is_empty())
        .map(str::to_string)
}

/// Tài khoản có đang bị Google yêu cầu xác minh không, từ `GetAuthStatus` của hub
fn hub_verification(
    client: &crate::agy_hub::HubClient,
) -> Result<Option<AgyVerificationRequired>, String> {
    let v = client.call(
        "GetAuthStatus",
        &serde_json::json!({}),
        Duration::from_secs(10),
    )?;
    let Some(required) = v
        .pointer("/authResult/verificationRequired")
        .filter(|x| x.is_object())
    else {
        return Ok(None);
    };
    let url = required
        .get("verificationUrl")
        .and_then(serde_json::Value::as_str)
        .unwrap_or_default()
        .to_string();
    let message = v
        .pointer("/authResult/uiMessage")
        .and_then(serde_json::Value::as_str)
        .filter(|m| !m.is_empty())
        .unwrap_or("Tài khoản cần xác minh")
        .to_string();
    Ok(Some(AgyVerificationRequired {
        url,
        message,
        link_text: "Xác minh tài khoản".to_string(),
        detected_at: chrono::Utc::now().to_rfc3339(),
    }))
}

/// Kiểm tra xác minh qua hub (dùng khi không có URL từ lỗi của lượt chat)
fn probe_hub_verification() -> Result<Option<AgyVerificationRequired>, String> {
    let client = login_hub_client()?;
    hub_verification(&client)
}

fn save_account(email: &str, plan: &str, quota: &[ModelQuotaGroup]) -> Result<(), String> {
    let quota_json = serde_json::to_string(quota).unwrap_or_else(|_| "[]".to_string());
    if store::save_agy_account(email, plan, &quota_json) {
        Ok(())
    } else {
        Err("Không ghi được thông tin tài khoản vào DB".into())
    }
}

/// Đóng hub dùng chung khi server tắt (SIGTERM/Ctrl+C, nút Dừng, tray Thoát), để không để lại tiến trình agy.
/// Chặn luồng tới ~2 giây: gọi từ `spawn_blocking` hoặc ngay trước khi thoát.
pub fn shutdown_hub() {
    hub::shutdown();
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Chạy hub agy thật và đọc email, quota, trạng thái xác minh qua RPC (không ghi DB, không in email).
    /// Chạy: `cargo test live_ -- --ignored`
    #[test]
    #[ignore = "chạy hub agy thật"]
    fn live_hub_serves_email_quota_and_verification() {
        let client = hub::account_fresh_client(Duration::from_secs(300)).expect("khởi động hub");
        let email = hub_email(&client).expect("GetUserStatus có email");
        assert!(email.contains('@'));
        let quota = crate::scanner::call_retrieve_user_quota_summary(&client).expect("quota");
        eprintln!(
            "live quota groups: {:?}",
            quota
                .iter()
                .map(|g| g.display_name.clone())
                .collect::<Vec<_>>()
        );
        assert!(!quota.is_empty());
        let verification = hub_verification(&client).expect("GetAuthStatus");
        eprintln!("live verification required: {}", verification.is_some());
        hub::shutdown();
    }
}
