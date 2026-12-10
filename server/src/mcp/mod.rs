//! MCP server của máy này (stdio): `muop-agent-server mcp`.
//!
//! Mỗi máy chạy một tiến trình như vậy. Claude CLI khởi chạy nó theo cấu hình user-scope (xem
//! `install.rs`), nên mọi lượt chat Claude trên máy này đều có các tool. Tool chỉ gọi REST của chính
//! máy này (`127.0.0.1`), không mở cổng mới và không ghi gì ngoài job kiểm tra.
//!
//! Lưu ý: chế độ này không được ghi gì ra stdout ngoài khung JSON-RPC, nên không khởi tạo tracing.

pub mod install;

use std::io::{BufRead, Write};
use std::time::Duration;

use serde_json::{json, Value};

/// Tên server trong cấu hình Claude CLI. Tool hiện ra cho model là `mcp__muop-agent__<tool>`.
pub const SERVER_NAME: &str = "muop-agent";
const PROTOCOL_VERSION: &str = "2024-11-05";
const HTTP_TIMEOUT: Duration = Duration::from_secs(30);

/// Nơi tool thực thi. Bản thật gọi REST cục bộ; test dùng bản giả.
pub trait ToolBackend {
    fn call(&self, tool: &str, args: &Value) -> Result<Value, String>;
}

struct RestBackend {
    base: String,
    http: reqwest::blocking::Client,
}

impl RestBackend {
    fn new() -> Self {
        let port = crate::scanner::listen_port();
        Self {
            base: format!("http://127.0.0.1:{port}"),
            http: reqwest::blocking::Client::builder()
                .timeout(HTTP_TIMEOUT)
                .build()
                .expect("không tạo được HTTP client"),
        }
    }

    fn read_json(resp: reqwest::blocking::Response) -> Result<Value, String> {
        resp.json::<Value>()
            .map_err(|e| format!("Máy chủ trả về không đọc được: {e}"))
    }
}

impl ToolBackend for RestBackend {
    fn call(&self, tool: &str, args: &Value) -> Result<Value, String> {
        let job_id = args
            .get("jobId")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        let resp = match tool {
            "verify_start" => {
                let project = args
                    .get("projectPath")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                self.http
                    .post(format!("{}/api/verify/start", self.base))
                    .json(&json!({ "projectPath": project }))
                    .send()
            }
            "verify_status" => self
                .http
                .get(format!("{}/api/verify/status", self.base))
                .query(&[("id", job_id.as_str())])
                .send(),
            "verify_cancel" => self
                .http
                .post(format!("{}/api/verify/cancel", self.base))
                .json(&json!({ "id": job_id }))
                .send(),
            other => return Err(format!("Không có tool {other}")),
        }
        .map_err(|e| format!("Không gọi được muop-agent trên máy này: {e}"))?;
        Self::read_json(resp)
    }
}

/// Định nghĩa tool gửi cho client qua `tools/list`
pub fn tool_definitions() -> Value {
    json!([
        {
            "name": "verify_start",
            "description": "Chạy kiểm tra (phân tích tĩnh, build, test) cho một project trong thư mục project đã chọn. Lệnh lấy từ manifest của project, bạn không truyền lệnh vào được. Bị từ chối nếu Makefile, Cargo.toml, build.rs, pubspec.yaml hay go.mod khác git HEAD (đã sửa mà chưa commit). Chỉ chạy một job cho mỗi project. Trả về jobId; kết quả lấy bằng verify_status vì lệnh có thể chạy vài phút.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "projectPath": {
                        "type": "string",
                        "description": "Đường dẫn tuyệt đối của project"
                    }
                },
                "required": ["projectPath"]
            }
        },
        {
            "name": "verify_status",
            "description": "Xem trạng thái job kiểm tra: running, passed, failed hoặc cancelled, trạng thái và mã thoát từng bước, và phần cuối log.",
            "inputSchema": {
                "type": "object",
                "properties": { "jobId": { "type": "string" } },
                "required": ["jobId"]
            }
        },
        {
            "name": "verify_cancel",
            "description": "Dừng job kiểm tra đang chạy (dừng cả tiến trình con của bước đang chạy).",
            "inputSchema": {
                "type": "object",
                "properties": { "jobId": { "type": "string" } },
                "required": ["jobId"]
            }
        }
    ])
}

/// Tên đầy đủ của tool theo quy ước Claude Code: `mcp__<server>__<tool>`
pub fn full_tool_name(server: &str, tool: &str) -> String {
    format!("mcp__{server}__{tool}")
}

/// Danh mục tool MCP của máy này cho menu "/" của app (cùng dạng `CustomAgentSpec`, kind `mcp`)
pub fn catalog() -> Vec<Value> {
    tool_definitions()
        .as_array()
        .map(|tools| {
            tools
                .iter()
                .filter_map(|t| {
                    let name = t.get("name")?.as_str()?;
                    Some(json!({
                        "name": full_tool_name(SERVER_NAME, name),
                        "description": t.get("description").and_then(Value::as_str).unwrap_or(""),
                        "kind": "mcp",
                        "filePath": SERVER_NAME,
                        "bodyContent": "",
                    }))
                })
                .collect()
        })
        .unwrap_or_default()
}

/// Đảo `expand_mcp_command` cho lịch sử chat: câu đã mở rộng được rút về `/mcp__<server>__<tool> <yêu cầu>`
/// để bong bóng tin nhắn hiện đúng thứ người dùng đã gõ. Văn bản khác giữ nguyên.
pub fn collapse_mcp_expansion(text: &str) -> String {
    const HEAD: &str = "Hãy dùng tool MCP `";
    const SEP: &str = "\n\nYêu cầu: ";
    const EMPTY: &str = "(không có nội dung thêm)";
    let Some(after_head) = text.strip_prefix(HEAD) else {
        return text.to_string();
    };
    let Some(tick) = after_head.find('`') else {
        return text.to_string();
    };
    let token = &after_head[..tick];
    let Some(sep_at) = text.find(SEP) else {
        return text.to_string();
    };
    if !token.starts_with("mcp__") {
        return text.to_string();
    }
    let body = &text[sep_at + SEP.len()..];
    if body == EMPTY || body.trim().is_empty() {
        format!("/{token}")
    } else {
        format!("/{token} {body}")
    }
}

/// Prompt bắt đầu bằng `/mcp__<server>__<tool>` (chọn từ menu "/" của app) được đổi thành yêu cầu rõ ràng để model
/// dùng đúng tool. Trả `None` nếu prompt không phải lệnh MCP.
pub fn expand_mcp_command(text: &str) -> Option<String> {
    let rest_start = text.trim_start().strip_prefix('/')?;
    if !rest_start.starts_with("mcp__") {
        return None;
    }
    let (token, rest) = match rest_start.find(char::is_whitespace) {
        Some(i) => (&rest_start[..i], rest_start[i..].trim()),
        None => (rest_start, ""),
    };
    // Dạng `mcp__<server>__<tool>`: cần đủ hai phần sau tiền tố
    let parts: Vec<&str> = token.splitn(3, "__").collect();
    if parts.len() != 3 || parts[1].is_empty() || parts[2].is_empty() {
        return None;
    }
    let body = if rest.is_empty() {
        "(không có nội dung thêm)"
    } else {
        rest
    };
    Some(format!(
        "Hãy dùng tool MCP `{token}` cho yêu cầu dưới đây. Nếu yêu cầu không nêu rõ tham số (ví dụ projectPath), \
         hãy dùng thư mục làm việc hiện tại.\n\nYêu cầu: {body}"
    ))
}

fn tool_result(text: String, is_error: bool) -> Value {
    json!({
        "content": [{ "type": "text", "text": text }],
        "isError": is_error
    })
}

fn rpc_result(id: &Value, result: Value) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "result": result })
}

fn rpc_error(id: &Value, code: i64, message: &str) -> Value {
    json!({ "jsonrpc": "2.0", "id": id, "error": { "code": code, "message": message } })
}

/// Xử lý một thông điệp JSON-RPC. Trả về `None` với thông báo (không có `id`) và với trường hợp không cần trả lời.
pub fn handle_message(msg: &Value, backend: &dyn ToolBackend) -> Option<Value> {
    let id = msg.get("id").cloned();
    let method = msg.get("method").and_then(Value::as_str).unwrap_or("");
    // Thông báo (không có id) không bao giờ được trả lời
    let id = id?;
    let params = msg.get("params").cloned().unwrap_or(json!({}));
    let response = match method {
        "initialize" => {
            let client_version = params
                .get("protocolVersion")
                .and_then(Value::as_str)
                .unwrap_or(PROTOCOL_VERSION);
            rpc_result(
                &id,
                json!({
                    "protocolVersion": client_version,
                    "capabilities": { "tools": {} },
                    "serverInfo": { "name": SERVER_NAME, "version": env!("CARGO_PKG_VERSION") }
                }),
            )
        }
        "ping" => rpc_result(&id, json!({})),
        "tools/list" => rpc_result(&id, json!({ "tools": tool_definitions() })),
        "tools/call" => {
            let name = params.get("name").and_then(Value::as_str).unwrap_or("");
            let args = params.get("arguments").cloned().unwrap_or(json!({}));
            let known = ["verify_start", "verify_status", "verify_cancel"];
            if !known.contains(&name) {
                rpc_result(&id, tool_result(format!("Không có tool {name}"), true))
            } else {
                match backend.call(name, &args) {
                    Ok(v) => {
                        let is_error = v.get("ok") != Some(&json!(true));
                        let text = serde_json::to_string_pretty(&v).unwrap_or_default();
                        rpc_result(&id, tool_result(text, is_error))
                    }
                    Err(e) => rpc_result(&id, tool_result(e, true)),
                }
            }
        }
        _ => rpc_error(&id, -32601, &format!("Không hỗ trợ phương thức {method}")),
    };
    Some(response)
}

/// Vòng lặp stdio: đọc từng dòng JSON từ stdin, ghi phản hồi ra stdout. Kết thúc khi stdin đóng.
pub fn run_stdio() {
    let backend = RestBackend::new();
    let stdin = std::io::stdin();
    let mut stdout = std::io::stdout();
    for line in stdin.lock().lines() {
        let Ok(line) = line else { break };
        if line.trim().is_empty() {
            continue;
        }
        let response = match serde_json::from_str::<Value>(&line) {
            Ok(msg) => handle_message(&msg, &backend),
            Err(_) => Some(json!({
                "jsonrpc": "2.0",
                "id": null,
                "error": { "code": -32700, "message": "JSON không hợp lệ" }
            })),
        };
        if let Some(resp) = response {
            if writeln!(stdout, "{resp}").is_err() || stdout.flush().is_err() {
                break;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;

    struct FakeBackend {
        calls: RefCell<Vec<(String, Value)>>,
    }

    impl ToolBackend for FakeBackend {
        fn call(&self, tool: &str, args: &Value) -> Result<Value, String> {
            self.calls
                .borrow_mut()
                .push((tool.to_string(), args.clone()));
            Ok(json!({ "ok": true, "jobId": "1-0" }))
        }
    }

    fn fake() -> FakeBackend {
        FakeBackend {
            calls: RefCell::new(Vec::new()),
        }
    }

    #[test]
    fn initialize_reports_tools_capability() {
        let b = fake();
        let msg = json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}});
        let r = handle_message(&msg, &b).unwrap();
        assert_eq!(r["id"], 1);
        assert_eq!(r["result"]["protocolVersion"], "2025-03-26");
        assert!(r["result"]["capabilities"]["tools"].is_object());
        assert_eq!(r["result"]["serverInfo"]["name"], SERVER_NAME);
    }

    #[test]
    fn notifications_get_no_reply() {
        let b = fake();
        let msg = json!({"jsonrpc":"2.0","method":"notifications/initialized"});
        assert!(handle_message(&msg, &b).is_none());
    }

    #[test]
    fn tools_list_exposes_only_verify_tools() {
        let b = fake();
        let r = handle_message(&json!({"jsonrpc":"2.0","id":2,"method":"tools/list"}), &b).unwrap();
        let names: Vec<&str> = r["result"]["tools"]
            .as_array()
            .unwrap()
            .iter()
            .map(|t| t["name"].as_str().unwrap())
            .collect();
        assert_eq!(
            names,
            vec!["verify_start", "verify_status", "verify_cancel"]
        );
    }

    #[test]
    fn tools_call_forwards_arguments_to_backend() {
        let b = fake();
        let msg = json!({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"verify_start","arguments":{"projectPath":"/x/y"}}});
        let r = handle_message(&msg, &b).unwrap();
        assert_eq!(r["result"]["isError"], false);
        let calls = b.calls.borrow();
        assert_eq!(calls[0].0, "verify_start");
        assert_eq!(calls[0].1["projectPath"], "/x/y");
    }

    #[test]
    fn unknown_tool_is_rejected_without_backend_call() {
        let b = fake();
        let msg = json!({"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"exec_any","arguments":{"cmd":"rm -rf /"}}});
        let r = handle_message(&msg, &b).unwrap();
        assert_eq!(r["result"]["isError"], true);
        assert!(b.calls.borrow().is_empty());
    }

    #[test]
    fn failed_result_is_marked_as_error() {
        struct Failing;
        impl ToolBackend for Failing {
            fn call(&self, _: &str, _: &Value) -> Result<Value, String> {
                Ok(json!({ "ok": false, "error": "Manifest khác git HEAD" }))
            }
        }
        let msg = json!({"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"verify_start","arguments":{"projectPath":"/x"}}});
        let r = handle_message(&msg, &Failing).unwrap();
        assert_eq!(r["result"]["isError"], true);
        assert!(r["result"]["content"][0]["text"]
            .as_str()
            .unwrap()
            .contains("git HEAD"));
    }

    #[test]
    fn catalog_lists_tools_with_full_mcp_names() {
        let items = catalog();
        let names: Vec<&str> = items.iter().map(|i| i["name"].as_str().unwrap()).collect();
        assert_eq!(
            names,
            vec![
                "mcp__muop-agent__verify_start",
                "mcp__muop-agent__verify_status",
                "mcp__muop-agent__verify_cancel"
            ]
        );
        assert!(items.iter().all(|i| i["kind"] == "mcp"));
    }

    #[test]
    fn mcp_slash_command_expands_to_explicit_instruction() {
        let out =
            expand_mcp_command("/mcp__muop-agent__verify_start kiểm tra project này").unwrap();
        assert!(out.contains("`mcp__muop-agent__verify_start`"), "{out}");
        assert!(out.ends_with("Yêu cầu: kiểm tra project này"), "{out}");
        let bare = expand_mcp_command("/mcp__muop-agent__verify_status").unwrap();
        assert!(bare.contains("(không có nội dung thêm)"), "{bare}");
    }

    #[test]
    fn expansion_round_trips_to_the_typed_command() {
        let typed = "/mcp__muop-agent__verify_start kiểm tra project này";
        let expanded = expand_mcp_command(typed).unwrap();
        assert_eq!(collapse_mcp_expansion(&expanded), typed);
        let bare = expand_mcp_command("/mcp__muop-agent__verify_status").unwrap();
        assert_eq!(
            collapse_mcp_expansion(&bare),
            "/mcp__muop-agent__verify_status"
        );
        assert_eq!(collapse_mcp_expansion("Tin nhắn thường"), "Tin nhắn thường");
    }

    #[test]
    fn non_mcp_text_is_not_expanded() {
        assert!(expand_mcp_command("/plan làm gì đó").is_none());
        assert!(expand_mcp_command("hỏi bình thường").is_none());
        assert!(expand_mcp_command("/mcp__server__").is_none());
        assert!(expand_mcp_command("/mcp__onlyserver").is_none());
    }

    #[test]
    fn unknown_method_returns_rpc_error() {
        let b = fake();
        let r = handle_message(
            &json!({"jsonrpc":"2.0","id":6,"method":"resources/list"}),
            &b,
        )
        .unwrap();
        assert_eq!(r["error"]["code"], -32601);
    }
}
