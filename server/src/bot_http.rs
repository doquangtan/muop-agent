//! Gọi HTTP API của các bot chat (Zalo, Telegram) bằng `curl`.
//!
//! Dùng `curl` (đã có sẵn trên máy, như cài đặt agent): reqwest của dự án không bật TLS.
//! Cấu hình (URL chứa token, body JSON) truyền qua stdin bằng `curl -K -`, nên token không lộ trên dòng lệnh
//! (`ps`). Thông báo lỗi của curl được che token trước khi trả về.

use serde_json::Value;
use std::io::Write;
use std::process::{Command, Stdio};

/// POST một JSON tới `url` (URL có thể chứa token). `label` là tên dịch vụ dùng trong thông báo lỗi.
/// Trả về JSON phản hồi (kể cả `ok: false`); lỗi mạng hoặc phản hồi không phải JSON trả `Err` tiếng Việt.
pub fn post_json(url: &str, token: &str, body: &Value, label: &str) -> Result<Value, String> {
    let config = curl_config(url, &body.to_string());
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
            "Không gọi được {label}: {}",
            scrub(stderr.trim(), token)
        ));
    }
    serde_json::from_slice::<Value>(&output.stdout).map_err(|_| {
        format!(
            "{label} không trả về JSON: {}",
            scrub(&String::from_utf8_lossy(&output.stdout), token)
                .chars()
                .take(200)
                .collect::<String>()
        )
    })
}

/// GET một tệp nhị phân (URL có thể chứa token). Trả về nội dung; vượt `max_bytes` hoặc lỗi HTTP thì `Err`.
/// Thông báo lỗi được che token như `post_json`.
pub fn get_bytes(url: &str, token: &str, max_bytes: usize, label: &str) -> Result<Vec<u8>, String> {
    let config = format!("url = \"{}\"\nsilent\nfail\nmax-time = 60\n", escape(url));
    let mut child = Command::new("curl")
        .args(["-K", "-"])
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
            "Không tải được tệp từ {label}: {}",
            scrub(stderr.trim(), token)
        ));
    }
    if output.stdout.len() > max_bytes {
        return Err(format!("Tệp từ {label} vượt quá {max_bytes} byte"));
    }
    Ok(output.stdout)
}

/// Thông báo lỗi của phản hồi `ok: false` (nếu có); `None` khi `ok` là true.
/// `fallback` dùng khi phản hồi không có mô tả lỗi nào.
pub fn api_error(resp: &Value, fallback: &str) -> Option<String> {
    if resp.get("ok").and_then(Value::as_bool) == Some(true) {
        return None;
    }
    let desc = ["description", "message", "error"]
        .iter()
        .filter_map(|k| resp.get(*k).and_then(Value::as_str))
        .find(|s| !s.trim().is_empty())
        .unwrap_or(fallback);
    Some(desc.to_string())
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
    use serde_json::json;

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
    fn api_error_reads_description_or_fallback() {
        assert_eq!(api_error(&json!({"ok": true}), "x"), None);
        assert_eq!(
            api_error(&json!({"ok": false, "description": "Unauthorized"}), "x").as_deref(),
            Some("Unauthorized")
        );
        assert_eq!(
            api_error(&json!({}), "fallback").as_deref(),
            Some("fallback")
        );
    }
}
