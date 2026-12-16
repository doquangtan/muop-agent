//! Đăng nhập agy qua hub (RPC), không mở terminal. Giống extension Antigravity:
//! - `SwitchLoginToAuthCode {openBrowser: false}` trả `authUrl` (link Google OAuth). Nếu chưa có thì đọc
//!   `GetLoginSession` một lúc.
//! - Người dùng mở link, dán mã vào app: `SubmitLoginAuthCode {code}`. Trả `retryError` nếu mã sai.
//! - Vòng nền đọc `GetAuthStatus.authResult.hasValidAuth` đến khi đăng nhập xong, hoặc hết giờ.
//! - Hủy: `CancelLogin`.
//!
//! Lỗi khi bắt đầu thì `begin_login` (trong `mod.rs`) rơi về luồng terminal cũ.

use super::{
    login_stage_slot, publish, reset_login_state, set_login_url, sync_quotas, EXPIRED_MSG,
    LOGIN_TTL, SIGNED_OUT_BY_APP,
};
use crate::agy_hub::HubClient;
use serde_json::{json, Value};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread;
use std::time::{Duration, Instant};

const RPC_TIMEOUT: Duration = Duration::from_secs(30);
/// Số lần đọc `GetLoginSession` chờ link khi `SwitchLoginToAuthCode` chưa trả link
const LINK_POLLS: u32 = 15;
/// Chu kỳ kiểm tra đăng nhập xong
const CHECK_EVERY: Duration = Duration::from_secs(2);

/// Phiên đăng nhập qua hub đang chờ
struct Active {
    client: HubClient,
    cancel: Arc<AtomicBool>,
    started: Instant,
}

static ACTIVE: Mutex<Option<Active>> = Mutex::new(None);

fn active_lock() -> MutexGuard<'static, Option<Active>> {
    ACTIVE.lock().unwrap_or_else(|e| e.into_inner())
}

/// Có phiên đăng nhập qua hub đang chờ không
pub(super) fn active() -> bool {
    active_lock().is_some()
}

/// Lấy link đăng nhập từ hub: `SwitchLoginToAuthCode` trước, rồi `GetLoginSession` nếu chưa có link
fn fetch_link(client: &HubClient) -> Result<String, String> {
    let switched = client.call(
        "SwitchLoginToAuthCode",
        &json!({ "openBrowser": false }),
        RPC_TIMEOUT,
    )?;
    let mut url = auth_url(&switched);
    for _ in 0..LINK_POLLS {
        if !url.is_empty() {
            break;
        }
        thread::sleep(Duration::from_secs(1));
        let session = client.call("GetLoginSession", &json!({}), RPC_TIMEOUT)?;
        url = auth_url(&session);
    }
    if url.is_empty() {
        return Err("Hub agy chưa trả link đăng nhập. Thử lại sau.".to_string());
    }
    Ok(url)
}

fn auth_url(v: &Value) -> String {
    v.get("authUrl")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string()
}

/// Bắt đầu đăng nhập và trả về link Google. Nếu đang có phiên thì trả lại link đã có.
pub(super) fn start() -> Result<String, String> {
    if active() {
        return Ok(super::login_url_slot().clone());
    }
    let client = crate::agy_account::login_hub_client()?;
    let url = fetch_link(&client)?;
    let cancel = Arc::new(AtomicBool::new(false));
    *active_lock() = Some(Active {
        client: client.clone(),
        cancel: Arc::clone(&cancel),
        started: Instant::now(),
    });
    set_login_url(&url);
    *login_stage_slot() = "awaiting_token".to_string();
    publish("awaiting_token", false, "");
    thread::spawn(move || watch(client, cancel));
    Ok(url)
}

/// Kiểm tra đăng nhập xong đến khi có kết quả, bị hủy, hoặc quá giờ
fn watch(client: HubClient, cancel: Arc<AtomicBool>) {
    loop {
        thread::sleep(CHECK_EVERY);
        if cancel.load(Ordering::SeqCst) {
            return;
        }
        let started = match active_lock().as_ref() {
            Some(a) => a.started,
            None => return,
        };
        if started.elapsed() > LOGIN_TTL {
            if take_if_current(&cancel) {
                reset_login_state();
                publish("expired", false, EXPIRED_MSG);
            }
            return;
        }
        let valid = client
            .call("GetAuthStatus", &json!({}), RPC_TIMEOUT)
            .ok()
            .and_then(|v| {
                v.pointer("/authResult/hasValidAuth")
                    .and_then(Value::as_bool)
            })
            .unwrap_or(false);
        if valid {
            if take_if_current(&cancel) {
                finish_logged_in();
            }
            return;
        }
    }
}

/// Bỏ phiên nếu vẫn là phiên có `cancel` này. Trả về false nếu đã bị hủy hoặc thay thế.
fn take_if_current(cancel: &Arc<AtomicBool>) -> bool {
    let mut slot = active_lock();
    if slot
        .as_ref()
        .is_some_and(|a| Arc::ptr_eq(&a.cancel, cancel))
    {
        *slot = None;
        true
    } else {
        false
    }
}

/// Đăng nhập xong: cập nhật trạng thái như luồng terminal cũ (`end_login` với `LoggedIn`)
fn finish_logged_in() {
    reset_login_state();
    SIGNED_OUT_BY_APP.store(false, Ordering::SeqCst);
    // Watcher của tài khoản lấy email, gói và quota ngay sau khi đăng nhập xong
    crate::agy_account::on_login_changed(true);
    publish("logged_in", true, "");
    sync_quotas();
}

/// Gửi mã người dùng dán vào. Lỗi (mã sai, không có phiên) trả về để hiển thị.
pub(super) fn submit(raw: &str) -> Result<(), String> {
    let code = raw.trim();
    if code.is_empty() {
        return Err("Thiếu mã xác thực.".to_string());
    }
    if code.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return Err("Mã xác thực không được chứa khoảng trắng hoặc ký tự điều khiển.".to_string());
    }
    let client = active_lock()
        .as_ref()
        .map(|a| a.client.clone())
        .ok_or("Chưa có phiên đăng nhập đang chờ. Bấm Đăng nhập bằng Google trước.")?;
    let resp = client.call("SubmitLoginAuthCode", &json!({ "code": code }), RPC_TIMEOUT)?;
    if let Some(msg) = resp
        .get("retryError")
        .and_then(Value::as_str)
        .filter(|m| !m.trim().is_empty())
    {
        return Err(msg.to_string());
    }
    *login_stage_slot() = "verifying".to_string();
    publish("awaiting_token", false, "");
    Ok(())
}

/// Hủy phiên đăng nhập qua hub. Không có thì không làm gì.
pub(super) fn cancel() {
    let taken = active_lock().take();
    if let Some(active) = taken {
        active.cancel.store(true, Ordering::SeqCst);
        let _ = active.client.call("CancelLogin", &json!({}), RPC_TIMEOUT);
        reset_login_state();
        publish("cancelled", false, "");
    }
}
