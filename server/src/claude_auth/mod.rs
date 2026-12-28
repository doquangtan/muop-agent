//! Đăng nhập / đăng xuất tài khoản Claude Code CLI (`claude`) theo từng tài khoản.
//!
//! - Tài khoản chính (`None` / rỗng / `"main"`): chạy trực tiếp trên host như cũ.
//! - Tài khoản sandbox (`Some(id)`): mọi lệnh CLI chạy qua `cli_sandbox::wrap_cli_command(CliKind::Claude, ..)`
//!   với HOME riêng; trạng thái đăng nhập, phiên PTY/RPC và cache tách biệt hoàn toàn theo `Option<String>`.
//! - Sự kiện `claude:auth:update` luôn có trường `accountId` (camelCase, rỗng = Main). Sự kiện của tài khoản
//!   sandbox không bao giờ làm thay đổi trạng thái/quota/model của tài khoản chính.

mod login;
mod rpc;
pub mod socket;

#[allow(unused_imports)]
pub use login::{
    cli_auth_status, cli_auth_status_for, cli_auth_status_fresh_for,
    refresh_cli_auth_status_if_stale, refresh_cli_auth_status_if_stale_for, ClaudeAuthInfo,
};

use crate::cli_sandbox::{self, CliKind};
use crate::models::ClaudeAuthEvent;
use serde::Serialize;
use socketioxide::SocketIo;
use std::collections::BTreeMap;
use std::sync::{Mutex, OnceLock};

/// Sự kiện trạng thái đăng nhập Claude gửi qua Socket.IO (`claude:auth:update` và ack `claude:auth:*`).
/// Bao bọc [`ClaudeAuthEvent`] và thêm trường `accountId` (camelCase, rỗng = Main).
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ClaudeAccountAuthEvent {
    #[serde(flatten)]
    pub event: ClaudeAuthEvent,
    /// Id tài khoản sandbox (rỗng = tài khoản chính Main)
    pub account_id: String,
}

/// Chuẩn hóa tham số `account_id`: `None`, chuỗi rỗng hoặc `"main"` → `None` (tài khoản chính Main).
pub fn normalize_account_id(raw: Option<&str>) -> Option<String> {
    raw.map(str::trim)
        .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("main"))
        .map(str::to_string)
}

/// Kiểm tra định dạng và sự tồn tại của tài khoản sandbox bằng hàm kiểm tra `exists_fn` (tách để test thuần).
fn validate_account_with(
    account_id: Option<&str>,
    exists_fn: impl FnOnce(&str) -> Result<bool, String>,
) -> Result<Option<String>, String> {
    let Some(id) = normalize_account_id(account_id) else {
        return Ok(None);
    };
    cli_sandbox::validate_id(&id)?;
    match exists_fn(&id)? {
        true => Ok(Some(id)),
        false => Err("Không tìm thấy tài khoản Claude sandbox này.".to_string()),
    }
}

/// Xác thực tham số tài khoản: `None`/rỗng/`"main"` hợp lệ (Main); sandbox phải đúng định dạng và tồn tại trong DB.
pub fn validate_account(account_id: Option<&str>) -> Result<Option<String>, String> {
    validate_account_with(account_id, |id| {
        crate::infra::store::get_cli_sandbox_account(CliKind::Claude.provider_key(), id)
            .map(|row| row.is_some())
            .map_err(|e| format!("Không kiểm tra được tài khoản Claude sandbox: {e}"))
    })
}

/// Link đăng nhập đang chờ của tài khoản chính Main (kênh điều khiển, hoặc terminal dự phòng)
#[allow(dead_code)]
pub fn pending_url() -> Option<String> {
    pending_url_for(None)
}

/// Link đăng nhập đang chờ của tài khoản `account_id` (`None` = Main)
pub fn pending_url_for(account_id: Option<&str>) -> Option<String> {
    let key = normalize_account_id(account_id);
    rpc::url_for(key.as_deref()).or_else(|| login::pending_url_for(key.as_deref()))
}

/// Bắt đầu đăng nhập qua kênh điều khiển của CLI; lỗi thì dùng terminal PTY cũ
fn login_start_for(account_id: Option<&str>) -> Result<String, String> {
    match rpc::start_for(account_id) {
        Ok(url) => Ok(url),
        Err(e) => {
            // Không ghi email người dùng vào log; chỉ ghi thông báo lỗi khởi chạy kênh điều khiển
            eprintln!("[CLAUDE_AUTH] đăng nhập qua kênh điều khiển lỗi, dùng terminal: {e}");
            login::start_for(account_id)
        }
    }
}

/// Gửi mã: qua kênh điều khiển nếu đang có phiên RPC của tài khoản đó, không thì qua terminal PTY
fn login_submit_for(account_id: Option<&str>, code: &str) -> Result<(), String> {
    if rpc::active_for(account_id) {
        rpc::submit_for(account_id, code)
    } else {
        login::submit_for(account_id, code)
    }
}

/// Hủy phiên đăng nhập đang chờ của tài khoản chính Main
#[allow(dead_code)]
pub fn login_cancel() {
    let _ = login_cancel_for(None);
}

/// Hủy phiên đăng nhập đang chờ của tài khoản `account_id` (`None` = Main).
/// Trả lỗi tiếng Việt nếu tài khoản sandbox không tồn tại.
pub fn login_cancel_for(account_id: Option<&str>) -> Result<(), String> {
    let key = validate_account(account_id)?;
    rpc::cancel_for(key.as_deref());
    login::cancel_for(key.as_deref());
    Ok(())
}

/// Quên toàn bộ trạng thái đăng nhập của tài khoản sandbox khi xóa tài khoản:
/// hủy phiên PTY/RPC đang chờ (không phát event), xóa cache RAM/DB và trạng thái `CURRENT`.
/// Không bao giờ ảnh hưởng tài khoản chính Main hay các tài khoản khác.
pub fn forget_account(id: &str) {
    let Some(id) = normalize_account_id(Some(id)) else {
        return;
    };
    rpc::forget_account(&id);
    login::forget_account(&id);
    if let Ok(mut map) = CURRENT.lock() {
        map.remove(&Some(id));
    }
}

/// Socket.IO để phát `claude:auth:update`. Gắn một lần khi khởi tạo socket.
static IO: OnceLock<SocketIo> = OnceLock::new();
/// Trạng thái gần nhất theo từng tài khoản (`None` = Main, `Some(id)` = sandbox)
static CURRENT: Mutex<BTreeMap<Option<String>, ClaudeAccountAuthEvent>> =
    Mutex::new(BTreeMap::new());

/// Trạng thái đăng nhập và phiên đăng nhập đang chờ (nếu có)
#[derive(Debug, Clone, Default)]
pub struct AuthView {
    pub logged_in: bool,
    pub email: String,
    pub subscription_type: String,
    pub login_url: String,
}

/// Gắn Socket.IO để phát event. Gọi một lần khi khởi tạo socket.
pub fn init(io: SocketIo) {
    let _ = IO.set(io);
}

/// Trạng thái gần nhất đã biết của tài khoản chính Main (idle nếu chưa có gì xảy ra)
pub fn current() -> ClaudeAccountAuthEvent {
    current_for(None)
}

/// Trạng thái gần nhất đã biết của tài khoản `account_id` (`None` = Main)
pub fn current_for(account_id: Option<&str>) -> ClaudeAccountAuthEvent {
    let key = normalize_account_id(account_id);
    let stored = CURRENT.lock().ok().and_then(|g| g.get(&key).cloned());
    stored.unwrap_or_else(|| make_for(key.as_deref(), "idle", false, "", "", "", ""))
}

/// Trạng thái gần nhất của mọi tài khoản sandbox đang giữ trong bộ nhớ (đẩy cho client mới kết nối)
pub fn sandbox_snapshots() -> Vec<ClaudeAccountAuthEvent> {
    let Ok(guard) = CURRENT.lock() else {
        return Vec::new();
    };
    guard
        .iter()
        .filter_map(|(key, ev)| key.as_ref().map(|_| ev.clone()))
        .collect()
}

/// Tạo sự kiện lỗi nghiệp vụ (tài khoản không tồn tại, id sai...) mà không ghi đè `CURRENT` hay phát event
pub fn error_event(account_id: Option<&str>, error: &str) -> ClaudeAccountAuthEvent {
    let raw_id = normalize_account_id(account_id);
    make_for(raw_id.as_deref(), "failed", false, "", "", "", error)
}

fn make_for(
    account_id: Option<&str>,
    phase: &str,
    logged_in: bool,
    email: &str,
    subscription_type: &str,
    login_url: &str,
    error: &str,
) -> ClaudeAccountAuthEvent {
    ClaudeAccountAuthEvent {
        event: ClaudeAuthEvent {
            ok: !matches!(phase, "failed" | "expired"),
            phase: phase.to_string(),
            logged_in,
            email: email.to_string(),
            subscription_type: subscription_type.to_string(),
            login_url: login_url.to_string(),
            error: error.to_string(),
        },
        account_id: account_id.unwrap_or("").to_string(),
    }
}

/// Ghi trạng thái gần nhất cho đúng tài khoản `account_id` mà không phát event
fn store_for(account_id: Option<&str>, ev: &ClaudeAccountAuthEvent) {
    let key = normalize_account_id(account_id);
    if let Ok(mut map) = CURRENT.lock() {
        map.insert(key, ev.clone());
    }
}

/// Đổi trạng thái của tài khoản `account_id` và phát `claude:auth:update` kèm `accountId`
pub(crate) fn publish_for(
    account_id: Option<&str>,
    phase: &str,
    logged_in: bool,
    email: &str,
    subscription_type: &str,
    login_url: &str,
    error: &str,
) {
    let key = normalize_account_id(account_id);
    let ev = make_for(
        key.as_deref(),
        phase,
        logged_in,
        email,
        subscription_type,
        login_url,
        error,
    );
    store_for(key.as_deref(), &ev);
    if let Some(io) = IO.get() {
        if let Some(ns) = io.of("/") {
            let _ = ns.emit("claude:auth:update", &ev);
        }
    }
}

/// Trạng thái hiện tại của tài khoản chính Main: đã đăng nhập chưa, thông tin tài khoản và link đang chờ
pub fn status() -> Result<AuthView, String> {
    status_for(None)
}

/// Trạng thái hiện tại của tài khoản `account_id` (`None` = Main).
/// Trả lỗi tiếng Việt nếu tài khoản sandbox không tồn tại hoặc id sai.
pub fn status_for(account_id: Option<&str>) -> Result<AuthView, String> {
    let key = validate_account(account_id)?;
    let info = match key.as_deref() {
        None => login::cli_auth_status_for(None).unwrap_or_default(),
        Some(id) => login::cli_auth_status_for(Some(id))?,
    };
    Ok(AuthView {
        logged_in: info.logged_in,
        email: info.email,
        subscription_type: info.subscription_type,
        login_url: pending_url_for(key.as_deref()).unwrap_or_default(),
    })
}

/// Trạng thái từ CLI (tài khoản chính Main), kết hợp với giai đoạn server đang giữ.
#[allow(dead_code)]
pub fn query() -> ClaudeAccountAuthEvent {
    query_for(None)
}

/// Trạng thái từ CLI theo tài khoản `account_id` (`None` = Main), dùng cho `claude:auth:status`.
pub fn query_for(account_id: Option<&str>) -> ClaudeAccountAuthEvent {
    let key = match validate_account(account_id) {
        Ok(k) => k,
        Err(e) => return error_event(account_id, &e),
    };
    let cur = current_for(key.as_deref());
    let ev = match login::cli_auth_status_for(key.as_deref()) {
        Ok(info) if info.logged_in => make_for(
            key.as_deref(),
            "logged_in",
            true,
            &info.email,
            &info.subscription_type,
            "",
            "",
        ),
        Ok(_) if matches!(cur.event.phase.as_str(), "waiting_code" | "verifying") => cur,
        Ok(info) => make_for(
            key.as_deref(),
            "logged_out",
            false,
            &info.email,
            &info.subscription_type,
            "",
            "",
        ),
        Err(e) => make_for(key.as_deref(), "failed", false, "", "", "", &e),
    };
    store_for(key.as_deref(), &ev);
    ev
}

/// Đăng xuất khỏi Claude CLI (tài khoản chính Main). Hủy phiên đăng nhập đang chờ (nếu có).
#[allow(dead_code)]
pub fn logout() -> Result<AuthView, String> {
    logout_for(None)
}

/// Đăng xuất khỏi Claude CLI cho tài khoản `account_id` (`None` = Main).
/// Tài khoản sandbox đăng xuất KHÔNG xóa danh sách model hay đổi trạng thái của Main.
pub fn logout_for(account_id: Option<&str>) -> Result<AuthView, String> {
    let key = validate_account(account_id)?;
    let res = logout_inner(key.as_deref());
    match &res {
        Ok(_) => {
            if key.is_none() {
                // Chỉ tài khoản chính mới xóa danh sách model Main đã lưu
                crate::claude::code::clear_saved_claude_model_ids();
            }
            publish_for(key.as_deref(), "logged_out", false, "", "", "", "")
        }
        Err(e) => {
            let info = login::cli_auth_status_for(key.as_deref()).unwrap_or_default();
            publish_for(
                key.as_deref(),
                "failed",
                info.logged_in,
                &info.email,
                &info.subscription_type,
                &pending_url_for(key.as_deref()).unwrap_or_default(),
                e,
            );
        }
    }
    res
}

fn logout_inner(account_id: Option<&str>) -> Result<AuthView, String> {
    rpc::cancel_for(account_id);
    login::cancel_for(account_id);
    login::cli_logout_for(account_id)?;
    let info = login::cli_auth_status_fresh_for(account_id).unwrap_or_default();
    if info.logged_in {
        return Err("Claude CLI vẫn báo đang đăng nhập sau khi đăng xuất".to_string());
    }
    Ok(AuthView {
        logged_in: false,
        email: String::new(),
        subscription_type: String::new(),
        login_url: String::new(),
    })
}

/// Bắt đầu đăng nhập (tài khoản chính Main): trả về link Anthropic OAuth.
#[allow(dead_code)]
pub fn begin_login() -> Result<AuthView, String> {
    begin_login_for(None)
}

/// Bắt đầu đăng nhập cho tài khoản `account_id` (`None` = Main): trả về link Anthropic OAuth.
pub fn begin_login_for(account_id: Option<&str>) -> Result<AuthView, String> {
    let key = validate_account(account_id)?;
    let res = begin_login_inner(key.as_deref());
    match &res {
        Ok(view) => publish_for(
            key.as_deref(),
            "waiting_code",
            false,
            "",
            "",
            &view.login_url,
            "",
        ),
        Err(e) => {
            let info = login::cli_auth_status_for(key.as_deref()).unwrap_or_default();
            publish_for(
                key.as_deref(),
                "failed",
                info.logged_in,
                &info.email,
                &info.subscription_type,
                &pending_url_for(key.as_deref()).unwrap_or_default(),
                e,
            );
        }
    }
    res
}

fn begin_login_inner(account_id: Option<&str>) -> Result<AuthView, String> {
    if let Ok(info) = login::cli_auth_status_fresh_for(account_id) {
        if info.logged_in {
            return Err(
                "Claude CLI đang đăng nhập. Hãy đăng xuất trước khi đăng nhập lại.".to_string(),
            );
        }
    }
    let login_url = login_start_for(account_id)?;
    Ok(AuthView {
        logged_in: false,
        email: String::new(),
        subscription_type: String::new(),
        login_url,
    })
}

/// Gửi mã xác thực cho tài khoản chính Main. Trả về ngay; kết quả đi qua `claude:auth:update`.
#[allow(dead_code)]
pub fn submit_code(code: &str) -> Result<(), String> {
    submit_code_for(None, code)
}

/// Gửi mã xác thực cho tài khoản `account_id` (`None` = Main).
pub fn submit_code_for(account_id: Option<&str>, code: &str) -> Result<(), String> {
    let key = validate_account(account_id)?;
    login_submit_for(key.as_deref(), code).map_err(|e| {
        publish_for(
            key.as_deref(),
            "failed",
            false,
            "",
            "",
            &pending_url_for(key.as_deref()).unwrap_or_default(),
            &e,
        );
        e
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::time::Duration;

    #[test]
    fn normalize_account_id_treats_none_empty_and_main_as_main() {
        assert_eq!(normalize_account_id(None), None);
        assert_eq!(normalize_account_id(Some("")), None);
        assert_eq!(normalize_account_id(Some("   ")), None);
        assert_eq!(normalize_account_id(Some("main")), None);
        assert_eq!(normalize_account_id(Some("MAIN")), None);
        assert_eq!(
            normalize_account_id(Some(" sb-0123456789ab ")),
            Some("sb-0123456789ab".to_string())
        );
    }

    #[test]
    fn validate_account_rejects_bad_and_missing_accounts_in_vietnamese() {
        assert_eq!(validate_account_with(None, |_| Ok(false)).unwrap(), None);
        assert_eq!(
            validate_account_with(Some("main"), |_| Ok(false)).unwrap(),
            None
        );
        assert_eq!(
            validate_account_with(Some("sb-0123456789ab"), |_| Ok(true)).unwrap(),
            Some("sb-0123456789ab".to_string())
        );

        let err_missing =
            validate_account_with(Some("sb-0123456789ab"), |_| Ok(false)).unwrap_err();
        assert!(
            err_missing.contains("Không tìm thấy tài khoản Claude sandbox"),
            "thông báo lỗi phải bằng tiếng Việt: {err_missing}"
        );

        let err_bad = validate_account_with(Some("../escape"), |_| Ok(true)).unwrap_err();
        assert!(!err_bad.is_empty());

        // Tài khoản không tồn tại trong DB thật cũng báo lỗi tiếng Việt
        let err_real = status_for(Some("sb-ffffff000001")).unwrap_err();
        assert!(
            err_real.contains("Không tìm thấy tài khoản Claude sandbox"),
            "status_for tài khoản không tồn tại phải báo lỗi tiếng Việt: {err_real}"
        );
        let ev_missing = query_for(Some("sb-ffffff000001"));
        assert!(!ev_missing.event.ok);
        assert_eq!(ev_missing.event.phase, "failed");
        assert_eq!(ev_missing.account_id, "sb-ffffff000001");
        assert!(ev_missing
            .event
            .error
            .contains("Không tìm thấy tài khoản Claude sandbox"));
    }

    #[test]
    fn event_serializes_account_id_and_sandbox_does_not_mutate_main() {
        let main_before = current();
        let main_val = serde_json::to_value(&main_before).unwrap();
        assert_eq!(main_val["accountId"], "");

        let sb_id = "sb-ev-iso-0001";
        publish_for(
            Some(sb_id),
            "logged_in",
            true,
            "sandbox@example.com",
            "pro",
            "",
            "",
        );

        let sb_ev = current_for(Some(sb_id));
        let sb_val = serde_json::to_value(&sb_ev).unwrap();
        assert_eq!(sb_val["accountId"], sb_id);
        assert_eq!(sb_val["ok"], true);
        assert_eq!(sb_val["phase"], "logged_in");
        assert_eq!(sb_val["loggedIn"], true);
        assert_eq!(sb_val["email"], "sandbox@example.com");
        assert_eq!(sb_val["subscriptionType"], "pro");

        // Tài khoản chính Main hoàn toàn không bị thay đổi bởi sự kiện sandbox
        let main_after = current();
        assert_eq!(main_after.account_id, "");
        assert_eq!(main_after.event.phase, main_before.event.phase);
        assert_eq!(main_after.event.email, main_before.event.email);
        assert_eq!(main_after.event.logged_in, main_before.event.logged_in);

        // `sandbox_snapshots` chứa sb_id nhưng không chứa Main
        let snaps = sandbox_snapshots();
        assert!(snaps.iter().any(|s| s.account_id == sb_id));
        assert!(snaps.iter().all(|s| !s.account_id.is_empty()));

        forget_account(sb_id);
    }

    #[test]
    fn forget_account_cancels_pending_pty_and_clears_cache_without_affecting_others() {
        let base = std::env::temp_dir().join(format!(
            "muop-claude-forget-test-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        fs::create_dir_all(&base).unwrap();
        let sink_a = base.join("a.out");
        let sink_b = base.join("b.out");
        let acc_a = "sb-forget-aa01";
        let acc_b = "sb-forget-bb02";

        login::test_helpers::seed_ram_cache(
            Some(acc_a),
            ClaudeAuthInfo {
                logged_in: true,
                email: "a@example.com".into(),
                subscription_type: "pro".into(),
            },
        );
        login::test_helpers::seed_ram_cache(
            Some(acc_b),
            ClaudeAuthInfo {
                logged_in: true,
                email: "b@example.com".into(),
                subscription_type: "max".into(),
            },
        );
        publish_for(
            Some(acc_a),
            "waiting_code",
            false,
            "",
            "",
            "https://claude.com/oauth?forget=a",
            "",
        );
        publish_for(
            Some(acc_b),
            "waiting_code",
            false,
            "",
            "",
            "https://claude.com/oauth?forget=b",
            "",
        );
        login::test_helpers::insert_dummy_session(
            Some(acc_a),
            "https://claude.com/oauth?forget=a",
            &sink_a,
        )
        .unwrap();
        login::test_helpers::insert_dummy_session(
            Some(acc_b),
            "https://claude.com/oauth?forget=b",
            &sink_b,
        )
        .unwrap();

        assert!(login::test_helpers::has_session(Some(acc_a)));
        assert!(login::test_helpers::read_ram_cache(Some(acc_a)).is_some());

        forget_account(acc_a);

        // acc_a đã bị hủy PTY, xóa cache RAM và xóa khỏi CURRENT
        assert!(!login::test_helpers::has_session(Some(acc_a)));
        assert_eq!(pending_url_for(Some(acc_a)), None);
        assert!(login::test_helpers::read_ram_cache(Some(acc_a)).is_none());
        assert_eq!(current_for(Some(acc_a)).event.phase, "idle");

        // acc_b vẫn nguyên vẹn hoàn toàn
        assert!(login::test_helpers::has_session(Some(acc_b)));
        assert_eq!(
            pending_url_for(Some(acc_b)).as_deref(),
            Some("https://claude.com/oauth?forget=b")
        );
        let cache_b = login::test_helpers::read_ram_cache(Some(acc_b)).unwrap();
        assert_eq!(cache_b.email, "b@example.com");
        assert_eq!(current_for(Some(acc_b)).event.phase, "waiting_code");

        // Quên "main" hoặc rỗng là no-op
        forget_account("main");
        forget_account("");

        // Dọn dẹp acc_b sau test
        forget_account(acc_b);
        std::thread::sleep(Duration::from_millis(10));
        let _ = fs::remove_dir_all(&base);
    }
}
