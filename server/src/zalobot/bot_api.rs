//! Gọi Zalo Bot API (`https://bot-api.zaloplatforms.com/bot<TOKEN>/<method>`).
//! Phần truyền HTTP (curl, che token) dùng chung ở `crate::bot_http`.

use crate::bot_http;
use serde_json::{json, Value};

pub const BOT_API_BASE: &str = "https://bot-api.zaloplatforms.com";
/// Giới hạn nội dung một tin nhắn của Zalo (ký tự)
pub const TEXT_MAX_CHARS: usize = 2000;

/// Gọi một method của Bot API. Trả về JSON phản hồi (kể cả `ok: false`); lỗi mạng trả `Err` tiếng Việt.
pub fn call(token: &str, method: &str, body: &Value) -> Result<Value, String> {
    if token.trim().is_empty() {
        return Err("Chưa nhập BOT_TOKEN".to_string());
    }
    let url = format!("{BOT_API_BASE}/bot{token}/{method}");
    bot_http::post_json(&url, token, body, "Zalo")
}

/// Thông báo lỗi của phản hồi `ok: false` (nếu có); `None` khi `ok` là true
pub fn api_error(resp: &Value) -> Option<String> {
    bot_http::api_error(resp, "Zalo từ chối yêu cầu")
}

/// `getMe`: thông tin bot (`result`: `id`, `display_name`, `account_name`). Dùng để hiện bot là ai.
pub fn get_me(token: &str) -> Result<Value, String> {
    call(token, "getMe", &json!({}))
}

/// `setWebhook`: đăng ký `url` và `secret_token`. Zalo lưu URL ngay cả khi kiểm tra thất bại.
pub fn set_webhook(token: &str, url: &str, secret: &str) -> Result<Value, String> {
    call(
        token,
        "setWebhook",
        &json!({ "url": url, "secret_token": secret }),
    )
}

/// `sendMessage` với `parse_mode: html`. Dùng `chat_id` = `chat.id` của sự kiện webhook.
/// Chỉ các thẻ trong tài liệu được giữ (xem `zalobot::html`).
pub fn send_html(token: &str, chat_id: &str, html: &str) -> Result<Value, String> {
    call(
        token,
        "sendMessage",
        &json!({ "chat_id": chat_id, "text": html, "parse_mode": "html" }),
    )
}

/// `sendChatAction`: hiện trạng thái trong nhóm, ví dụ `typing` (đang nhập). Theo tài liệu Zalo
/// (`/docs/BOT/apis/sendChatAction`) body gồm `chat_id` và `action`; phản hồi `{"ok": true}`.
pub fn send_chat_action(token: &str, chat_id: &str, action: &str) -> Result<Value, String> {
    call(
        token,
        "sendChatAction",
        &json!({ "chat_id": chat_id, "action": action }),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_token_is_rejected_before_curl() {
        assert!(call("  ", "getMe", &json!({})).is_err());
    }

    #[test]
    fn zalo_fallback_message_when_no_description() {
        assert_eq!(
            api_error(&json!({})).as_deref(),
            Some("Zalo từ chối yêu cầu")
        );
    }
}
