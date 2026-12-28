//! Thông điệp JSON-RPC của `codex app-server` (stdio, JSONL, KHÔNG có trường `jsonrpc`).
//!
//! Đúng dạng mà extension OpenAI Codex gửi: `{"id", "method", "params"}` cho request,
//! `{"method", "params"}` cho notification, và `{"id", "result"|"error"}` cho response.
//! Server cũng có thể gửi request tới client (ví dụ xin duyệt lệnh): dòng có cả `id` lẫn `method`.

use serde_json::{json, Value};

/// Lỗi trả về trong response `error` của JSON-RPC
#[derive(Debug, Clone, PartialEq)]
pub struct RpcError {
    pub code: i64,
    pub message: String,
}

impl std::fmt::Display for RpcError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{} (mã {})", self.message, self.code)
    }
}

/// Sự kiện từ server mà client không yêu cầu trực tiếp: notification và server-request
#[derive(Debug, Clone, PartialEq)]
pub enum CodexEvent {
    /// Thông báo một chiều (ví dụ `turn/started`, `item/agentMessage/delta`)
    Notification { method: String, params: Value },
    /// Server hỏi client và chờ phản hồi qua `respond(id, result)` (ví dụ `item/commandExecution/requestApproval`)
    ServerRequest {
        id: Value,
        method: String,
        params: Value,
    },
}

/// Sự kiện từ `codex app-server` có gắn tài khoản nguồn (`None` = Main, `Some(id)` = sandbox).
///
/// Giữ nguyên enum [`CodexEvent`] để tương thích ngược với người nghe cũ (`codex_auth`,
/// `chat/codex_session`), đồng thời gắn `account: Option<String>` cho bộ nghe đa tài khoản lọc đúng nguồn.
#[derive(Debug, Clone, PartialEq)]
pub struct CodexAccountEvent {
    /// Tài khoản phát sinh sự kiện (`None` = tài khoản chính Main, `Some(id)` = tài khoản sandbox).
    pub account: Option<String>,
    /// Nội dung sự kiện JSON-RPC (`Notification` hoặc `ServerRequest`).
    pub event: CodexEvent,
}

impl CodexAccountEvent {
    pub fn new(account: Option<String>, event: CodexEvent) -> Self {
        Self { account, event }
    }

    /// Id tài khoản nguồn (`None` = tài khoản chính Main).
    pub fn account(&self) -> Option<&str> {
        self.account.as_deref()
    }

    /// Sự kiện phát ra từ tài khoản chính Main (`account.is_none()`).
    pub fn is_main(&self) -> bool {
        self.account.is_none()
    }

    /// Sự kiện khớp tài khoản đích sau chuẩn hóa (`None`/rỗng/`"main"` đều là Main).
    pub fn matches_account(&self, target: Option<&str>) -> bool {
        let norm = target
            .map(str::trim)
            .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("main"));
        self.account.as_deref() == norm
    }
}

/// Kết quả phân tích một dòng stdout
#[derive(Debug, Clone, PartialEq)]
pub enum Incoming {
    /// Phản hồi cho request của client. `key` là `id` đã chuẩn hóa (xem [`id_key`]).
    Response {
        key: String,
        result: Result<Value, RpcError>,
    },
    Event(CodexEvent),
}

/// Khóa ghép id: biểu diễn JSON của id (`1` → `"1"`, `"abc"` → `"\"abc\""`). Id client gửi đi là số,
/// server trả lại đúng giá trị đó nên hai bên khớp nhau bằng chuỗi này.
pub fn id_key(id: &Value) -> String {
    id.to_string()
}

/// Dòng JSON cho request có id
pub fn request_line(id: u64, method: &str, params: &Value) -> String {
    json!({ "id": id, "method": method, "params": params }).to_string()
}

/// Dòng JSON cho notification (không có id, không chờ phản hồi)
pub fn notification_line(method: &str) -> String {
    json!({ "method": method }).to_string()
}

/// Dòng JSON trả lời một server-request đã nhận (`id` lấy nguyên từ yêu cầu của server)
pub fn response_line(id: &Value, result: &Value) -> String {
    json!({ "id": id, "result": result }).to_string()
}

/// Phân tích một dòng stdout. Dòng không phải JSON hoặc không đúng dạng thì trả `None` (bỏ qua).
pub fn parse_line(line: &str) -> Option<Incoming> {
    let v: Value = serde_json::from_str(line.trim()).ok()?;
    let obj = v.as_object()?;
    let method = obj.get("method").and_then(Value::as_str);
    match (obj.get("id"), method) {
        // Có id và method: server gọi client
        (Some(id), Some(method)) => Some(Incoming::Event(CodexEvent::ServerRequest {
            id: id.clone(),
            method: method.to_string(),
            params: obj.get("params").cloned().unwrap_or(Value::Null),
        })),
        // Chỉ có method: notification
        (None, Some(method)) => Some(Incoming::Event(CodexEvent::Notification {
            method: method.to_string(),
            params: obj.get("params").cloned().unwrap_or(Value::Null),
        })),
        // Có id, không có method: phản hồi
        (Some(id), None) => {
            let key = id_key(id);
            if let Some(err) = obj.get("error") {
                return Some(Incoming::Response {
                    key,
                    result: Err(parse_error(err)),
                });
            }
            Some(Incoming::Response {
                key,
                result: Ok(obj.get("result").cloned().unwrap_or(Value::Null)),
            })
        }
        (None, None) => None,
    }
}

fn parse_error(err: &Value) -> RpcError {
    RpcError {
        code: err.get("code").and_then(Value::as_i64).unwrap_or(-32000),
        message: err
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("lỗi không rõ")
            .to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn request_line_carries_numeric_id_and_method() {
        let line = request_line(7, "model/list", &json!({}));
        let v: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(v["id"], json!(7));
        assert_eq!(v["method"], "model/list");
        assert!(v.get("jsonrpc").is_none());
    }

    #[test]
    fn response_matches_request_id_key() {
        // Server trả lại đúng id số đã gửi
        let sent = request_line(12, "account/read", &json!({}));
        let sent_id = serde_json::from_str::<Value>(&sent).unwrap()["id"].clone();
        let reply = r#"{"id":12,"result":{"account":null}}"#;
        match parse_line(reply).expect("phản hồi hợp lệ") {
            Incoming::Response { key, result } => {
                assert_eq!(key, id_key(&sent_id));
                assert_eq!(result.unwrap()["account"], Value::Null);
            }
            other => panic!("cần Response, được {other:?}"),
        }
    }

    #[test]
    fn string_ids_are_kept_distinct_from_numeric_ones() {
        assert_ne!(id_key(&json!("1")), id_key(&json!(1)));
    }

    #[test]
    fn error_response_is_parsed() {
        let reply = r#"{"id":3,"error":{"code":-32600,"message":"Invalid request"}}"#;
        match parse_line(reply).unwrap() {
            Incoming::Response { key, result } => {
                assert_eq!(key, "3");
                assert_eq!(
                    result.unwrap_err(),
                    RpcError {
                        code: -32600,
                        message: "Invalid request".into()
                    }
                );
            }
            other => panic!("cần Response lỗi, được {other:?}"),
        }
    }

    #[test]
    fn notification_is_parsed_without_id() {
        let line = r#"{"method":"turn/started","params":{"threadId":"t1"}}"#;
        assert_eq!(
            parse_line(line),
            Some(Incoming::Event(CodexEvent::Notification {
                method: "turn/started".into(),
                params: json!({"threadId": "t1"}),
            }))
        );
    }

    #[test]
    fn server_request_has_id_and_method() {
        let line = r#"{"id":"req-9","method":"item/commandExecution/requestApproval","params":{"itemId":"i"}}"#;
        assert_eq!(
            parse_line(line),
            Some(Incoming::Event(CodexEvent::ServerRequest {
                id: json!("req-9"),
                method: "item/commandExecution/requestApproval".into(),
                params: json!({"itemId": "i"}),
            }))
        );
    }

    #[test]
    fn response_line_echoes_server_id() {
        let line = response_line(&json!("req-9"), &json!({"decision": "accept"}));
        let v: Value = serde_json::from_str(&line).unwrap();
        assert_eq!(v["id"], "req-9");
        assert_eq!(v["result"]["decision"], "accept");
    }

    #[test]
    fn notification_line_has_no_id() {
        let v: Value = serde_json::from_str(&notification_line("initialized")).unwrap();
        assert_eq!(v["method"], "initialized");
        assert!(v.get("id").is_none());
    }

    #[test]
    fn garbage_and_empty_objects_are_ignored() {
        assert_eq!(parse_line("không phải JSON"), None);
        assert_eq!(parse_line("[1,2,3]"), None);
        assert_eq!(parse_line("{}"), None);
    }

    #[test]
    fn account_event_matches_main_and_sandbox_accounts() {
        let ev = CodexEvent::Notification {
            method: "account/updated".into(),
            params: json!({}),
        };
        let main_ev = CodexAccountEvent::new(None, ev.clone());
        assert!(main_ev.is_main());
        assert_eq!(main_ev.account(), None);
        assert!(main_ev.matches_account(None));
        assert!(main_ev.matches_account(Some("")));
        assert!(main_ev.matches_account(Some("main")));
        assert!(!main_ev.matches_account(Some("sb-a")));

        let sb_ev = CodexAccountEvent::new(Some("sb-a".into()), ev);
        assert!(!sb_ev.is_main());
        assert_eq!(sb_ev.account(), Some("sb-a"));
        assert!(sb_ev.matches_account(Some("sb-a")));
        assert!(sb_ev.matches_account(Some(" sb-a ")));
        assert!(!sb_ev.matches_account(None));
        assert!(!sb_ev.matches_account(Some("sb-b")));
    }
}
