//! Lệnh đăng nhập Codex qua Socket.IO (hỗ trợ tài khoản chính và sandbox).
//!
//! - Client hỏi bằng ack: `codex:auth:status`, `codex:auth:start`, `codex:auth:cancel`, `codex:auth:logout`.
//!   Payload tùy chọn `{ accountId? }`; thiếu payload hoặc thiếu `accountId` áp dụng cho tài khoản chính Main.
//!   Mỗi ack trả `CodexAuthEvent` kèm `accountId` (cùng dạng với REST `/api/codex/auth/*`).
//! - Server đẩy `codex:auth:update` khi trạng thái đổi, và đẩy trạng thái hiện tại của Main cùng các
//!   tài khoản sandbox đã có trạng thái khi client kết nối.

use crate::codex_auth::{self, CodexAuthEvent};
use serde::Deserialize;
use socketioxide::extract::{AckSender, SocketRef, TryData};

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CodexAuthSocketRequest {
    #[serde(default, alias = "account_id")]
    account_id: Option<String>,
}

fn account_from_try(req: TryData<CodexAuthSocketRequest>) -> Option<String> {
    req.0
        .ok()
        .and_then(|r| codex_auth::normalize_account_id(r.account_id.as_deref()))
}

/// Gắn handler Codex vào socket vừa kết nối và đẩy trạng thái hiện tại cho client
pub fn register(socket: &SocketRef) {
    let _ = socket.emit("codex:auth:update", &codex_auth::current());
    for ev in codex_auth::sandbox_snapshots() {
        let _ = socket.emit("codex:auth:update", &ev);
    }

    socket.on(
        "codex:auth:status",
        move |req: TryData<CodexAuthSocketRequest>, ack: AckSender| async move {
            let account = account_from_try(req);
            let ev = codex_auth::status_for(account.as_deref()).await;
            let _ = ack.send(&ev);
        },
    );

    socket.on(
        "codex:auth:start",
        move |req: TryData<CodexAuthSocketRequest>, ack: AckSender| async move {
            let account = account_from_try(req);
            let ev = codex_auth::start_login_for(account.as_deref()).await;
            let _ = ack.send(&ev);
        },
    );

    socket.on(
        "codex:auth:cancel",
        move |req: TryData<CodexAuthSocketRequest>, ack: AckSender| async move {
            let account = account_from_try(req);
            let ev: CodexAuthEvent = codex_auth::cancel_login_for(account.as_deref()).await;
            let _ = ack.send(&ev);
        },
    );

    socket.on(
        "codex:auth:logout",
        move |req: TryData<CodexAuthSocketRequest>, ack: AckSender| async move {
            let account = account_from_try(req);
            let ev = codex_auth::logout_for(account.as_deref()).await;
            let _ = ack.send(&ev);
        },
    );
}
