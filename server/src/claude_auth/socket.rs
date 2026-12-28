//! Lệnh và trạng thái đăng nhập Claude CLI qua Socket.IO (hỗ trợ tài khoản chính và sandbox).
//!
//! - Client hỏi bằng ack: `claude:auth:status`, `claude:auth:start`, `claude:auth:submit` `{code, accountId?}`,
//!   `claude:auth:cancel`, `claude:auth:logout`. Các lệnh không có payload hoặc thiếu `accountId` áp dụng
//!   cho tài khoản chính Main. Mỗi ack trả trạng thái hiện tại (`ClaudeAccountAuthEvent`, kèm `accountId`).
//! - Server đẩy `claude:auth:update` mỗi khi trạng thái đổi, và đẩy trạng thái hiện tại của Main cùng các
//!   tài khoản sandbox đã có trạng thái khi client kết nối.

use crate::claude_auth::{self, ClaudeAccountAuthEvent};
use serde::Deserialize;
use socketioxide::extract::{AckSender, Data, SocketRef, TryData};

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ClaudeAuthSocketRequest {
    #[serde(default, alias = "account_id")]
    account_id: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ClaudeLoginSubmitSocketRequest {
    code: String,
    #[serde(default, alias = "account_id")]
    account_id: Option<String>,
}

fn account_from_try(req: TryData<ClaudeAuthSocketRequest>) -> Option<String> {
    req.0
        .ok()
        .and_then(|r| claude_auth::normalize_account_id(r.account_id.as_deref()))
}

/// Gắn các handler claude vào socket vừa kết nối và đẩy trạng thái hiện tại cho client
pub fn register(socket: &SocketRef) {
    let _ = socket.emit("claude:auth:update", &claude_auth::current());
    for ev in claude_auth::sandbox_snapshots() {
        let _ = socket.emit("claude:auth:update", &ev);
    }

    socket.on(
        "claude:auth:status",
        move |req: TryData<ClaudeAuthSocketRequest>, ack: AckSender| async move {
            let account = account_from_try(req);
            let fallback = account.clone();
            let ev = match tokio::task::spawn_blocking(move || {
                claude_auth::query_for(account.as_deref())
            })
            .await
            {
                Ok(ev) => ev,
                Err(_) => claude_auth::current_for(fallback.as_deref()),
            };
            let _ = ack.send(&ev);
        },
    );

    socket.on(
        "claude:auth:start",
        move |req: TryData<ClaudeAuthSocketRequest>, ack: AckSender| async move {
            let account = account_from_try(req);
            let ev = run_for(account, |acc| claude_auth::begin_login_for(acc).map(|_| ())).await;
            let _ = ack.send(&ev);
        },
    );

    socket.on(
        "claude:auth:submit",
        move |Data::<ClaudeLoginSubmitSocketRequest>(req), ack: AckSender| async move {
            let account = claude_auth::normalize_account_id(req.account_id.as_deref());
            let code = req.code;
            let ev = run_for(account, move |acc| claude_auth::submit_code_for(acc, &code)).await;
            let _ = ack.send(&ev);
        },
    );

    socket.on(
        "claude:auth:cancel",
        move |req: TryData<ClaudeAuthSocketRequest>, ack: AckSender| async move {
            let account = account_from_try(req);
            let ev = run_for(account, claude_auth::login_cancel_for).await;
            let _ = ack.send(&ev);
        },
    );

    socket.on(
        "claude:auth:logout",
        move |req: TryData<ClaudeAuthSocketRequest>, ack: AckSender| async move {
            let account = account_from_try(req);
            let ev = run_for(account, |acc| claude_auth::logout_for(acc).map(|_| ())).await;
            let _ = ack.send(&ev);
        },
    );
}

/// Chạy việc chặn luồng ngoài event loop cho tài khoản `account`, rồi trả trạng thái hiện tại của tài khoản đó.
/// Nếu tài khoản sandbox không tồn tại / id sai, trả sự kiện lỗi riêng mà không làm đổi trạng thái Main.
async fn run_for<F>(account: Option<String>, job: F) -> ClaudeAccountAuthEvent
where
    F: FnOnce(Option<&str>) -> Result<(), String> + Send + 'static,
{
    let account_err = account.clone();
    match tokio::task::spawn_blocking(move || {
        // Nếu tài khoản sandbox không tồn tại/sai định dạng thì trả lỗi ngay mà không đọc CURRENT
        if let Err(e) = claude_auth::validate_account(account.as_deref()) {
            return claude_auth::error_event(account.as_deref(), &e);
        }
        let _ = job(account.as_deref());
        claude_auth::current_for(account.as_deref())
    })
    .await
    {
        Ok(ev) => ev,
        Err(_) => claude_auth::current_for(account_err.as_deref()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn socket_requests_deserialize_with_and_without_account_id() {
        let empty: ClaudeAuthSocketRequest = serde_json::from_str("{}").unwrap();
        assert_eq!(empty.account_id, None);

        let with_id: ClaudeAuthSocketRequest =
            serde_json::from_str(r#"{"accountId":"sb-0123456789ab"}"#).unwrap();
        assert_eq!(with_id.account_id.as_deref(), Some("sb-0123456789ab"));

        let submit_main: ClaudeLoginSubmitSocketRequest =
            serde_json::from_str(r#"{"code":"abc123"}"#).unwrap();
        assert_eq!(submit_main.code, "abc123");
        assert_eq!(submit_main.account_id, None);

        let submit_sb: ClaudeLoginSubmitSocketRequest =
            serde_json::from_str(r#"{"code":"abc123","accountId":"sb-0123456789ab"}"#).unwrap();
        assert_eq!(submit_sb.code, "abc123");
        assert_eq!(submit_sb.account_id.as_deref(), Some("sb-0123456789ab"));
    }
}
