//! MCP server của máy này (stdio): `muop-agent-server mcp`.
//!
//! Mỗi máy chạy một tiến trình như vậy. Claude CLI khởi chạy nó theo cấu hình user-scope (xem
//! `install.rs`), nên mọi lượt chat Claude trên máy này đều có các tool. Tool chỉ gọi REST của chính
//! máy này (`127.0.0.1`) và không mở cổng mới.
//!
//! Lưu ý: chế độ này không được ghi gì ra stdout ngoài khung JSON-RPC, nên không khởi tạo tracing.

pub mod install;

use std::io::{BufRead, Write};
use std::time::Duration;

use base64::{engine::general_purpose::STANDARD as B64_STANDARD, Engine as _};
use serde_json::{json, Value};

/// Tên server trong cấu hình Claude CLI. Tool hiện ra cho model là `mcp__muop-agent__<tool>`.
pub const SERVER_NAME: &str = "muop-agent";
const PROTOCOL_VERSION: &str = "2024-11-05";
const HTTP_TIMEOUT: Duration = Duration::from_secs(30);
const PM_EVENT_HTTP_TIMEOUT: Duration = Duration::from_secs(35);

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
            "screen_status" => {
                let resp = self
                    .http
                    .get(format!("{}/api/screen/status", self.base))
                    .send()
                    .map_err(|e| format!("Không gọi được muop-agent trên máy này: {e}"))?;
                let status = Self::read_json(resp)?;
                return Ok(json!({ "ok": true, "status": status }));
            }
            "screen_start" => {
                let with_control = args
                    .get("withControl")
                    .and_then(Value::as_bool)
                    .unwrap_or(true);
                let reselect = args
                    .get("reselect")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let screen_index = args
                    .get("screenIndex")
                    .and_then(Value::as_u64)
                    .map(|n| n as usize);
                self.http
                    .post(format!("{}/api/screen/start", self.base))
                    .json(&json!({
                        "withControl": with_control,
                        "reselect": reselect,
                        "screenIndex": screen_index,
                    }))
                    .send()
            }
            "screen_select" => {
                let index = args
                    .get("index")
                    .and_then(Value::as_u64)
                    .ok_or_else(|| "Thiếu tham số số nguyên 'index'".to_string())?;
                self.http
                    .post(format!("{}/api/screen/select", self.base))
                    .json(&json!({ "index": index }))
                    .send()
            }
            "screen_stop" => self
                .http
                .post(format!("{}/api/screen/stop", self.base))
                .send(),
            "screen_capture" => {
                let auto_start = args
                    .get("autoStart")
                    .and_then(Value::as_bool)
                    .unwrap_or(true);
                let wait_newer = args
                    .get("waitNewer")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let wait_ms = args.get("waitMs").and_then(Value::as_u64).unwrap_or(2500);
                let resp = self
                    .http
                    .post(format!("{}/api/screen/capture", self.base))
                    .json(&json!({
                        "autoStart": auto_start,
                        "waitNewer": wait_newer,
                        "waitMs": wait_ms,
                    }))
                    .send()
                    .map_err(|e| format!("Không gọi được muop-agent trên máy này: {e}"))?;
                let mut v = Self::read_json(resp)?;
                if v.get("ok") == Some(&json!(true)) {
                    let b64 = v
                        .as_object_mut()
                        .and_then(|m| m.remove("imageBase64"))
                        .and_then(|x| x.as_str().map(str::to_string))
                        .unwrap_or_default();
                    let mime = v
                        .as_object_mut()
                        .and_then(|m| m.remove("mimeType"))
                        .and_then(|x| x.as_str().map(str::to_string))
                        .unwrap_or_else(|| "image/jpeg".to_string());
                    if let Some(save_path) = args
                        .get("savePath")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|p| !p.is_empty())
                    {
                        let bytes = B64_STANDARD
                            .decode(&b64)
                            .map_err(|e| format!("Không giải mã được ảnh JPEG: {e}"))?;
                        if let Some(parent) = std::path::Path::new(save_path).parent() {
                            let _ = std::fs::create_dir_all(parent);
                        }
                        std::fs::write(save_path, &bytes)
                            .map_err(|e| format!("Không lưu được ảnh tới {save_path}: {e}"))?;
                        if let Some(obj) = v.as_object_mut() {
                            obj.insert("savedPath".to_string(), json!(save_path));
                        }
                    }
                    if !b64.is_empty() {
                        if let Some(obj) = v.as_object_mut() {
                            obj.insert(
                                "_mcpImage".to_string(),
                                json!({ "data": b64, "mimeType": mime }),
                            );
                        }
                    }
                }
                return Ok(v);
            }
            "screen_click" => {
                let body = build_click_payload(args)?;
                self.http
                    .post(format!("{}/api/screen/input", self.base))
                    .json(&body)
                    .send()
            }
            "screen_move" => {
                let body = build_move_payload(args)?;
                self.http
                    .post(format!("{}/api/screen/input", self.base))
                    .json(&body)
                    .send()
            }
            "screen_scroll" => {
                let body = build_scroll_payload(args)?;
                self.http
                    .post(format!("{}/api/screen/input", self.base))
                    .json(&body)
                    .send()
            }
            "screen_type" => {
                let body = build_type_payload(args)?;
                self.http
                    .post(format!("{}/api/screen/input", self.base))
                    .json(&body)
                    .send()
            }
            "screen_key" => {
                let body = build_key_payload(args)?;
                self.http
                    .post(format!("{}/api/screen/input", self.base))
                    .json(&body)
                    .send()
            }
            "screen_input" => {
                let body = build_raw_input_payload(args)?;
                self.http
                    .post(format!("{}/api/screen/input", self.base))
                    .json(&body)
                    .send()
            }
            "delegate_list_models" => self
                .http
                .get(format!("{}/api/delegation/models", self.base))
                .send(),
            "delegate_start" => self
                .http
                .post(format!("{}/api/delegation/start", self.base))
                .json(args)
                .send(),
            "delegate_reply" => self
                .http
                .post(format!("{}/api/delegation/reply", self.base))
                .json(args)
                .send(),
            "delegate_status" => {
                let task_id = args.get("taskId").and_then(Value::as_str).unwrap_or("");
                self.http
                    .get(format!("{}/api/delegation/status", self.base))
                    .query(&[("taskId", task_id)])
                    .send()
            }
            "delegate_wait" => {
                let task_id = args.get("taskId").and_then(Value::as_str).unwrap_or("");
                let timeout_secs = args
                    .get("timeoutSecs")
                    .and_then(Value::as_u64)
                    .unwrap_or(22)
                    .clamp(1, 25)
                    .to_string();
                self.http
                    .get(format!("{}/api/delegation/wait", self.base))
                    .query(&[("taskId", task_id), ("timeoutSecs", timeout_secs.as_str())])
                    .send()
            }
            "delegate_cancel" => self
                .http
                .post(format!("{}/api/delegation/cancel", self.base))
                .json(args)
                .send(),
            "delegate_submit_plan" => self
                .http
                .post(format!("{}/api/delegation/plan", self.base))
                .json(args)
                .send(),
            "delegate_plan_status" => {
                let plan_id = args.get("planId").and_then(Value::as_str).unwrap_or("");
                let parent_id = args
                    .get("parentConversationId")
                    .or_else(|| args.get("parentId"))
                    .and_then(Value::as_str)
                    .unwrap_or("");
                if !plan_id.is_empty() {
                    self.http
                        .get(format!("{}/api/delegation/plan", self.base))
                        .query(&[("planId", plan_id)])
                        .send()
                } else {
                    self.http
                        .get(format!("{}/api/delegation/plan", self.base))
                        .query(&[("parentId", parent_id)])
                        .send()
                }
            }
            "pm_next_event" => {
                let parent = args
                    .get("parentConversationId")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|id| !id.is_empty())
                    .ok_or("Thiếu parentConversationId")?;
                let after_seq = match args.get("afterSeq") {
                    Some(value) => value
                        .as_i64()
                        .filter(|seq| *seq >= 0)
                        .ok_or("afterSeq phải là số nguyên không âm.")?,
                    None => 0,
                };
                let timeout_secs = match args.get("timeoutSecs") {
                    Some(value) => value.as_i64().ok_or("timeoutSecs phải là số nguyên.")?,
                    None => 25,
                }
                .clamp(1, 25);
                self.http
                    .get(format!("{}/api/delegation/events", self.base))
                    .query(&[
                        ("parentId", parent),
                        ("afterSeq", &after_seq.to_string()),
                        ("timeoutSecs", &timeout_secs.to_string()),
                    ])
                    .timeout(PM_EVENT_HTTP_TIMEOUT)
                    .send()
            }
            "pm_add_task" => self
                .http
                .post(format!("{}/api/delegation/plan/add-task", self.base))
                .json(args)
                .send(),
            "pm_skip_task" => self
                .http
                .post(format!("{}/api/delegation/task/skip", self.base))
                .json(args)
                .send(),
            "pm_report_verification" => self
                .http
                .post(format!("{}/api/delegation/plan/verify-report", self.base))
                .json(args)
                .send(),
            other => return Err(format!("Không có tool {other}")),
        }
        .map_err(|e| format!("Không gọi được muop-agent trên máy này: {e}"))?;
        Self::read_json(resp)
    }
}

fn arg_auto_control(args: &Value) -> bool {
    args.get("autoEnableControl")
        .and_then(Value::as_bool)
        .unwrap_or(true)
}

fn arg_unit(args: &Value) -> Result<&'static str, String> {
    match args
        .get("unit")
        .and_then(Value::as_str)
        .unwrap_or("normalized")
        .trim()
    {
        "normalized" => Ok("normalized"),
        "pixel" => Ok("pixel"),
        other => Err(format!(
            "unit không hợp lệ: {other} (chỉ nhận normalized hoặc pixel)"
        )),
    }
}

fn arg_button(args: &Value) -> Result<&'static str, String> {
    match args
        .get("button")
        .and_then(Value::as_str)
        .unwrap_or("left")
        .trim()
    {
        "left" => Ok("left"),
        "right" => Ok("right"),
        "middle" => Ok("middle"),
        other => Err(format!(
            "button không hợp lệ: {other} (left, right, middle)"
        )),
    }
}

fn req_f64(args: &Value, key: &str) -> Result<f64, String> {
    args.get(key)
        .and_then(Value::as_f64)
        .filter(|v| v.is_finite())
        .ok_or_else(|| format!("Thiếu hoặc sai tham số số '{key}'"))
}

pub fn build_click_payload(args: &Value) -> Result<Value, String> {
    let x = req_f64(args, "x")?;
    let y = req_f64(args, "y")?;
    let button = arg_button(args)?;
    let unit = arg_unit(args)?;
    let clicks = args
        .get("clicks")
        .and_then(Value::as_u64)
        .unwrap_or(1)
        .clamp(1, 3);
    let mut events = vec![json!({ "type": "move", "x": x, "y": y, "delayMs": 15 })];
    for i in 0..clicks {
        events
            .push(json!({ "type": "mouse_down", "button": button, "x": x, "y": y, "delayMs": 15 }));
        let gap = if i + 1 < clicks { 40 } else { 0 };
        events
            .push(json!({ "type": "mouse_up", "button": button, "x": x, "y": y, "delayMs": gap }));
    }
    Ok(json!({
        "autoEnableControl": arg_auto_control(args),
        "unit": unit,
        "events": events,
    }))
}

pub fn build_move_payload(args: &Value) -> Result<Value, String> {
    let x = req_f64(args, "x")?;
    let y = req_f64(args, "y")?;
    let unit = arg_unit(args)?;
    let from_x = args
        .get("fromX")
        .and_then(Value::as_f64)
        .filter(|v| v.is_finite());
    let from_y = args
        .get("fromY")
        .and_then(Value::as_f64)
        .filter(|v| v.is_finite());
    let events = match (from_x, from_y) {
        (Some(fx), Some(fy)) => {
            let button = arg_button(args)?;
            let mut seq = vec![
                json!({ "type": "move", "x": fx, "y": fy, "delayMs": 15 }),
                json!({ "type": "mouse_down", "button": button, "x": fx, "y": fy, "delayMs": 25 }),
            ];
            let steps = 5u32;
            for i in 1..=steps {
                let t = i as f64 / steps as f64;
                let nx = fx + (x - fx) * t;
                let ny = fy + (y - fy) * t;
                let delay = if i == steps { 20 } else { 10 };
                seq.push(json!({ "type": "move", "x": nx, "y": ny, "delayMs": delay }));
            }
            seq.push(json!({ "type": "mouse_up", "button": button, "x": x, "y": y }));
            seq
        }
        (None, None) => vec![json!({ "type": "move", "x": x, "y": y })],
        _ => return Err("Phải truyền cả fromX và fromY khi kéo chuột".to_string()),
    };
    Ok(json!({
        "autoEnableControl": arg_auto_control(args),
        "unit": unit,
        "events": events,
    }))
}

pub fn build_scroll_payload(args: &Value) -> Result<Value, String> {
    let dx = args.get("dx").and_then(Value::as_f64).unwrap_or(0.0);
    let dy = args.get("dy").and_then(Value::as_f64).unwrap_or(0.0);
    if !dx.is_finite() || !dy.is_finite() {
        return Err("dx/dy không hợp lệ".to_string());
    }
    let unit = arg_unit(args)?;
    let mut events = Vec::new();
    match (
        args.get("x")
            .and_then(Value::as_f64)
            .filter(|v| v.is_finite()),
        args.get("y")
            .and_then(Value::as_f64)
            .filter(|v| v.is_finite()),
    ) {
        (Some(x), Some(y)) => {
            events.push(json!({ "type": "move", "x": x, "y": y, "delayMs": 10 }));
        }
        (None, None) => {}
        _ => {
            return Err("Phải truyền cả x và y nếu muốn di chuyển chuột trước khi cuộn".to_string())
        }
    }
    events.push(json!({ "type": "scroll", "dx": dx, "dy": dy }));
    Ok(json!({
        "autoEnableControl": arg_auto_control(args),
        "unit": unit,
        "events": events,
    }))
}

pub fn build_type_payload(args: &Value) -> Result<Value, String> {
    let text = args
        .get("text")
        .and_then(Value::as_str)
        .ok_or_else(|| "Thiếu tham số 'text'".to_string())?;
    let submit = args.get("submit").and_then(Value::as_bool).unwrap_or(false);
    let mut events = Vec::new();
    if !text.is_empty() {
        events
            .push(json!({ "type": "text", "text": text, "delayMs": if submit { 15 } else { 0 } }));
    }
    if submit {
        events.push(json!({ "type": "key_down", "key": "Enter", "delayMs": 15 }));
        events.push(json!({ "type": "key_up", "key": "Enter" }));
    }
    if events.is_empty() {
        return Err("text rỗng và submit=false, không có gì để nhập".to_string());
    }
    Ok(json!({
        "autoEnableControl": arg_auto_control(args),
        "unit": "normalized",
        "events": events,
    }))
}

pub fn build_key_payload(args: &Value) -> Result<Value, String> {
    let mut keys: Vec<String> = args
        .get("keys")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default();
    if keys.is_empty() {
        if let Some(single) = args
            .get("key")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            keys.push(single.to_string());
        }
    }
    if keys.is_empty() {
        return Err("Thiếu tham số 'key' hoặc 'keys'".to_string());
    }
    let mut events = Vec::with_capacity(keys.len() * 2);
    for (i, k) in keys.iter().enumerate() {
        let delay = if i + 1 == keys.len() { 20 } else { 5 };
        events.push(json!({ "type": "key_down", "key": k, "delayMs": delay }));
    }
    for k in keys.iter().rev() {
        events.push(json!({ "type": "key_up", "key": k }));
    }
    Ok(json!({
        "autoEnableControl": arg_auto_control(args),
        "unit": "normalized",
        "events": events,
    }))
}

pub fn build_raw_input_payload(args: &Value) -> Result<Value, String> {
    let events = args
        .get("events")
        .and_then(Value::as_array)
        .filter(|a| !a.is_empty())
        .ok_or_else(|| "Thiếu hoặc rỗng mảng 'events'".to_string())?;
    Ok(json!({
        "autoEnableControl": arg_auto_control(args),
        "unit": arg_unit(args)?,
        "events": events,
    }))
}

/// Định nghĩa tool gửi cho client qua `tools/list`
pub fn tool_definitions() -> Value {
    let mut tools = match json!([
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
        },
        {
            "name": "screen_status",
            "description": "Xem trạng thái stream màn hình và quyền điều khiển máy hiện tại (streaming, width, height, fps, viewerUrl, controlAvailable, error).",
            "inputSchema": {
                "type": "object",
                "properties": {}
            }
        },
        {
            "name": "screen_start",
            "description": "Bật luồng quay và stream màn hình máy hiện tại (mặc định kèm quyền điều khiển chuột/bàn phím). Hỗ trợ bật lại hộp thoại chọn nhiều màn hình (reselect=true) và chọn screenIndex.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "withControl": {
                        "type": "boolean",
                        "description": "Bật kèm quyền điều khiển chuột và bàn phím (mặc định true)."
                    },
                    "reselect": {
                        "type": "boolean",
                        "description": "Mở lại hộp thoại chọn màn hình trên Linux để chọn nhiều màn hình (mặc định false)."
                    },
                    "screenIndex": {
                        "type": "integer",
                        "description": "Chỉ số màn hình muốn stream ngay khi bật (0, 1, ...)."
                    }
                }
            }
        },
        {
            "name": "screen_select",
            "description": "Chuyển màn hình đang stream và điều khiển sang chỉ số index (0, 1, ...) trong danh sách screens từ screen_status.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "index": {
                        "type": "integer",
                        "description": "Chỉ số màn hình cần chuyển tới (0-based)."
                    }
                },
                "required": ["index"]
            }
        },
        {
            "name": "screen_stop",
            "description": "Tắt luồng quay/stream màn hình máy hiện tại.",
            "inputSchema": {
                "type": "object",
                "properties": {}
            }
        },
        {
            "name": "screen_capture",
            "description": "Chụp/lấy khung hình JPEG mới nhất từ stream màn hình máy hiện tại. Trả về trực tiếp ảnh JPEG kèm kích thước (width, height) và seq để quan sát và tính tọa độ bấm. Nếu stream chưa bật và autoStart=true (mặc định), tự bật stream trước.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "autoStart": { "type": "boolean", "description": "Tự bật stream màn hình nếu đang tắt (mặc định true)." },
                    "waitNewer": { "type": "boolean", "description": "Chờ khung hình mới hơn sau khi thao tác (mặc định false)." },
                    "waitMs": { "type": "integer", "description": "Thời gian chờ khung hình mới tính bằng ms (mặc định 2500, tối đa 10000)." },
                    "savePath": { "type": "string", "description": "Đường dẫn tuyệt đối tuỳ chọn để lưu thêm file .jpg." }
                }
            }
        },
        {
            "name": "screen_click",
            "description": "Di chuyển chuột và click trên chính máy hiện tại (không bị chặn loopback như trên app). Hỗ trợ tọa độ chuẩn hóa [0.0..1.0] hoặc pixel theo kích thước từ screen_capture.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "x": { "type": "number", "description": "Tọa độ X (0.0..1.0 nếu unit=normalized, hoặc pixel nếu unit=pixel)." },
                    "y": { "type": "number", "description": "Tọa độ Y (0.0..1.0 nếu unit=normalized, hoặc pixel nếu unit=pixel)." },
                    "button": { "type": "string", "enum": ["left", "right", "middle"], "description": "Nút chuột (mặc định left)." },
                    "clicks": { "type": "integer", "description": "Số lần bấm: 1=click, 2=double-click (mặc định 1)." },
                    "unit": { "type": "string", "enum": ["normalized", "pixel"], "description": "Hệ tọa độ (mặc định normalized)." },
                    "autoEnableControl": { "type": "boolean", "description": "Tự bật quyền điều khiển nếu chưa bật (mặc định true)." }
                },
                "required": ["x", "y"]
            }
        },
        {
            "name": "screen_move",
            "description": "Di chuyển con trỏ chuột tới (x, y), hoặc kéo-thả (drag) từ (fromX, fromY) tới (x, y) trên chính máy hiện tại.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "x": { "type": "number" },
                    "y": { "type": "number" },
                    "fromX": { "type": "number", "description": "Tọa độ X bắt đầu kéo (tuỳ chọn, truyền cùng fromY)." },
                    "fromY": { "type": "number", "description": "Tọa độ Y bắt đầu kéo (tuỳ chọn, truyền cùng fromX)." },
                    "button": { "type": "string", "enum": ["left", "right", "middle"], "description": "Nút chuột giữ khi kéo (mặc định left)." },
                    "unit": { "type": "string", "enum": ["normalized", "pixel"] },
                    "autoEnableControl": { "type": "boolean" }
                },
                "required": ["x", "y"]
            }
        },
        {
            "name": "screen_scroll",
            "description": "Cuộn chuột trên chính máy hiện tại (dy > 0 cuộn xuống, dy < 0 cuộn lên; dx > 0 cuộn phải).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "dx": { "type": "number", "description": "Số nấc cuộn ngang (mặc định 0)." },
                    "dy": { "type": "number", "description": "Số nấc cuộn dọc (mặc định 0; dương=xuống, âm=lên)." },
                    "x": { "type": "number", "description": "Tọa độ X đưa chuột tới trước khi cuộn (tuỳ chọn)." },
                    "y": { "type": "number", "description": "Tọa độ Y đưa chuột tới trước khi cuộn (tuỳ chọn)." },
                    "unit": { "type": "string", "enum": ["normalized", "pixel"] },
                    "autoEnableControl": { "type": "boolean" }
                }
            }
        },
        {
            "name": "screen_type",
            "description": "Nhập chuỗi văn bản UTF-8 (hỗ trợ tiếng Việt, ký tự đặc biệt) vào cửa sổ đang focus trên chính máy hiện tại.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "text": { "type": "string", "description": "Nội dung cần gõ." },
                    "submit": { "type": "boolean", "description": "Nếu true, bấm Enter sau khi gõ xong (mặc định false)." },
                    "autoEnableControl": { "type": "boolean" }
                },
                "required": ["text"]
            }
        },
        {
            "name": "screen_key",
            "description": "Nhấn phím đơn (key) hoặc tổ hợp phím (keys, ví dụ [\"ctrl\", \"KeyC\"] hay [\"MetaLeft\", \"Space\"]) trên chính máy hiện tại. Hỗ trợ mã W3C (KeyA, Enter, ControlLeft, MetaLeft...) và tên viết tắt (ctrl, cmd, alt, shift, esc, enter, a..z, f1..f12).",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "key": { "type": "string", "description": "Tên một phím đơn." },
                    "keys": {
                        "type": "array",
                        "items": { "type": "string" },
                        "description": "Danh sách phím bấm đồng thời thành tổ hợp."
                    },
                    "autoEnableControl": { "type": "boolean" }
                }
            }
        },
        {
            "name": "screen_input",
            "description": "Gửi hàng loạt sự kiện điều khiển thô (move, mouse_down, mouse_up, scroll, key_down, key_up, text, release_all) kèm delayMs tuỳ chọn giữa các bước trên chính máy hiện tại.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "events": {
                        "type": "array",
                        "items": { "type": "object" },
                        "description": "Danh sách sự kiện RemoteInputEvent, mỗi phần tử có thể kèm delayMs."
                    },
                    "unit": { "type": "string", "enum": ["normalized", "pixel"] },
                    "autoEnableControl": { "type": "boolean" }
                },
                "required": ["events"]
            }
        }
    ]) {
        Value::Array(v) => v,
        _ => Vec::new(),
    };
    let mut delegation_tools = match json!([
        {
            "name": "delegate_list_models",
            "description": "Xem danh sách model được cấu hình theo thứ tự ưu tiên (priority) trong Cài đặt → Điều phối model cùng trạng thái bận, quota, maxDepth và maxSubagents.",
            "inputSchema": {
                "type": "object",
                "properties": {}
            }
        },
        {
            "name": "delegate_start",
            "description": "Giao một task cho sub-agent (Claude hoặc agy) theo thứ tự ưu tiên priority. Conversation con sẽ bị ẩn khỏi sidebar, không vào Thùng rác, và hiện trong Agent map của conversation cha.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "parentConversationId": { "type": "string", "description": "ID của conversation đang gọi (bắt buộc)." },
                    "projectPath": { "type": "string", "description": "Đường dẫn tuyệt đối của thư mục project." },
                    "title": { "type": "string", "description": "Tiêu đề ngắn gọn hiển thị trên Agent map." },
                    "prompt": { "type": "string", "description": "Yêu cầu chi tiết, phạm vi file và tiêu chí hoàn thành." },
                    "role": { "type": "string", "description": "Vai trò ngắn gọn: backend, frontend, review, test, worker..." },
                    "model": { "type": "string", "description": "Tùy chọn: chỉ định model (để trống để tự chọn theo bảng priority)." },
                    "preferredRoleHint": { "type": "string", "description": "Tùy chọn: lọc ưu tiên model khớp roleHint." },
                    "parentStepIndex": { "type": "integer", "description": "Tùy chọn: chỉ số bước gọi trong transcript cha." }
                },
                "required": ["parentConversationId", "prompt"]
            }
        },
        {
            "name": "delegate_status",
            "description": "Xem trạng thái, tóm tắt kết quả, danh sách file đã sửa và lỗi của một task đã giao.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "taskId": { "type": "string" }
                },
                "required": ["taskId"]
            }
        },
        {
            "name": "delegate_wait",
            "description": "Chờ tối đa 25 giây mỗi lần gọi cho một task hoàn tất. Nếu `stillRunning` là true hãy gọi lại để chờ tiếp.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "taskId": { "type": "string" },
                    "timeoutSecs": { "type": "integer", "description": "1..25 giây (mặc định 22)." }
                },
                "required": ["taskId"]
            }
        },
        {
            "name": "delegate_reply",
            "description": "Tiếp tục cùng sub-agent khi task gặp lỗi hoặc cần sửa sau kiểm chứng. Có thể chọn model khác cùng provider.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "taskId": { "type": "string" },
                    "prompt": { "type": "string" },
                    "model": { "type": "string", "description": "Để trống để dùng model hiện tại của task." }
                },
                "required": ["taskId", "prompt"]
            }
        },
        {
            "name": "delegate_cancel",
            "description": "Dừng khẩn cấp một sub-agent đang chạy.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "taskId": { "type": "string" }
                },
                "required": ["taskId"]
            }
        },
        {
            "name": "delegate_submit_plan",
            "description": "Gửi bản phân rã công việc của PM Mode. Nếu autoApprovePlan=false, kế hoạch chờ người dùng duyệt trên UI. Nếu autoApprovePlan=true, server tự chạy theo từng wave dependsOn. Sau khi nộp kế hoạch, gọi pm_next_event để nhận sự kiện duyệt và theo dõi thực thi.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "parentConversationId": { "type": "string" },
                    "projectPath": { "type": "string" },
                    "goal": { "type": "string", "description": "Mục tiêu tổng thể ngắn gọn." },
                    "assumptions": { "type": "array", "items": { "type": "string" } },
                    "verificationSteps": { "type": "array", "items": { "type": "string" } },
                    "tasks": {
                        "type": "array",
                        "minItems": 1,
                        "items": {
                            "type": "object",
                            "properties": {
                                "id": { "type": "string", "description": "ID ngắn duy nhất: T1, T2, ..." },
                                "title": { "type": "string" },
                                "role": { "type": "string" },
                                "preferredRoleHint": { "type": "string" },
                                "model": { "type": "string", "description": "Để trống để tự chọn theo Priority." },
                                "scopeFiles": { "type": "array", "items": { "type": "string" } },
                                "dependsOn": { "type": "array", "items": { "type": "string" } },
                                "prompt": { "type": "string" },
                                "acceptanceCriteria": { "type": "array", "items": { "type": "string" } },
                                "estimatedComplexity": { "type": "string", "enum": ["small", "medium", "large"] }
                            },
                            "required": ["id", "title", "role", "scopeFiles", "prompt", "acceptanceCriteria"]
                        }
                    }
                },
                "required": ["parentConversationId", "goal", "verificationSteps", "tasks"]
            }
        },
        {
            "name": "delegate_plan_status",
            "description": "Xem trạng thái duyệt và tiến độ thực thi của bản kế hoạch phân rã PM.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "planId": { "type": "string" },
                    "parentConversationId": { "type": "string" }
                }
            }
        },
        {
            "name": "pm_next_event",
            "description": "Gọi pm_next_event liên tục sau khi nộp hoặc duyệt kế hoạch. Xử lý hết từng lô sự kiện rồi gọi lại với afterSeq = nextSeq. Nếu chưa nhận plan_closed và suggestion=yield, kết thúc lượt bằng một dòng trạng thái. Server sẽ đánh thức khi có sự kiện. Các lần idle=true còn lại thì gọi lại ngay và giữ im lặng. Khi nhận plan_closed, xác nhận lô với afterSeq = nextSeq và timeoutSecs=1 rồi trả lời tổng kết cho người dùng.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "parentConversationId": { "type": "string" },
                    "afterSeq": { "type": "integer", "minimum": 0, "default": 0 },
                    "timeoutSecs": { "type": "integer", "minimum": 1, "maximum": 25, "default": 25 }
                },
                "required": ["parentConversationId"]
            }
        },
        {
            "name": "pm_add_task",
            "description": "Thêm task vào kế hoạch đang chạy. Dùng replaces để thay task lỗi hoặc bị chặn, rồi tiếp tục gọi pm_next_event.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "planId": { "type": "string" },
                    "task": crate::api::delegation::pm_plan_task_input_schema(),
                    "replaces": { "type": "string", "description": "ID task trong kế hoạch cần thay thế." }
                },
                "required": ["planId", "task"]
            }
        },
        {
            "name": "pm_skip_task",
            "description": "Bỏ qua task lỗi hoặc bị chặn. Đặt unblockDependents=true để cho phép chạy các task phụ thuộc, hoặc false để hủy các task phụ thuộc còn chờ. Sau đó gọi lại pm_next_event.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "planId": { "type": "string" },
                    "planTaskId": { "type": "string" },
                    "reason": { "type": "string" },
                    "unblockDependents": { "type": "boolean" }
                },
                "required": ["planId", "planTaskId", "reason", "unblockDependents"]
            }
        },
        {
            "name": "pm_report_verification",
            "description": "Báo kết quả sau khi thực hiện các bước kiểm chứng trong verify_requested. verdict=pass đi với failedTasks rỗng. Sau khi gửi, tiếp tục pm_next_event để nhận plan_closed hoặc xử lý các task cần sửa.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "planId": { "type": "string" },
                    "verdict": { "type": "string", "enum": ["pass", "fail"] },
                    "notes": { "type": "string" },
                    "failedTasks": { "type": "array", "items": { "type": "string" } }
                },
                "required": ["planId", "verdict", "notes", "failedTasks"]
            }
        }
    ]) {
        Value::Array(v) => v,
        _ => Vec::new(),
    };
    tools.append(&mut delegation_tools);
    Value::Array(tools)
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

fn is_known_tool(name: &str) -> bool {
    tool_definitions().as_array().is_some_and(|list| {
        list.iter()
            .any(|t| t.get("name").and_then(Value::as_str) == Some(name))
    })
}

fn format_tool_response(mut v: Value) -> Value {
    let is_error = v.get("ok") != Some(&json!(true));
    let mut content = Vec::new();
    if let Some(img) = v.as_object_mut().and_then(|m| m.remove("_mcpImage")) {
        if let Some(data) = img.get("data").and_then(Value::as_str) {
            let mime = img
                .get("mimeType")
                .and_then(Value::as_str)
                .unwrap_or("image/jpeg");
            content.push(json!({
                "type": "image",
                "data": data,
                "mimeType": mime,
            }));
        }
    }
    let text = serde_json::to_string_pretty(&v).unwrap_or_default();
    content.push(json!({ "type": "text", "text": text }));
    json!({
        "content": content,
        "isError": is_error,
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
            if !is_known_tool(name) {
                rpc_result(&id, tool_result(format!("Không có tool {name}"), true))
            } else {
                match backend.call(name, &args) {
                    Ok(v) => rpc_result(&id, format_tool_response(v)),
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
    fn tools_list_exposes_verify_and_screen_tools() {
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
            vec![
                "verify_start",
                "verify_status",
                "verify_cancel",
                "screen_status",
                "screen_start",
                "screen_select",
                "screen_stop",
                "screen_capture",
                "screen_click",
                "screen_move",
                "screen_scroll",
                "screen_type",
                "screen_key",
                "screen_input",
                "delegate_list_models",
                "delegate_start",
                "delegate_status",
                "delegate_wait",
                "delegate_reply",
                "delegate_cancel",
                "delegate_submit_plan",
                "delegate_plan_status",
                "pm_next_event",
                "pm_add_task",
                "pm_skip_task",
                "pm_report_verification",
            ]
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

    fn pm_tool_calls() -> [(&'static str, &'static str, Value); 5] {
        [
            (
                "pm_next_event",
                "/api/delegation/events",
                json!({
                    "parentConversationId": "parent", "afterSeq": 17, "timeoutSecs": 99
                }),
            ),
            (
                "pm_add_task",
                "/api/delegation/plan/add-task",
                json!({
                    "planId": "plan", "task": {"id": "T2", "title": "Sửa lỗi", "prompt": "Sửa và kiểm tra"},
                    "replaces": "T1"
                }),
            ),
            (
                "pm_skip_task",
                "/api/delegation/task/skip",
                json!({
                    "planId": "plan", "planTaskId": "T1", "reason": "Task tùy chọn", "unblockDependents": false
                }),
            ),
            (
                "pm_report_verification",
                "/api/delegation/plan/verify-report",
                json!({
                    "planId": "plan", "verdict": "fail", "notes": "Còn lỗi", "failedTasks": ["T1"]
                }),
            ),
            (
                "delegate_reply",
                "/api/delegation/reply",
                json!({
                    "taskId": "worker", "prompt": "Sửa lỗi", "model": "claude-cli:sonnet"
                }),
            ),
        ]
    }

    #[test]
    fn tools_call_forwards_pm_arguments_to_backend() {
        let backend = fake();
        for (name, _, args) in pm_tool_calls() {
            let msg = json!({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": {"name": name, "arguments": args}});
            let response = handle_message(&msg, &backend).unwrap();
            assert_eq!(response["result"]["isError"], false);
            assert_eq!(
                backend.calls.borrow_mut().pop(),
                Some((name.to_string(), args))
            );
        }
    }

    #[tokio::test]
    async fn pm_mcp_backend_maps_calls_to_the_rest_contract() {
        use axum::{body::to_bytes, extract::Request, Json, Router};

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let router = Router::new().fallback(|req: Request| async move {
            let (parts, body) = req.into_parts();
            let bytes = to_bytes(body, 64 * 1024).await.unwrap();
            let body = serde_json::from_slice::<Value>(&bytes).unwrap_or(Value::Null);
            Json(json!({
                "ok": true, "method": parts.method.as_str(), "path": parts.uri.path(),
                "query": parts.uri.query(), "body": body,
            }))
        });
        let _server = tokio::spawn(async move {
            axum::serve(listener, router).await.unwrap();
        });

        tokio::task::spawn_blocking(move || {
            let backend = RestBackend {
                base,
                ..RestBackend::new()
            };
            for (name, path, args) in pm_tool_calls() {
                let response = backend.call(name, &args).unwrap();
                assert_eq!(response["path"], path);
                if name == "pm_next_event" {
                    assert_eq!(response["method"], "GET");
                    assert_eq!(
                        response["query"],
                        "parentId=parent&afterSeq=17&timeoutSecs=25"
                    );
                    let response = backend
                        .call(
                            name,
                            &json!({"parentConversationId": "parent", "timeoutSecs": 0}),
                        )
                        .unwrap();
                    assert_eq!(
                        response["query"],
                        "parentId=parent&afterSeq=0&timeoutSecs=1"
                    );
                } else {
                    assert_eq!(response["method"], "POST");
                    assert_eq!(response["body"], args);
                }
            }
        })
        .await
        .unwrap();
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
                "mcp__muop-agent__verify_cancel",
                "mcp__muop-agent__screen_status",
                "mcp__muop-agent__screen_start",
                "mcp__muop-agent__screen_select",
                "mcp__muop-agent__screen_stop",
                "mcp__muop-agent__screen_capture",
                "mcp__muop-agent__screen_click",
                "mcp__muop-agent__screen_move",
                "mcp__muop-agent__screen_scroll",
                "mcp__muop-agent__screen_type",
                "mcp__muop-agent__screen_key",
                "mcp__muop-agent__screen_input",
                "mcp__muop-agent__delegate_list_models",
                "mcp__muop-agent__delegate_start",
                "mcp__muop-agent__delegate_status",
                "mcp__muop-agent__delegate_wait",
                "mcp__muop-agent__delegate_reply",
                "mcp__muop-agent__delegate_cancel",
                "mcp__muop-agent__delegate_submit_plan",
                "mcp__muop-agent__delegate_plan_status",
                "mcp__muop-agent__pm_next_event",
                "mcp__muop-agent__pm_add_task",
                "mcp__muop-agent__pm_skip_task",
                "mcp__muop-agent__pm_report_verification",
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

    #[test]
    fn screen_capture_emits_image_and_text_content_blocks() {
        struct ImageBackend;
        impl ToolBackend for ImageBackend {
            fn call(&self, _: &str, _: &Value) -> Result<Value, String> {
                Ok(json!({
                    "ok": true,
                    "seq": 7,
                    "width": 1920,
                    "height": 1080,
                    "_mcpImage": { "data": "AQID", "mimeType": "image/jpeg" }
                }))
            }
        }
        let msg = json!({"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"screen_capture","arguments":{}}});
        let r = handle_message(&msg, &ImageBackend).unwrap();
        assert_eq!(r["result"]["isError"], false);
        let content = r["result"]["content"].as_array().unwrap();
        assert_eq!(content.len(), 2);
        assert_eq!(content[0]["type"], "image");
        assert_eq!(content[0]["data"], "AQID");
        assert_eq!(content[0]["mimeType"], "image/jpeg");
        assert_eq!(content[1]["type"], "text");
        assert!(!content[1]["text"].as_str().unwrap().contains("_mcpImage"));
    }

    #[test]
    fn builds_click_drag_type_and_key_combo_payloads() {
        let click =
            build_click_payload(&json!({ "x": 100, "y": 200, "unit": "pixel", "clicks": 2 }))
                .unwrap();
        assert_eq!(click["unit"], "pixel");
        assert_eq!(click["events"].as_array().unwrap().len(), 5);

        let drag =
            build_move_payload(&json!({ "fromX": 0.1, "fromY": 0.2, "x": 0.6, "y": 0.7 })).unwrap();
        let evs = drag["events"].as_array().unwrap();
        assert_eq!(evs[0]["type"], "move");
        assert_eq!(evs[1]["type"], "mouse_down");
        assert_eq!(evs.last().unwrap()["type"], "mouse_up");

        let typed = build_type_payload(&json!({ "text": "Xin chào", "submit": true })).unwrap();
        let tevs = typed["events"].as_array().unwrap();
        assert_eq!(tevs[0]["type"], "text");
        assert_eq!(tevs[1]["key"], "Enter");
        assert_eq!(tevs[2]["type"], "key_up");

        let combo = build_key_payload(&json!({ "keys": ["ctrl", "KeyC"] })).unwrap();
        let cevs = combo["events"].as_array().unwrap();
        assert_eq!(cevs.len(), 4);
        assert_eq!(cevs[0]["type"], "key_down");
        assert_eq!(cevs[0]["key"], "ctrl");
        assert_eq!(cevs[2]["type"], "key_up");
        assert_eq!(cevs[2]["key"], "KeyC");
        assert_eq!(cevs[3]["key"], "ctrl");
    }
}
