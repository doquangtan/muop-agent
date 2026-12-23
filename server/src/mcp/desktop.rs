//! Tool MCP `desk_*`: điều khiển desktop theo ngữ nghĩa trên Linux và macOS.
//!
//! Các tool này không chiếm chuột hay bàn phím của người dùng. Phần ở đây chỉ kiểm tra tham số và
//! chuyển tới REST `/api/desktop/*` của chính máy này; chính sách và thực thi nằm ở `crate::desktop`.

use std::time::Duration;

use serde_json::{json, Map, Value};

use super::RestBackend;

/// Hộp thoại chờ người dùng bấm, lâu hơn timeout mặc định (30 giây) của client HTTP.
pub(super) const DIALOG_HTTP_TIMEOUT: Duration = Duration::from_secs(125);
/// Thời gian chờ tối đa của `desk_dialog` phía máy chủ (giây).
const DIALOG_MAX_WAIT_SECS: u64 = 120;
const MAX_DEPTH: u64 = 8;
const MAX_NODES: u64 = crate::desktop::types::TREE_MAX_NODES as u64;
const MAX_FIND_LIMIT: u64 = 100;

pub(super) const TOOL_NAMES: [&str; 11] = [
    "desk_status",
    "desk_apps",
    "desk_tree",
    "desk_find",
    "desk_act",
    "desk_text",
    "desk_launch",
    "desk_open",
    "desk_notify",
    "desk_dialog",
    "desk_media",
];

pub(super) fn is_desktop_tool(name: &str) -> bool {
    TOOL_NAMES.contains(&name)
}

/// Timeout HTTP riêng của tool; `None` nghĩa là dùng mặc định của client.
pub(super) fn http_timeout(tool: &str) -> Option<Duration> {
    (tool == "desk_dialog").then_some(DIALOG_HTTP_TIMEOUT)
}

fn object_args<'a>(args: &'a Value, tool: &str) -> Result<&'a Map<String, Value>, String> {
    match args {
        Value::Object(map) => Ok(map),
        Value::Null => {
            static EMPTY: std::sync::OnceLock<Map<String, Value>> = std::sync::OnceLock::new();
            Ok(EMPTY.get_or_init(Map::new))
        }
        _ => Err(format!("Tham số của {tool} phải là một object JSON")),
    }
}

/// Chuỗi tùy chọn: vắng hoặc null là `None`; có mặt thì phải là chuỗi không rỗng.
fn opt_str<'a>(map: &'a Map<String, Value>, key: &str) -> Result<Option<&'a str>, String> {
    match map.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::String(s)) if !s.trim().is_empty() => Ok(Some(s.as_str())),
        Some(Value::String(_)) => Err(format!("Tham số '{key}' không được rỗng")),
        Some(_) => Err(format!("Tham số '{key}' phải là chuỗi")),
    }
}

fn req_str<'a>(map: &'a Map<String, Value>, key: &str) -> Result<&'a str, String> {
    opt_str(map, key)?.ok_or_else(|| format!("Thiếu tham số chuỗi '{key}'"))
}

fn opt_bool(map: &Map<String, Value>, key: &str) -> Result<Option<bool>, String> {
    match map.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Bool(b)) => Ok(Some(*b)),
        Some(_) => Err(format!("Tham số '{key}' phải là true hoặc false")),
    }
}

fn opt_uint(
    map: &Map<String, Value>,
    key: &str,
    min: u64,
    max: u64,
) -> Result<Option<u64>, String> {
    match map.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(v) => match v.as_u64() {
            Some(n) if (min..=max).contains(&n) => Ok(Some(n)),
            _ => Err(format!(
                "Tham số '{key}' phải là số nguyên trong khoảng {min}..{max}"
            )),
        },
    }
}

pub fn build_status_enable(args: &Value) -> Result<bool, String> {
    Ok(opt_bool(object_args(args, "desk_status")?, "enableA11y")?.unwrap_or(false))
}

pub fn build_apps_only_with_windows(args: &Value) -> Result<bool, String> {
    Ok(opt_bool(object_args(args, "desk_apps")?, "onlyWithWindows")?.unwrap_or(false))
}

pub fn build_tree_payload(args: &Value) -> Result<Value, String> {
    let map = object_args(args, "desk_tree")?;
    for key in ["ref", "app", "window"] {
        opt_str(map, key)?;
    }
    opt_uint(map, "maxDepth", 0, MAX_DEPTH)?;
    opt_uint(map, "maxNodes", 1, MAX_NODES)?;
    opt_bool(map, "interactiveOnly")?;
    Ok(args.clone())
}

pub fn build_find_payload(args: &Value) -> Result<Value, String> {
    let map = object_args(args, "desk_find")?;
    let mut has_filter = false;
    for key in ["role", "name", "nameContains", "text"] {
        has_filter |= opt_str(map, key)?.is_some();
    }
    for key in ["app", "window"] {
        opt_str(map, key)?;
    }
    if !has_filter {
        return Err(
            "Cần ít nhất một điều kiện tìm: role, name, nameContains hoặc text".to_string(),
        );
    }
    opt_uint(map, "limit", 1, MAX_FIND_LIMIT)?;
    Ok(args.clone())
}

pub fn build_act_payload(args: &Value) -> Result<Value, String> {
    let map = object_args(args, "desk_act")?;
    req_str(map, "ref")?;
    req_str(map, "action")?;
    Ok(args.clone())
}

pub fn build_text_payload(args: &Value) -> Result<Value, String> {
    let map = object_args(args, "desk_text")?;
    req_str(map, "ref")?;
    let op = req_str(map, "op")?;
    match op {
        "get" | "clear" => {}
        "set" | "insert" | "append" => match map.get("text") {
            Some(Value::String(_)) => {}
            _ => return Err(format!("op={op} cần tham số chuỗi 'text'")),
        },
        other => {
            return Err(format!(
                "op không hợp lệ: {other} (get, set, insert, append, clear)"
            ))
        }
    }
    match map.get("position") {
        None | Some(Value::Null) => {}
        Some(v)
            if v.as_i64()
                .is_some_and(|n| (0..=i32::MAX as i64).contains(&n)) =>
        {
            if !matches!(op, "get" | "insert") {
                return Err("position chỉ dùng với op=get hoặc op=insert".to_string());
            }
        }
        Some(_) => return Err("Tham số 'position' phải là số nguyên không âm".to_string()),
    }
    Ok(args.clone())
}

pub fn build_launch_payload(args: &Value) -> Result<Value, String> {
    let map = object_args(args, "desk_launch")?;
    req_str(map, "app")?;
    if let Some(list) = map.get("args").filter(|v| !v.is_null()) {
        let ok = list
            .as_array()
            .is_some_and(|a| a.iter().all(Value::is_string));
        if !ok {
            return Err("Tham số 'args' phải là mảng chuỗi".to_string());
        }
    }
    Ok(args.clone())
}

pub fn build_open_payload(args: &Value) -> Result<Value, String> {
    let map = object_args(args, "desk_open")?;
    req_str(map, "target")?;
    Ok(args.clone())
}

pub fn build_notify_payload(args: &Value) -> Result<Value, String> {
    let map = object_args(args, "desk_notify")?;
    req_str(map, "title")?;
    match map.get("body") {
        None | Some(Value::Null) | Some(Value::String(_)) => {}
        Some(_) => return Err("Tham số 'body' phải là chuỗi".to_string()),
    }
    if let Some(urgency) = opt_str(map, "urgency")? {
        if !matches!(urgency, "low" | "normal" | "critical") {
            return Err(format!(
                "urgency không hợp lệ: {urgency} (low, normal, critical)"
            ));
        }
    }
    Ok(args.clone())
}

pub fn build_dialog_payload(args: &Value) -> Result<Value, String> {
    let map = object_args(args, "desk_dialog")?;
    req_str(map, "text")?;
    opt_str(map, "title")?;
    let kind = opt_str(map, "kind")?.unwrap_or("question");
    if !matches!(kind, "info" | "question" | "entry" | "list") {
        return Err(format!(
            "kind không hợp lệ: {kind} (info, question, entry, list)"
        ));
    }
    match map.get("default") {
        None | Some(Value::Null) | Some(Value::String(_)) => {}
        Some(_) => return Err("Tham số 'default' phải là chuỗi".to_string()),
    }
    let options_len = match map.get("options") {
        None | Some(Value::Null) => None,
        Some(Value::Array(arr)) if arr.iter().all(Value::is_string) => Some(arr.len()),
        Some(_) => return Err("Tham số 'options' phải là mảng chuỗi".to_string()),
    };
    if kind == "list" && options_len.unwrap_or(0) == 0 {
        return Err("kind=list cần mảng 'options' không rỗng".to_string());
    }
    opt_uint(map, "timeoutSecs", 1, DIALOG_MAX_WAIT_SECS)?;
    Ok(args.clone())
}

pub fn build_media_payload(args: &Value) -> Result<Value, String> {
    let map = object_args(args, "desk_media")?;
    let op = req_str(map, "op")?;
    if !matches!(
        op,
        "list" | "status" | "play" | "pause" | "toggle" | "next" | "previous"
    ) {
        return Err(format!(
            "op không hợp lệ: {op} (list, status, play, pause, toggle, next, previous)"
        ));
    }
    opt_str(map, "player")?;
    Ok(args.clone())
}

/// Kiểm tra tham số của một tool POST và trả về body gửi đi.
pub fn build_payload(tool: &str, args: &Value) -> Result<Value, String> {
    match tool {
        "desk_tree" => build_tree_payload(args),
        "desk_find" => build_find_payload(args),
        "desk_act" => build_act_payload(args),
        "desk_text" => build_text_payload(args),
        "desk_launch" => build_launch_payload(args),
        "desk_open" => build_open_payload(args),
        "desk_notify" => build_notify_payload(args),
        "desk_dialog" => build_dialog_payload(args),
        "desk_media" => build_media_payload(args),
        other => Err(format!("Không có tool desktop {other}")),
    }
}

fn post_route(tool: &str) -> Option<&'static str> {
    Some(match tool {
        "desk_tree" => "/api/desktop/tree",
        "desk_find" => "/api/desktop/find",
        "desk_act" => "/api/desktop/act",
        "desk_text" => "/api/desktop/text",
        "desk_launch" => "/api/desktop/launch",
        "desk_open" => "/api/desktop/open",
        "desk_notify" => "/api/desktop/notify",
        "desk_dialog" => "/api/desktop/dialog",
        "desk_media" => "/api/desktop/media",
        _ => return None,
    })
}

impl RestBackend {
    pub(super) fn call_desktop(&self, tool: &str, args: &Value) -> Result<Value, String> {
        let unreachable =
            |e: reqwest::Error| format!("Không gọi được muop-agent trên máy này: {e}");
        match tool {
            "desk_status" => {
                let enable = build_status_enable(args)?;
                let mut enable_result = None;
                if enable {
                    let resp = self
                        .http
                        .post(format!("{}/api/desktop/a11y/enable", self.base))
                        .json(&json!({}))
                        .send()
                        .map_err(unreachable)?;
                    let v = Self::read_json(resp)?;
                    if v.get("ok") != Some(&json!(true)) {
                        return Ok(v);
                    }
                    enable_result = Some(v);
                }
                let resp = self
                    .http
                    .get(format!("{}/api/desktop/status", self.base))
                    .send()
                    .map_err(unreachable)?;
                let mut status = Self::read_json(resp)?;
                if let (Some(enabled), Some(obj)) = (enable_result, status.as_object_mut()) {
                    obj.insert("a11yEnable".to_string(), enabled);
                }
                Ok(status)
            }
            "desk_apps" => {
                let only_with_windows = build_apps_only_with_windows(args)?;
                let url = if only_with_windows {
                    format!("{}/api/desktop/apps?onlyWithWindows=true", self.base)
                } else {
                    format!("{}/api/desktop/apps", self.base)
                };
                let resp = self.http.get(url).send().map_err(unreachable)?;
                Self::read_json(resp)
            }
            other => {
                let route =
                    post_route(other).ok_or_else(|| format!("Không có tool desktop {other}"))?;
                let body = build_payload(other, args)?;
                let mut req = self.http.post(format!("{}{route}", self.base)).json(&body);
                if let Some(timeout) = http_timeout(other) {
                    req = req.timeout(timeout);
                }
                Self::read_json(req.send().map_err(unreachable)?)
            }
        }
    }
}

const PRIORITY: &str = "Ưu tiên desk_* qua trợ năng (AT-SPI trên Linux, Accessibility trên macOS). Khi người dùng cho phép dùng input toàn hệ thống, ưu tiên thao tác chỉ bàn phím trước thao tác con trỏ.";

/// Tool chỉ chạy được trên Linux: thông báo (`notify-send`), hộp thoại (`zenity`) và điều khiển media (MPRIS).
/// macOS chưa có bản tương đương nên không đăng ký các tool này.
const LINUX_ONLY_TOOLS: &[&str] = &["desk_notify", "desk_dialog", "desk_media"];

/// Tool `desk_*` có dùng được trên nền tảng đã cho (`macos`) hay không.
pub fn tool_available(name: &str, macos: bool) -> bool {
    !(macos && LINUX_ONLY_TOOLS.contains(&name))
}

/// Định nghĩa các tool `desk_*` cho `tools/list`, đã lọc theo nền tảng đang chạy.
pub fn tool_definitions() -> Vec<Value> {
    tool_definitions_for(crate::infra::platform::IS_MACOS)
}

pub fn tool_definitions_for(macos: bool) -> Vec<Value> {
    all_tool_definitions()
        .into_iter()
        .filter(|tool| {
            tool.get("name")
                .and_then(Value::as_str)
                .is_some_and(|name| tool_available(name, macos))
        })
        .collect()
}

/// Toàn bộ 11 tool `desk_*` trước khi lọc theo nền tảng.
fn all_tool_definitions() -> Vec<Value> {
    let ref_prop = json!({
        "type": "string",
        "description": "Mã ref của nút lấy từ desk_apps, desk_tree hoặc desk_find. Ref chỉ có hiệu lực trong phiên hiện tại; nếu báo hết hạn thì tìm lại."
    });
    vec![
        json!({
            "name": "desk_status",
            "description": format!(
                "Xem trạng thái điều khiển desktop, quyền trợ năng, khả năng và chính sách chuột. Trên macOS, enableA11y chỉ mở Cài đặt: người dùng cấp quyền cho Muop Agents Server. {PRIORITY}"
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "enableA11y": {
                        "type": "boolean",
                        "description": "true: bật AT-SPI trên Linux hoặc mở Cài đặt Trợ năng trên macOS nếu thiếu quyền. Mặc định false."
                    }
                }
            }
        }),
        json!({
            "name": "desk_apps",
            "description": format!(
                "Liệt kê ứng dụng đang chạy và cửa sổ của chúng (ref, tên, pid, cửa sổ đang focus). Đây là bước đầu tiên khi điều khiển giao diện: desk_apps → desk_tree/desk_find → desk_act/desk_text. {PRIORITY}"
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "onlyWithWindows": {
                        "type": "boolean",
                        "description": "true: chỉ trả ứng dụng đang có ít nhất một cửa sổ (mặc định false)."
                    }
                }
            }
        }),
        json!({
            "name": "desk_tree",
            "description": format!(
                "Đọc cây trợ năng của ứng dụng, cửa sổ hoặc phần tử. Nên giữ maxDepth nhỏ và dùng interactiveOnly=true. Trả tối đa 150 nút, mỗi chữ tối đa 400 ký tự. Trên macOS, dùng ref từ desk_apps và tải lại khi ref hết hạn. {PRIORITY}"
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "ref": { "type": "string", "description": "Gốc của cây: ref của nút, cửa sổ hoặc ứng dụng." },
                    "app": { "type": "string", "description": "Tên hoặc ref ứng dụng (nếu không truyền ref)." },
                    "window": { "type": "string", "description": "Tiêu đề hoặc ref cửa sổ cần đọc." },
                    "maxDepth": { "type": "integer", "minimum": 0, "maximum": MAX_DEPTH, "description": "Độ sâu tối đa (0 chỉ trả nút gốc, tối đa 8, mặc định 4)." },
                    "maxNodes": { "type": "integer", "minimum": 1, "maximum": MAX_NODES, "description": "Số nút tối đa (1..150, mặc định 100). Dùng 30–80 cho mỗi bước để kết quả không quá dài." },
                    "interactiveOnly": { "type": "boolean", "description": "Chỉ trả nút tương tác được (nút bấm, ô nhập, menu...)." }
                }
            }
        }),
        json!({
            "name": "desk_find",
            "description": format!(
                "Tìm nút giao diện theo vai trò, tên hoặc văn bản mà không cần quét cả cây. Quy trình: desk_apps → desk_tree/desk_find → desk_act/desk_text; nếu cây rỗng thì gọi desk_status với enableA11y=true rồi thử lại. Cần ít nhất một điều kiện (role, name, nameContains, text). {PRIORITY}"
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "app": { "type": "string", "description": "Giới hạn trong một ứng dụng (tên hoặc ref)." },
                    "window": { "type": "string", "description": "Giới hạn trong một cửa sổ (tiêu đề hoặc ref)." },
                    "role": { "type": "string", "description": "Vai trò trong cây trợ năng, ví dụ button, text, menu item, check box." },
                    "name": { "type": "string", "description": "Tên nút khớp chính xác." },
                    "nameContains": { "type": "string", "description": "Tên nút chứa chuỗi này (không phân biệt hoa thường)." },
                    "text": { "type": "string", "description": "Nội dung văn bản của nút chứa chuỗi này." },
                    "limit": { "type": "integer", "minimum": 1, "maximum": MAX_FIND_LIMIT, "description": "Số kết quả tối đa (1..100, mặc định 20)." }
                }
            }
        }),
        json!({
            "name": "desk_act",
            "description": format!(
                "Thực hiện hành động trợ năng mà phần tử công bố trong actions. Trên macOS chỉ dùng press, toggle, increment, decrement khi phần tử hỗ trợ. {PRIORITY}"
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "ref": ref_prop.clone(),
                    "action": { "type": "string", "description": "Tên hành động, lấy từ trường actions của nút." },
                    "value": { "description": "Giá trị đi kèm hành động (tùy chọn), ví dụ số cho thanh trượt hoặc chuỗi cho mục chọn." }
                },
                "required": ["ref", "action"]
            }
        }),
        json!({
            "name": "desk_text",
            "description": format!(
                "Đọc hoặc ghi văn bản trực tiếp qua trợ năng: get, set, insert, append, clear. Hỗ trợ tiếng Việt và ô văn bản mà ứng dụng công bố. {PRIORITY}"
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "ref": ref_prop.clone(),
                    "op": { "type": "string", "enum": ["get", "set", "insert", "append", "clear"], "description": "Thao tác trên văn bản." },
                    "text": { "type": "string", "description": "Nội dung cho set, insert, append." },
                    "position": {
                        "type": "integer",
                        "minimum": 0,
                        "description": "Vị trí ký tự bắt đầu đọc cho get (phân trang theo nextPosition, mặc định 0) hoặc vị trí chèn cho insert (mặc định cuối văn bản)."
                    }
                },
                "required": ["ref", "op"]
            }
        }),
        json!({
            "name": "desk_launch",
            "description": format!(
                "Khởi chạy một ứng dụng theo tên hoặc desktop id (ví dụ firefox, org.gnome.TextEditor) qua D-Bus/gio, không cần bấm chuột vào menu hay dock. Sau đó gọi desk_apps để lấy ref cửa sổ. {PRIORITY}"
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "app": { "type": "string", "description": "Tên ứng dụng hoặc desktop id." },
                    "args": { "type": "array", "items": { "type": "string" }, "description": "Đối số truyền cho ứng dụng (tùy chọn), ví dụ đường dẫn tệp." }
                },
                "required": ["app"]
            }
        }),
        json!({
            "name": "desk_open",
            "description": format!(
                "Mở một tệp, thư mục hoặc URL bằng ứng dụng mặc định của desktop (gio open), không cần bấm chuột. Chỉ chấp nhận URL http(s)://, file://, mailto: hoặc đường dẫn tuyệt đối tồn tại. {PRIORITY}"
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "target": {
                        "type": "string",
                        "description": "URL http(s)://, file://, mailto: hoặc đường dẫn tuyệt đối tồn tại."
                    }
                },
                "required": ["target"]
            }
        }),
        json!({
            "name": "desk_notify",
            "description": format!(
                "Gửi thông báo desktop cho người dùng (không chờ phản hồi). Dùng khi cần báo tiến độ hoặc kết quả mà không làm gián đoạn. {PRIORITY}"
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "title": { "type": "string", "description": "Tiêu đề thông báo." },
                    "body": { "type": "string", "description": "Nội dung thông báo (tùy chọn)." },
                    "urgency": {
                        "type": "string",
                        "enum": ["low", "normal", "critical"],
                        "description": "Mức độ ưu tiên của thông báo (mặc định normal)."
                    }
                },
                "required": ["title"]
            }
        }),
        json!({
            "name": "desk_dialog",
            "description": format!(
                "Hiện hộp thoại (zenity) để hỏi xác nhận, nhập văn bản, chọn từ danh sách hoặc báo người dùng và chờ họ phản hồi. Chờ tối đa timeoutSecs (mặc định theo máy chủ, tối đa {DIALOG_MAX_WAIT_SECS} giây); lệnh này có thể mất vài chục giây. Dùng khi cần người dùng đồng ý hoặc chọn trước một thao tác. {PRIORITY}"
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "kind": {
                        "type": "string",
                        "enum": ["info", "question", "entry", "list"],
                        "description": "Loại hộp thoại (mặc định question: có nút Đồng ý/Hủy; info: thông báo; entry: nhập văn bản; list: chọn từ danh sách)."
                    },
                    "title": { "type": "string", "description": "Tiêu đề hộp thoại (tùy chọn)." },
                    "text": { "type": "string", "description": "Nội dung hiển thị trong hộp thoại." },
                    "default": {
                        "type": "string",
                        "description": "Giá trị mặc định (tùy chọn): với question dùng \"cancel\" để chọn sẵn Hủy; với entry là văn bản điền sẵn."
                    },
                    "options": {
                        "type": "array",
                        "items": { "type": "string" },
                        "description": "Danh sách lựa chọn (bắt buộc không rỗng khi kind=list)."
                    },
                    "timeoutSecs": {
                        "type": "integer",
                        "minimum": 1,
                        "maximum": DIALOG_MAX_WAIT_SECS,
                        "description": "Số giây chờ người dùng trả lời (1..120)."
                    }
                },
                "required": ["text"]
            }
        }),
        json!({
            "name": "desk_media",
            "description": format!(
                "Điều khiển trình phát media qua MPRIS/D-Bus: list (liệt kê trình phát), status (bài đang phát), play, pause, toggle, next, previous. Không cần bấm phím media hay chuột. {PRIORITY}"
            ),
            "inputSchema": {
                "type": "object",
                "properties": {
                    "op": {
                        "type": "string",
                        "enum": ["list", "status", "play", "pause", "toggle", "next", "previous"],
                        "description": "Thao tác điều khiển trình phát."
                    },
                    "player": {
                        "type": "string",
                        "description": "Tên trình phát (ví dụ spotify, vlc); để trống để dùng trình phát đang phát hoặc đầu tiên."
                    }
                },
                "required": ["op"]
            }
        }),
    ]
}
