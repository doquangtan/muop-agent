//! Tài khoản Codex (provider `codex:`): trạng thái, đăng nhập ChatGPT, đăng xuất, và theo dõi nền.
//!
//! - Trạng thái đọc bằng `account/read` (email, gói). Không làm mới token.
//! - Đăng nhập: `account/login/start` `{type: chatgpt}` trả `authUrl` và `loginId`. Người dùng mở link trong
//!   trình duyệt; app-server nhận callback và gửi notification `account/login/completed`. Hủy:
//!   `account/login/cancel`. Đăng xuất: `account/logout`.
//! - Bộ theo dõi nền nghe notification của client dùng chung: `account/updated` (đối soát trạng thái),
//!   `account/login/completed` (kết thúc đăng nhập), `account/rateLimits/updated` (quota).
//! - Trạng thái gần nhất đẩy qua Socket.IO `codex:auth:update` khi đổi. Client không polling.

pub mod socket;

use crate::codex::{self, CodexEvent, REQUEST_TIMEOUT};
use serde::Serialize;
use serde_json::{json, Value};
use socketioxide::SocketIo;
use std::future::Future;
use std::sync::{Mutex, MutexGuard, OnceLock};
use tokio::runtime::{Handle, RuntimeFlavor};
use tokio::sync::broadcast::error::RecvError;

/// Trạng thái đăng nhập Codex gửi cho client (socket `codex:auth:update`, REST `/api/codex/auth/*`).
/// Lỗi nghiệp vụ nằm trong `phase`/`error`; REST luôn trả HTTP 200.
#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct CodexAuthEvent {
    pub ok: bool,
    /// idle | logged_out | waiting_login | logged_in | cancelled | failed
    pub phase: String,
    pub logged_in: bool,
    pub email: String,
    pub plan_type: String,
    /// Link đăng nhập ChatGPT đang chờ trình duyệt (rỗng nếu không có)
    pub login_url: String,
    pub error: String,
}

/// Thông tin tài khoản từ `account/read`
#[derive(Debug, Clone, Default, PartialEq)]
pub struct AccountView {
    pub logged_in: bool,
    pub email: String,
    pub plan_type: String,
}

#[derive(Default)]
struct State {
    current: Option<CodexAuthEvent>,
    /// `loginId` của lần đăng nhập đang chờ trình duyệt (rỗng nếu không có)
    login_id: String,
    login_url: String,
}

static STATE: Mutex<State> = Mutex::new(State {
    current: None,
    login_id: String::new(),
    login_url: String::new(),
});
/// Socket.IO để phát `codex:auth:update` và `quotas:update`
static IO: OnceLock<SocketIo> = OnceLock::new();
/// Runtime tokio của server, để gọi codex từ luồng đồng bộ (scanner, catalog)
static RUNTIME: OnceLock<Handle> = OnceLock::new();

fn lock_state() -> MutexGuard<'static, State> {
    STATE.lock().unwrap_or_else(|e| e.into_inner())
}

/// Gắn Socket.IO và bộ theo dõi nền. Gọi một lần khi khởi tạo socket (trong runtime tokio).
pub fn init(io: SocketIo) {
    let _ = IO.set(io);
    if let Ok(handle) = Handle::try_current() {
        let _ = RUNTIME.set(handle.clone());
        spawn_watcher(&handle);
    }
}

/// Chạy một future của codex từ chỗ đồng bộ (scanner, catalog, bot). Dùng `block_in_place` trên luồng
/// worker của runtime đa luồng để không chặn luồng khác; ngoài runtime thì dùng handle đã lưu.
pub fn run_sync<F: Future>(fut: F) -> Result<F::Output, String> {
    if let Ok(handle) = Handle::try_current() {
        if handle.runtime_flavor() != RuntimeFlavor::MultiThread {
            return Err("runtime hiện tại không cho phép chờ đồng bộ".to_string());
        }
        return Ok(tokio::task::block_in_place(|| handle.block_on(fut)));
    }
    match RUNTIME.get() {
        Some(handle) => Ok(handle.block_on(fut)),
        None => Err("chưa có runtime để gọi codex".to_string()),
    }
}

/// Trạng thái gần nhất đã biết (idle nếu chưa có gì xảy ra)
pub fn current() -> CodexAuthEvent {
    lock_state()
        .current
        .clone()
        .unwrap_or_else(|| make("idle", false, &AccountView::default(), "", ""))
}

fn make(
    phase: &str,
    logged_in: bool,
    account: &AccountView,
    login_url: &str,
    error: &str,
) -> CodexAuthEvent {
    CodexAuthEvent {
        ok: phase != "failed",
        phase: phase.to_string(),
        logged_in,
        email: if logged_in {
            account.email.clone()
        } else {
            String::new()
        },
        plan_type: if logged_in {
            account.plan_type.clone()
        } else {
            String::new()
        },
        login_url: login_url.to_string(),
        error: error.to_string(),
    }
}

/// Ghi trạng thái và phát `codex:auth:update` nếu nội dung đổi. Trả lại chính trạng thái đó.
fn publish(ev: CodexAuthEvent) -> CodexAuthEvent {
    let changed = {
        let mut st = lock_state();
        let changed = st.current.as_ref() != Some(&ev);
        st.current = Some(ev.clone());
        changed
    };
    if changed {
        if let Some(io) = IO.get() {
            if let Some(ns) = io.of("/") {
                let _ = ns.emit("codex:auth:update", &ev);
            }
        }
    }
    ev
}

/// Đọc `account/read`: `account` là null khi chưa đăng nhập; có object là đã đăng nhập (ChatGPT hoặc API key)
pub fn parse_account(v: &Value) -> AccountView {
    match v.get("account").filter(|a| a.is_object()) {
        None => AccountView::default(),
        Some(a) => AccountView {
            logged_in: true,
            email: a["email"].as_str().unwrap_or_default().to_string(),
            plan_type: a["planType"].as_str().unwrap_or_default().to_string(),
        },
    }
}

/// Tài khoản Codex hiện tại từ app-server (khởi động tiến trình nếu chưa chạy)
pub async fn read_account() -> Result<AccountView, String> {
    let v = codex::shared().account_read().await?;
    Ok(parse_account(&v))
}

/// Đối soát trạng thái từ `account/read` rồi đẩy `codex:auth:update` nếu đổi. Dùng cho `status` và sự kiện.
pub async fn refresh() -> CodexAuthEvent {
    let (pending, login_url) = {
        let st = lock_state();
        (!st.login_id.is_empty(), st.login_url.clone())
    };
    match read_account().await {
        Ok(acct) if acct.logged_in => {
            {
                let mut st = lock_state();
                st.login_id.clear();
                st.login_url.clear();
            }
            publish(make("logged_in", true, &acct, "", ""))
        }
        Ok(acct) if pending => publish(make("waiting_login", false, &acct, &login_url, "")),
        Ok(acct) => publish(make("logged_out", false, &acct, "", "")),
        Err(e) => publish(make(
            "failed",
            false,
            &AccountView::default(),
            "",
            &format!("Không đọc được trạng thái Codex: {e}"),
        )),
    }
}

/// Trạng thái cho client hỏi bằng `codex:auth:status` / `GET /api/codex/auth/status`
pub async fn status() -> CodexAuthEvent {
    refresh().await
}

/// Bắt đầu đăng nhập ChatGPT: lưu `loginId`, trả link để mở trong trình duyệt
pub async fn start_login() -> CodexAuthEvent {
    match read_account().await {
        Ok(acct) if acct.logged_in => {
            let mut ev = make(
                "logged_in",
                true,
                &acct,
                "",
                "Codex đã đăng nhập, không cần đăng nhập lại",
            );
            ev.ok = false;
            return publish(ev);
        }
        Ok(_) => {}
        Err(e) => {
            return publish(make(
                "failed",
                false,
                &AccountView::default(),
                "",
                &format!("Không bắt đầu được đăng nhập Codex: {e}"),
            ))
        }
    }
    let res = codex::shared()
        .request(
            "account/login/start",
            json!({ "type": "chatgpt" }),
            REQUEST_TIMEOUT,
        )
        .await;
    match res {
        Ok(v) => {
            let url = v["authUrl"].as_str().unwrap_or_default().to_string();
            let login_id = v["loginId"].as_str().unwrap_or_default().to_string();
            if url.is_empty() || login_id.is_empty() {
                return publish(make(
                    "failed",
                    false,
                    &AccountView::default(),
                    "",
                    "Codex không trả link đăng nhập",
                ));
            }
            {
                let mut st = lock_state();
                st.login_id = login_id;
                st.login_url = url.clone();
            }
            publish(make(
                "waiting_login",
                false,
                &AccountView::default(),
                &url,
                "",
            ))
        }
        Err(e) => publish(make(
            "failed",
            false,
            &AccountView::default(),
            "",
            &format!("Không bắt đầu được đăng nhập Codex: {e}"),
        )),
    }
}

/// Hủy lần đăng nhập đang chờ (`account/login/cancel`). Không có lần nào đang chờ thì chỉ đối soát.
pub async fn cancel_login() -> CodexAuthEvent {
    let login_id = {
        let mut st = lock_state();
        st.login_url.clear();
        std::mem::take(&mut st.login_id)
    };
    if login_id.is_empty() {
        return refresh().await;
    }
    // `canceled` hoặc `notFound` đều nghĩa là không còn lần đăng nhập nào đang chờ
    match codex::shared()
        .request(
            "account/login/cancel",
            json!({ "loginId": login_id }),
            REQUEST_TIMEOUT,
        )
        .await
    {
        Ok(_) => publish(make("cancelled", false, &AccountView::default(), "", "")),
        Err(e) => publish(make(
            "failed",
            false,
            &AccountView::default(),
            "",
            &format!("Không hủy được đăng nhập Codex: {e}"),
        )),
    }
}

/// Đăng xuất (`account/logout`). Xóa danh sách model và quota Codex đã lưu.
pub async fn logout() -> CodexAuthEvent {
    match codex::shared()
        .request("account/logout", Value::Null, REQUEST_TIMEOUT)
        .await
    {
        Ok(_) => {
            {
                let mut st = lock_state();
                st.login_id.clear();
                st.login_url.clear();
            }
            crate::scanner::clear_codex_models();
            crate::scanner::clear_codex_quota();
            publish_quotas().await;
            publish(make("logged_out", false, &AccountView::default(), "", ""))
        }
        Err(e) => {
            let mut st = refresh().await;
            st.ok = false;
            st.error = format!("Đăng xuất Codex thất bại: {e}");
            publish(st)
        }
    }
}

/// Đẩy `quotas:update` với quota của mọi provider (Codex lấy từ cache, không gọi mạng)
pub async fn publish_quotas() {
    let payload = tokio::task::spawn_blocking(crate::scanner::quota_payload)
        .await
        .unwrap_or(Value::Null);
    if let Some(io) = IO.get() {
        if let Some(ns) = io.of("/") {
            let _ = ns.emit("quotas:update", &payload);
        }
    }
}

/// Theo dõi notification của app-server. Chạy một lần khi khởi tạo; lỗi kênh thì đối soát lại.
fn spawn_watcher(handle: &Handle) {
    let mut rx = codex::shared().subscribe();
    handle.spawn(async move {
        loop {
            match rx.recv().await {
                Ok(CodexEvent::Notification { method, params }) => {
                    on_notification(&method, &params).await;
                }
                Ok(CodexEvent::ServerRequest { .. }) => {}
                Err(RecvError::Lagged(_)) => {
                    refresh().await;
                }
                Err(RecvError::Closed) => return,
            }
        }
    });
}

async fn on_notification(method: &str, params: &Value) {
    match method {
        "account/login/completed" => finish_login(params).await,
        "account/updated" => {
            refresh().await;
        }
        "account/rateLimits/updated" => {
            crate::scanner::set_codex_quota_from_notification(params);
            publish_quotas().await;
        }
        _ => {}
    }
}

/// Kết thúc đăng nhập theo notification. Bỏ qua nếu `loginId` không phải lần đang chờ của server.
async fn finish_login(params: &Value) {
    let event_id = params["loginId"].as_str().unwrap_or_default();
    let pending_id = lock_state().login_id.clone();
    if !pending_id.is_empty() && !event_id.is_empty() && event_id != pending_id {
        return;
    }
    {
        let mut st = lock_state();
        st.login_id.clear();
        st.login_url.clear();
    }
    if params["success"].as_bool().unwrap_or(false) {
        let ev = refresh().await;
        if ev.logged_in {
            crate::scanner::reload_codex_models();
            let _ = crate::scanner::refresh_codex_quota().await;
            publish_quotas().await;
        }
    } else {
        let reason = params["error"].as_str().filter(|s| !s.is_empty());
        publish(make(
            "failed",
            false,
            &AccountView::default(),
            "",
            &format!(
                "Đăng nhập Codex thất bại{}",
                reason.map(|r| format!(": {r}")).unwrap_or_default()
            ),
        ));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_account_reads_chatgpt_account() {
        let v = json!({
            "account": {"type": "chatgpt", "email": "a@b.c", "planType": "plus"},
            "requiresOpenaiAuth": true
        });
        let acct = parse_account(&v);
        assert!(acct.logged_in);
        assert_eq!(acct.email, "a@b.c");
        assert_eq!(acct.plan_type, "plus");
    }

    #[test]
    fn parse_account_null_is_logged_out() {
        let acct = parse_account(&json!({"account": null, "requiresOpenaiAuth": true}));
        assert_eq!(acct, AccountView::default());
        // Thiếu hẳn trường account cũng là chưa đăng nhập
        assert!(!parse_account(&json!({})).logged_in);
    }

    #[test]
    fn logged_out_event_hides_account_fields() {
        let acct = AccountView {
            logged_in: false,
            email: "x@y.z".into(),
            plan_type: "plus".into(),
        };
        let ev = make("logged_out", false, &acct, "", "");
        assert!(ev.email.is_empty());
        assert!(ev.plan_type.is_empty());
        assert!(ev.ok);
    }

    #[test]
    fn failed_phase_is_not_ok() {
        let ev = make("failed", false, &AccountView::default(), "", "lỗi");
        assert!(!ev.ok);
        assert_eq!(ev.error, "lỗi");
    }
}
