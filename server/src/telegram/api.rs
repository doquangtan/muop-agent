//! Gọi Telegram Bot API (`https://api.telegram.org/bot<TOKEN>/<method>`).
//! Phần truyền HTTP (curl, che token) dùng chung ở `crate::bot_http`.

use crate::bot_http;
use crate::zalobot::Verification;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

pub const API_BASE: &str = "https://api.telegram.org";
/// Giới hạn nội dung một tin nhắn của Telegram sau khi phân tích thực thể (ký tự)
pub const TEXT_MAX_CHARS: usize = 4096;

/// Một lệnh slash trong menu của Telegram Bot (`BotCommand`).
/// `command` dài 1..32 ký tự (`a-z`, `0-9`, `_`, không có `/`), `description` dài 1..256 ký tự.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BotCommand {
    pub command: String,
    pub description: String,
}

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

/// Các scope mức bot có độ ưu tiên cao hơn `default` trong Telegram Bot API.
/// Nếu còn lệnh cũ ở đây (ví dụ từ BotFather hoặc bản cũ), menu trong chat riêng sẽ bị đè.
pub const SHADOWING_COMMAND_SCOPES: &[&str] = &[
    "all_private_chats",
    "all_group_chats",
    "all_chat_administrators",
];

fn scope_body(scope_type: Option<&str>) -> serde_json::Map<String, Value> {
    let mut map = serde_json::Map::new();
    if let Some(scope) = scope_type {
        map.insert("scope".to_string(), json!({ "type": scope }));
    }
    map
}

/// `getMyCommands` theo scope (`None` là scope mặc định `default`)
pub fn get_my_commands_in_scope(token: &str, scope_type: Option<&str>) -> Result<Value, String> {
    call(
        token,
        "getMyCommands",
        &Value::Object(scope_body(scope_type)),
    )
}

/// `setMyCommands` theo scope (`None` là scope mặc định `default`)
pub fn set_my_commands_in_scope(
    token: &str,
    scope_type: Option<&str>,
    commands: &[BotCommand],
) -> Result<Value, String> {
    let mut body = scope_body(scope_type);
    body.insert("commands".to_string(), json!(commands));
    call(token, "setMyCommands", &Value::Object(body))
}

/// `deleteMyCommands` theo scope (`None` là scope mặc định `default`)
pub fn delete_my_commands_in_scope(token: &str, scope_type: Option<&str>) -> Result<Value, String> {
    call(
        token,
        "deleteMyCommands",
        &Value::Object(scope_body(scope_type)),
    )
}

/// `getMyCommands`: đọc danh sách lệnh slash hiện tại của bot ở scope mặc định
pub fn get_my_commands(token: &str) -> Result<Value, String> {
    get_my_commands_in_scope(token, None)
}

/// `setMyCommands`: cập nhật danh sách lệnh slash hiển thị khi người dùng gõ `/`
pub fn set_my_commands(token: &str, commands: &[BotCommand]) -> Result<Value, String> {
    set_my_commands_in_scope(token, None, commands)
}

/// `deleteMyCommands`: xóa danh sách lệnh slash của bot ở scope mặc định
pub fn delete_my_commands(token: &str) -> Result<Value, String> {
    delete_my_commands_in_scope(token, None)
}

/// `getChatMenuButton`: đọc kiểu nút Menu mặc định của bot (`commands`, `default`, `web_app`)
pub fn get_chat_menu_button(token: &str) -> Result<Value, String> {
    call(token, "getChatMenuButton", &json!({}))
}

/// `setChatMenuButton`: đặt nút Menu mặc định của bot thành danh sách lệnh slash (`commands`)
pub fn set_chat_menu_button_commands(token: &str) -> Result<Value, String> {
    call(
        token,
        "setChatMenuButton",
        &json!({ "menu_button": { "type": "commands" } }),
    )
}

/// Đọc trường `result.type` từ phản hồi `getChatMenuButton`
pub fn parse_menu_button_type(resp: &Value) -> Result<&str, String> {
    if let Some(err) = api_error(resp) {
        return Err(format!("Telegram từ chối getChatMenuButton: {err}"));
    }
    resp.get("result")
        .and_then(|r| r.get("type"))
        .and_then(Value::as_str)
        .ok_or_else(|| "Phản hồi getChatMenuButton thiếu result.type".to_string())
}

/// Đọc danh sách `BotCommand` từ phản hồi `getMyCommands`
pub fn parse_my_commands(resp: &Value) -> Result<Vec<BotCommand>, String> {
    if let Some(err) = api_error(resp) {
        return Err(format!("Telegram từ chối getMyCommands: {err}"));
    }
    let result = resp
        .get("result")
        .ok_or_else(|| "Phản hồi getMyCommands thiếu result".to_string())?;
    serde_json::from_value(result.clone())
        .map_err(|e| format!("Không đọc được danh sách lệnh từ getMyCommands: {e}"))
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

    #[test]
    fn parse_my_commands_reads_result_and_rejects_api_error() {
        let ok_resp = json!({
            "ok": true,
            "result": [
                { "command": "dir", "description": "Liệt kê project" },
                { "command": "help", "description": "Xem hướng dẫn", "is_ephemeral": false }
            ]
        });
        assert_eq!(
            parse_my_commands(&ok_resp).unwrap(),
            vec![
                BotCommand {
                    command: "dir".into(),
                    description: "Liệt kê project".into(),
                },
                BotCommand {
                    command: "help".into(),
                    description: "Xem hướng dẫn".into(),
                },
            ]
        );
        let err_resp = json!({ "ok": false, "description": "Unauthorized" });
        assert!(parse_my_commands(&err_resp).is_err());
    }

    #[test]
    fn parse_menu_button_type_reads_type_and_rejects_errors() {
        assert_eq!(
            parse_menu_button_type(&json!({ "ok": true, "result": { "type": "commands" } }))
                .unwrap(),
            "commands"
        );
        assert!(parse_menu_button_type(&json!({ "ok": false, "description": "Bad" })).is_err());
        assert!(parse_menu_button_type(&json!({ "ok": true, "result": {} })).is_err());
    }

    #[test]
    fn scope_body_omits_scope_for_default_and_serializes_type_for_override() {
        assert_eq!(Value::Object(scope_body(None)), json!({}));
        assert_eq!(
            Value::Object(scope_body(Some("all_private_chats"))),
            json!({ "scope": { "type": "all_private_chats" } })
        );
    }
}
