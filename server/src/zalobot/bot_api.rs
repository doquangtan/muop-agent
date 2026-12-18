//! Gọi Zalo Bot API (`https://bot-api.zaloplatforms.com/bot<TOKEN>/<method>`).
//!
//! Dùng `curl` (đã có sẵn trên máy, như cài đặt agent): reqwest của dự án không bật TLS.
//! Cấu hình (URL chứa token, body JSON) truyền qua stdin bằng `curl -K -`, nên token không lộ trên dòng lệnh
//! (`ps`). Thông báo lỗi của curl được che token trước khi trả về.

use serde_json::{json, Value};
use std::io::Write;
use std::process::{Command, Stdio};

pub const BOT_API_BASE: &str = "https://bot-api.zaloplatforms.com";
/// Giới hạn nội dung một tin nhắn của Zalo (ký tự)
pub const TEXT_MAX_CHARS: usize = 2000;

/// Gọi một method của Bot API. Trả về JSON phản hồi (kể cả `ok: false`); lỗi mạng trả `Err` tiếng Việt.
pub fn call(token: &str, method: &str, body: &Value) -> Result<Value, String> {
    if token.trim().is_empty() {
        return Err("Chưa nhập BOT_TOKEN".to_string());
    }
    let url = format!("{BOT_API_BASE}/bot{token}/{method}");
    let config = curl_config(&url, &body.to_string());
    let mut child = Command::new("curl")
        .args(["-sS", "--max-time", "30", "-K", "-"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("Không chạy được curl: {e}"))?;
    if let Some(mut stdin) = child.stdin.take() {
        let _ = stdin.write_all(config.as_bytes());
    }
    let output = child
        .wait_with_output()
        .map_err(|e| format!("curl lỗi: {e}"))?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!(
            "Không gọi được Zalo: {}",
            scrub(stderr.trim(), token)
        ));
    }
    serde_json::from_slice::<Value>(&output.stdout).map_err(|_| {
        format!(
            "Zalo không trả về JSON: {}",
            scrub(&String::from_utf8_lossy(&output.stdout), token)
                .chars()
                .take(200)
                .collect::<String>()
        )
    })
}

/// Thông báo lỗi của phản hồi `ok: false` (nếu có); `None` khi `ok` là true
pub fn api_error(resp: &Value) -> Option<String> {
    if resp.get("ok").and_then(Value::as_bool) == Some(true) {
        return None;
    }
    let desc = ["description", "message", "error"]
        .iter()
        .filter_map(|k| resp.get(*k).and_then(Value::as_str))
        .find(|s| !s.trim().is_empty())
        .unwrap_or("Zalo từ chối yêu cầu");
    Some(desc.to_string())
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

/// Nội dung cấu hình curl: URL, header JSON, body. Chuỗi được escape theo cú pháp của file cấu hình curl.
fn curl_config(url: &str, body: &str) -> String {
    format!(
        "url = \"{}\"\nrequest = \"POST\"\nheader = \"Content-Type: application/json\"\ndata = \"{}\"\nsilent\n",
        escape(url),
        escape(body)
    )
}

/// Escape cho chuỗi trong dấu nháy kép của file cấu hình curl
fn escape(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len() + 8);
    for c in raw.chars() {
        match c {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            other => out.push(other),
        }
    }
    out
}

/// Che token trong thông báo lỗi (token nằm trong URL)
fn scrub(text: &str, token: &str) -> String {
    if token.is_empty() {
        text.to_string()
    } else {
        text.replace(token, "***")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn escape_keeps_json_valid_inside_curl_config() {
        let body = json!({"text": "a \"quoted\"\nline \\ x"}).to_string();
        let cfg = curl_config("https://h/bot1/sendMessage", &body);
        // Dòng data phải kết thúc bằng dấu nháy đóng không bị escape
        let data_line = cfg.lines().find(|l| l.starts_with("data = ")).unwrap();
        assert!(data_line.ends_with('"'));
        assert!(data_line.contains("\\\\ x"));
        assert!(data_line.contains("\\n"));
        // Mỗi tùy chọn một dòng: escape không được sinh thêm xuống dòng thật
        assert_eq!(cfg.lines().count(), 5);
    }

    #[test]
    fn scrub_hides_token() {
        assert_eq!(scrub("error for bot123:ABC", "123:ABC"), "error for bot***");
    }

    #[test]
    fn api_error_reads_description() {
        assert_eq!(api_error(&json!({"ok": true})), None);
        assert_eq!(
            api_error(&json!({"ok": false, "description": "Unauthorized"})).as_deref(),
            Some("Unauthorized")
        );
        assert!(api_error(&json!({})).is_some());
    }
}
