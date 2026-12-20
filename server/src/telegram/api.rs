//! Gọi Telegram Bot API (`https://api.telegram.org/bot<TOKEN>/<method>`).
//! Phần truyền HTTP (curl, che token) dùng chung ở `crate::bot_http`.

use crate::bot_http;
use crate::zalobot::Verification;
use serde_json::{json, Value};

pub const API_BASE: &str = "https://api.telegram.org";
/// Giới hạn nội dung một tin nhắn của Telegram sau khi phân tích thực thể (ký tự)
pub const TEXT_MAX_CHARS: usize = 4096;

/// Gọi một method của Bot API. Trả về JSON phản hồi (kể cả `ok: false`); lỗi mạng trả `Err` tiếng Việt.
pub fn call(token: &str, method: &str, body: &Value) -> Result<Value, String> {
    if token.trim().is_empty() {
        return Err("Chưa nhập BOT_TOKEN".to_string());
    }
    let url = format!("{API_BASE}/bot{token}/{method}");
    bot_http::post_json(&url, token, body, "Telegram")
}

/// Thông báo lỗi của phản hồi `ok: false` (nếu có); `None` khi `ok` là true
pub fn api_error(resp: &Value) -> Option<String> {
    bot_http::api_error(resp, "Telegram từ chối yêu cầu")
}

/// `getMe`: thông tin bot (dùng để lấy `username` hiển thị và kiểm tra token)
pub fn get_me(token: &str) -> Result<Value, String> {
    call(token, "getMe", &json!({}))
}

/// `getFile`: đường dẫn tệp trên máy chủ Telegram (`result.file_path`) để tải về bằng `download_file`
pub fn get_file(token: &str, file_id: &str) -> Result<Value, String> {
    call(token, "getFile", &json!({ "file_id": file_id }))
}

/// Tải một tệp đã có đường dẫn từ `getFile`. Giới hạn 20 MB như ảnh đính kèm của chat.
pub fn download_file(token: &str, file_path: &str) -> Result<Vec<u8>, String> {
    let url = format!("{API_BASE}/file/bot{token}/{file_path}");
    bot_http::get_bytes(
        &url,
        token,
        crate::chat::attachments::MAX_IMAGE_BYTES,
        "Telegram",
    )
}

/// `setWebhook`: đăng ký `url` với `secret_token`, chỉ nhận cập nhật kiểu `message`
pub fn set_webhook(token: &str, url: &str, secret: &str) -> Result<Value, String> {
    call(
        token,
        "setWebhook",
        &json!({
            "url": url,
            "secret_token": secret,
            "allowed_updates": ["message", "callback_query"],
            "drop_pending_updates": false
        }),
    )
}

/// `getWebhookInfo`: URL đang đăng ký và lỗi gần nhất khi Telegram gọi webhook
pub fn get_webhook_info(token: &str) -> Result<Value, String> {
    call(token, "getWebhookInfo", &json!({}))
}

/// `sendMessage` kèm `reply_markup` (`InlineKeyboardMarkup`) khi có
pub fn send_message_markup(
    token: &str,
    chat_id: &str,
    html: &str,
    markup: Option<&Value>,
) -> Result<Value, String> {
    let mut body = json!({
        "chat_id": chat_id,
        "text": html,
        "parse_mode": "HTML",
        "link_preview_options": { "is_disabled": true }
    });
    if let Some(m) = markup {
        body["reply_markup"] = m.clone();
    }
    call(token, "sendMessage", &body)
}

/// `editMessageText`: đổi nội dung và bàn phím của tin đã gửi (danh sách đổi trang/đổi lựa chọn tại chỗ)
pub fn edit_message_markup(
    token: &str,
    chat_id: &str,
    message_id: i64,
    html: &str,
    markup: Option<&Value>,
) -> Result<Value, String> {
    let mut body = json!({
        "chat_id": chat_id,
        "message_id": message_id,
        "text": html,
        "parse_mode": "HTML",
        "link_preview_options": { "is_disabled": true }
    });
    if let Some(m) = markup {
        body["reply_markup"] = m.clone();
    }
    call(token, "editMessageText", &body)
}

/// `answerCallbackQuery`: bắt buộc gọi sau mỗi lần bấm nút để tắt vòng quay trên nút;
/// `text` (nếu có) hiện thành thông báo ngắn
pub fn answer_callback_query(
    token: &str,
    callback_query_id: &str,
    text: &str,
) -> Result<Value, String> {
    let mut body = json!({ "callback_query_id": callback_query_id });
    if !text.is_empty() {
        body["text"] = json!(text);
    }
    call(token, "answerCallbackQuery", &body)
}

/// Kết quả kiểm tra webhook từ `getWebhookInfo`: đúng URL và không có lỗi gần nhất thì thành công
/// `last_accepted_at` là lần webhook gần nhất đã qua xác thực secret (unix giây). Telegram giữ `last_error`
/// của lần lỗi cuối cho tới khi có lỗi mới, kể cả khi các lần sau đã thành công; lỗi cũ hơn lần nhận gần nhất
/// thì bỏ qua.
pub fn verification_of(
    info: &Value,
    expected_url: &str,
    last_accepted_at: Option<i64>,
) -> Verification {
    let result = info.get("result").cloned().unwrap_or(Value::Null);
    let registered = result.get("url").and_then(Value::as_str).unwrap_or("");
    let last_error = result
        .get("last_error_message")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_string();
    if registered != expected_url {
        return Verification {
            ok: false,
            outcome: "mismatch".to_string(),
            hint: "Telegram chưa ghi nhận đúng địa chỉ webhook".to_string(),
        };
    }
    let error_date = result.get("last_error_date").and_then(Value::as_i64);
    let stale = match (error_date, last_accepted_at) {
        (Some(err), Some(ok)) => ok >= err,
        _ => false,
    };
    if !last_error.is_empty() && !stale {
        return Verification {
            ok: false,
            outcome: "error".to_string(),
            hint: last_error,
        };
    }
    Verification {
        ok: true,
        outcome: "ok".to_string(),
        hint: String::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn empty_token_is_rejected_before_curl() {
        assert!(call("", "getMe", &json!({})).is_err());
    }

    #[test]
    fn verification_accepts_matching_url_without_errors() {
        let info = json!({"ok": true, "result": {"url": "https://h/api/telegram/webhook"}});
        let v = verification_of(&info, "https://h/api/telegram/webhook", None);
        assert!(v.ok);
        assert_eq!(v.outcome, "ok");
    }

    #[test]
    fn verification_reports_last_error() {
        let info = json!({"ok": true, "result": {
            "url": "https://h/api/telegram/webhook",
            "last_error_message": "Wrong response from the webhook: 403 Forbidden"
        }});
        let v = verification_of(&info, "https://h/api/telegram/webhook", None);
        assert!(!v.ok);
        assert!(v.hint.contains("403"));
    }

    #[test]
    fn stale_error_is_ignored_when_a_later_webhook_was_accepted() {
        let info = json!({"ok": true, "result": {
            "url": "https://h/api/telegram/webhook",
            "last_error_date": 1000,
            "last_error_message": "Wrong response from the webhook: 403 Forbidden"
        }});
        assert!(verification_of(&info, "https://h/api/telegram/webhook", Some(1001)).ok);
        // lỗi mới hơn lần nhận gần nhất vẫn là lỗi
        assert!(!verification_of(&info, "https://h/api/telegram/webhook", Some(999)).ok);
    }

    #[test]
    fn verification_reports_mismatched_url() {
        let info = json!({"ok": true, "result": {"url": ""}});
        let v = verification_of(&info, "https://h/api/telegram/webhook", None);
        assert!(!v.ok);
        assert_eq!(v.outcome, "mismatch");
    }

    #[test]
    fn telegram_fallback_message_when_no_description() {
        assert_eq!(
            api_error(&json!({})).as_deref(),
            Some("Telegram từ chối yêu cầu")
        );
    }
}
