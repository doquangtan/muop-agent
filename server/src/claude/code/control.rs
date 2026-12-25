//! Kênh điều khiển (control protocol) của Claude Code CLI cho các truy vấn KHÔNG tạo lượt chat.
//!
//! Giống SDK mà extension Claude Code dùng: CLI chạy ở chế độ stream-json (không `-p`), server ghi
//! `control_request` lên stdin và đọc `control_response` từ stdout. Dùng để lấy:
//! - `initialize`: danh sách model (`models`), tài khoản (`account`). Không gọi model nên không tốn token.
//! - `get_usage`: cửa sổ giới hạn 5 giờ / tuần (`rate_limits`). Không gọi model.
//!
//! Mỗi truy vấn chạy một tiến trình CLI ngắn: gửi các yêu cầu theo thứ tự, đóng stdin và chờ CLI thoát.
//! Không có lượt nào, nên không có phiên nào được ghi vào `~/.claude/projects` (`--no-session-persistence`).

use super::cli::claude_bin;
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

/// Thời gian tối đa cho cả truy vấn (CLI khởi động + các yêu cầu)
const QUERY_TIMEOUT: Duration = Duration::from_secs(30);

/// Kết quả: `response` của `initialize` và phản hồi của từng yêu cầu con theo thứ tự đã gửi.
pub struct ControlReplies {
    pub init: Value,
    pub replies: Vec<(String, Result<Value, String>)>,
}

/// Chạy `initialize` rồi lần lượt các subtype trong `subtypes` (ví dụ `"get_usage"`).
/// Lỗi khi không chạy được CLI hoặc hết thời gian thì trả `Err`.
pub fn query(subtypes: &[&str]) -> Result<ControlReplies, String> {
    // Thư mục dữ liệu của server, không phải project: CLI không đọc CLAUDE.md của một project nào
    let cwd = crate::infra::paths::app_data_dir();
    query_with(&[], &cwd.to_string_lossy(), subtypes)
}

/// Giống [`query`] nhưng nạp lại một conversation (`--resume <id>`) trong thư mục `cwd` của nó, để các
/// truy vấn phụ thuộc phiên (ví dụ `get_context_usage`) tính trên đúng lịch sử, CLAUDE.md, skill và MCP.
/// `extra_args` là tham số thêm (model, `--resume`, `--add-dir`...). Không gọi model, không ghi transcript.
pub fn query_session(
    extra_args: &[String],
    cwd: &str,
    subtypes: &[&str],
) -> Result<ControlReplies, String> {
    query_with(extra_args, cwd, subtypes)
}

fn query_with(
    extra_args: &[String],
    cwd: &str,
    subtypes: &[&str],
) -> Result<ControlReplies, String> {
    let bin = claude_bin()?;
    let mut child = Command::new(&bin)
        .args([
            "--output-format",
            "stream-json",
            "--verbose",
            "--input-format",
            "stream-json",
            "--no-session-persistence",
        ])
        .args(extra_args)
        .current_dir(cwd)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("Không chạy được Claude Code CLI: {e}"))?;

    let result = run(&mut child, subtypes);
    // Đóng stdin để CLI thoát; nếu còn sống sau một lúc thì dừng (truy vấn này không chạy tool)
    drop(child.stdin.take());
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break,
            _ if Instant::now() >= deadline => {
                let _ = child.kill();
                let _ = child.wait();
                break;
            }
            _ => thread::sleep(Duration::from_millis(50)),
        }
    }
    result
}

fn run(child: &mut Child, subtypes: &[&str]) -> Result<ControlReplies, String> {
    let stdout = child.stdout.take().ok_or("không đọc được stdout của CLI")?;
    let (tx, rx) = mpsc::channel::<String>();
    thread::spawn(move || {
        for line in BufReader::new(stdout).lines().map_while(Result::ok) {
            if tx.send(line).is_err() {
                break;
            }
        }
    });
    let stdin = child.stdin.as_mut().ok_or("không ghi được stdin của CLI")?;
    let deadline = Instant::now() + QUERY_TIMEOUT;

    let init_id = "init-1";
    send_request(stdin, init_id, &json!({ "subtype": "initialize" }))?;
    let init = wait_reply(&rx, init_id, deadline)??;

    let mut replies = Vec::new();
    for (n, sub) in subtypes.iter().enumerate() {
        let id = format!("{sub}-{}", n + 1);
        send_request(stdin, &id, &json!({ "subtype": sub }))?;
        let reply = wait_reply(&rx, &id, deadline).and_then(|r| r.map_err(|e| e.to_string()));
        replies.push((sub.to_string(), reply));
    }
    Ok(ControlReplies { init, replies })
}

fn send_request(stdin: &mut impl Write, request_id: &str, request: &Value) -> Result<(), String> {
    let line = json!({
        "type": "control_request",
        "request_id": request_id,
        "request": request,
    });
    stdin
        .write_all(format!("{line}\n").as_bytes())
        .and_then(|_| stdin.flush())
        .map_err(|e| format!("Không gửi được yêu cầu tới Claude Code CLI: {e}"))
}

/// Chờ `control_response` có đúng `request_id`. Bỏ qua các dòng khác (sự kiện khởi động của CLI).
fn wait_reply(
    rx: &mpsc::Receiver<String>,
    request_id: &str,
    deadline: Instant,
) -> Result<Result<Value, String>, String> {
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err("Claude Code CLI không trả lời kịp".into());
        }
        let line = rx
            .recv_timeout(left)
            .map_err(|_| "Claude Code CLI không trả lời kịp".to_string())?;
        if let Some(reply) = parse_control_response(&line, request_id) {
            return Ok(reply);
        }
    }
}

/// Phân tích một dòng stdout: nếu là `control_response` của `request_id` thì trả về nội dung
/// (`Ok(response)` khi thành công, `Err(message)` khi CLI báo lỗi). Các dòng khác trả về `None`.
pub(crate) fn parse_control_response(
    line: &str,
    request_id: &str,
) -> Option<Result<Value, String>> {
    let v: Value = serde_json::from_str(line.trim()).ok()?;
    if v.get("type").and_then(Value::as_str) != Some("control_response") {
        return None;
    }
    let resp = v.get("response")?;
    if resp.get("request_id").and_then(Value::as_str) != Some(request_id) {
        return None;
    }
    match resp.get("subtype").and_then(Value::as_str) {
        Some("success") => Some(Ok(resp.get("response").cloned().unwrap_or(Value::Null))),
        _ => Some(Err(resp
            .get("error")
            .and_then(Value::as_str)
            .unwrap_or("lỗi không rõ")
            .to_string())),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn success_reply_returns_response_body() {
        let line = r#"{"type":"control_response","response":{"subtype":"success","request_id":"init-1","response":{"models":[]}}}"#;
        let got = parse_control_response(line, "init-1").expect("khớp id");
        assert_eq!(got.unwrap()["models"], json!([]));
    }

    #[test]
    fn error_reply_returns_message() {
        let line = r#"{"type":"control_response","response":{"subtype":"error","request_id":"get_usage-2","error":"Not logged in"}}"#;
        let got = parse_control_response(line, "get_usage-2").expect("khớp id");
        assert_eq!(got.unwrap_err(), "Not logged in");
    }

    #[test]
    fn other_lines_and_other_ids_are_ignored() {
        let other = r#"{"type":"control_response","response":{"subtype":"success","request_id":"x","response":{}}}"#;
        assert!(parse_control_response(other, "init-1").is_none());
        assert!(
            parse_control_response(r#"{"type":"system","subtype":"init"}"#, "init-1").is_none()
        );
        assert!(parse_control_response("không phải JSON", "init-1").is_none());
    }
}
