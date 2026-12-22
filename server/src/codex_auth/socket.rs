//! Lệnh đăng nhập Codex qua Socket.IO.
//!
//! - Client hỏi bằng ack: `codex:auth:status`, `codex:auth:start`, `codex:auth:cancel`, `codex:auth:logout`.
//!   Mỗi ack trả `CodexAuthEvent` (cùng dạng với REST `/api/codex/auth/*`).
//! - Server đẩy `codex:auth:update` khi trạng thái đổi, và trạng thái hiện tại khi client kết nối.

use crate::codex_auth::{self, CodexAuthEvent};
use socketioxide::extract::{AckSender, SocketRef};

/// Gắn handler Codex vào socket vừa kết nối và đẩy trạng thái hiện tại cho client
pub fn register(socket: &SocketRef) {
    let _ = socket.emit("codex:auth:update", &codex_auth::current());

    socket.on("codex:auth:status", move |ack: AckSender| async move {
        let ev = codex_auth::status().await;
        let _ = ack.send(&ev);
    });

    socket.on("codex:auth:start", move |ack: AckSender| async move {
        let ev = codex_auth::start_login().await;
        let _ = ack.send(&ev);
    });

    socket.on("codex:auth:cancel", move |ack: AckSender| async move {
        let ev: CodexAuthEvent = codex_auth::cancel_login().await;
        let _ = ack.send(&ev);
    });

    socket.on("codex:auth:logout", move |ack: AckSender| async move {
        let ev = codex_auth::logout().await;
        let _ = ack.send(&ev);
    });
}
