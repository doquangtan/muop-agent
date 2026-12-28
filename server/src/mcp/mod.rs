//! MCP server của máy này (stdio): `muop-agent-server mcp`.
//!
//! Mỗi máy chạy một tiến trình như vậy. Claude CLI khởi chạy nó theo cấu hình user-scope (xem
//! `install.rs`), nên mọi lượt chat Claude trên máy này đều có các tool. Tool chỉ gọi REST của chính
//! máy này (`127.0.0.1`) và không mở cổng mới.
//!
//! Lưu ý: chế độ này không được ghi gì ra stdout ngoài khung JSON-RPC, nên không khởi tạo tracing.

mod desktop;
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
                let window_id = args.get("windowId").and_then(Value::as_u64);
                self.http
                    .post(format!("{}/api/screen/start", self.base))
                    .json(&json!({
                        "withControl": with_control,
                        "reselect": reselect,
                        "screenIndex": screen_index,
                        "windowId": window_id,
                    }))
                    .send()
            }
            "screen_windows" => self
                .http
                .get(format!("{}/api/screen/windows", self.base))
                .send(),
            "screen_select" => {
                let index = args.get("index").and_then(Value::as_u64);
                let window_id = args.get("windowId").and_then(Value::as_u64);
                if index.is_none() && window_id.is_none() {
                    return Err(
                        "Cần 'index' (màn hình) hoặc 'windowId' (cửa sổ từ screen_windows)"
                            .to_string(),
                    );
                }
                self.http
                    .post(format!("{}/api/screen/select", self.base))
                    .json(&json!({ "index": index, "windowId": window_id }))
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
                    .timeout(Duration::from_secs(65))
                    .json(&body)
                    .send()
            }
            "screen_move" => {
                let body = build_move_payload(args)?;
                self.http
                    .post(format!("{}/api/screen/input", self.base))
                    .timeout(Duration::from_secs(65))
                    .json(&body)
                    .send()
            }
            "screen_scroll" => {
                let body = build_scroll_payload(args)?;
                self.http
                    .post(format!("{}/api/screen/input", self.base))
                    .timeout(Duration::from_secs(65))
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
                    .timeout(Duration::from_secs(65))
                    .json(&body)
                    .send()
            }
            "delegate_list_models" => self
                .http
                .get(format!("{}/api/delegation/models", self.base))
                .send(),
            "delegate_quota" => {
                let cid = args
                    .get("parentConversationId")
                    .or_else(|| args.get("conversationId"))
                    .and_then(Value::as_str)
                    .unwrap_or("");
                self.http
                    .get(format!("{}/api/delegation/quota", self.base))
                    .query(&[("conversationId", cid)])
                    .send()
            }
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
            "pm_edit_plan" => self
                .http
                .post(format!("{}/api/delegation/plan/edit", self.base))
                .json(args)
                .send(),
            "pm_edit_task" => self
                .http
                .post(format!("{}/api/delegation/plan/edit-task", self.base))
                .json(args)
                .send(),
            name if desktop::is_desktop_tool(name) => return self.call_desktop(name, args),
            other => return Err(format!("Không có tool {other}")),
        }
        .map_err(|e| {
            let msg = format!("Không gọi được muop-agent trên máy này: {e}");
            if is_screen_input_tool(tool) {
                redact_input_error(tool, args, msg)
            } else {
                msg
            }
        })?;
        let val = Self::read_json(resp)?;
        if is_screen_input_tool(tool) {
            Ok(redact_input_response(tool, args, val))
        } else {
            Ok(val)
        }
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

/// Lý do dùng chuột (không bắt buộc): chuỗi đã cắt khoảng trắng, tối đa 500 ký tự, để máy chủ ghi sổ.
fn with_reason(mut payload: Value, args: &Value) -> Value {
    let reason: String = args
        .get("reason")
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("")
        .chars()
        .take(500)
        .collect();
    if !reason.is_empty() {
        if let Some(obj) = payload.as_object_mut() {
            obj.insert("reason".to_string(), json!(reason));
        }
    }
    payload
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
    let ax_only = args.get("axOnly").and_then(Value::as_bool).unwrap_or(false);
    Ok(with_reason(
        json!({
            "autoEnableControl": arg_auto_control(args),
            "unit": unit,
            "events": events,
            "axOnly": ax_only,
        }),
        args,
    ))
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
    Ok(with_reason(
        json!({
            "autoEnableControl": arg_auto_control(args),
            "unit": unit,
            "events": events,
        }),
        args,
    ))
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
    Ok(with_reason(
        json!({
            "autoEnableControl": arg_auto_control(args),
            "unit": unit,
            "events": events,
        }),
        args,
    ))
}

pub fn build_type_payload(args: &Value) -> Result<Value, String> {
    let text = args
        .get("text")
        .and_then(Value::as_str)
        .ok_or_else(|| "Thiếu tham số 'text'".to_string())?;
    let submit = args.get("submit").and_then(Value::as_bool).unwrap_or(false);
    let secret = args.get("secret").and_then(Value::as_bool).unwrap_or(false);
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
        "secret": secret,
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
    let secret = args.get("secret").and_then(Value::as_bool).unwrap_or(false);
    let mut payload = json!({
        "autoEnableControl": arg_auto_control(args),
        "unit": arg_unit(args)?,
        "events": events,
    });
    if secret {
        if let Some(obj) = payload.as_object_mut() {
            obj.insert("secret".to_string(), json!(true));
        }
        Ok(payload)
    } else {
        Ok(with_reason(payload, args))
    }
}

fn is_screen_input_tool(name: &str) -> bool {
    matches!(name, "screen_type" | "screen_key" | "screen_input")
}

fn collect_sensitive_values(args: &Value) -> Vec<String> {
    let mut out = Vec::new();
    if let Some(text) = args.get("text").and_then(Value::as_str) {
        if !text.is_empty() {
            out.push(text.to_string());
        }
    }
    if let Some(events) = args.get("events").and_then(Value::as_array) {
        for ev in events {
            let kind = ev.get("type").and_then(Value::as_str).unwrap_or("");
            if matches!(kind, "text" | "key_down") {
                if let Some(text) = ev.get("text").and_then(Value::as_str) {
                    if !text.is_empty() {
                        out.push(text.to_string());
                    }
                }
            }
            if matches!(kind, "key_down" | "key_up") {
                if let Some(key) = ev.get("key").and_then(Value::as_str) {
                    if !key.is_empty() {
                        out.push(key.to_string());
                    }
                }
            }
        }
    }
    out
}

fn redact_input_error(tool: &str, args: &Value, mut msg: String) -> String {
    if !is_screen_input_tool(tool) {
        return msg;
    }
    for val in collect_sensitive_values(args) {
        if val.len() >= 3 {
            msg = msg.replace(&val, "***");
        }
    }
    msg
}

fn redact_input_value(value: &mut Value) {
    match value {
        Value::Object(map) => {
            let kind = map
                .get("type")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            if matches!(kind.as_str(), "text" | "key_down") {
                if let Some(text) = map.get_mut("text") {
                    if !text.is_null() {
                        *text = json!("***");
                    }
                }
            }
            if matches!(kind.as_str(), "key_down" | "key_up") {
                if let Some(key) = map.get_mut("key") {
                    if !key.is_null() {
                        *key = json!("***");
                    }
                }
            }
            for (k, v) in map.iter_mut() {
                if k == "text" && v.is_string() {
                    *v = json!("***");
                } else {
                    redact_input_value(v);
                }
            }
        }
        Value::Array(items) => {
            for item in items {
                redact_input_value(item);
            }
        }
        _ => {}
    }
}

/// Che nội dung `text`/`key` trong phản hồi MCP của `screen_type`/`screen_key`/`screen_input`.
/// Khi `secret=true`, chỉ giữ lại trường trạng thái an toàn (bỏ `body`/`events`/`reason`/`text`/`key`).
pub fn redact_input_response(tool: &str, args: &Value, mut resp: Value) -> Value {
    if !is_screen_input_tool(tool) {
        return resp;
    }
    let secret = args.get("secret").and_then(Value::as_bool).unwrap_or(false);
    if secret {
        let mut safe = serde_json::Map::new();
        if let Some(obj) = resp.as_object() {
            for field in ["ok", "pointer", "applied", "status"] {
                if let Some(v) = obj.get(field) {
                    safe.insert(field.to_string(), v.clone());
                }
            }
            if let Some(err) = obj.get("error").and_then(Value::as_str) {
                safe.insert(
                    "error".to_string(),
                    json!(redact_input_error(tool, args, err.to_string())),
                );
            }
        }
        safe.insert("secret".to_string(), json!(true));
        return Value::Object(safe);
    }
    redact_input_value(&mut resp);
    if let Some(obj) = resp.as_object_mut() {
        if let Some(err) = obj.get("error").and_then(Value::as_str).map(str::to_string) {
            obj.insert(
                "error".to_string(),
                json!(redact_input_error(tool, args, err)),
            );
        }
    }
    resp
}

/// Hướng dẫn gửi cho model khi khởi tạo MCP: ưu tiên thao tác KHÔNG chiếm chuột của người dùng.
/// Đoạn riêng cho macOS được ghép theo nền tảng đang chạy.
fn mcp_instructions() -> String {
    let mut text = String::from(
        "Điều khiển máy chủ muop-agent. Khi cần thao tác trên giao diện, thử theo thứ tự này:\n\
         1. desk_apps → desk_tree / desk_find → desk_act / desk_text: đọc và bấm nút qua trợ năng, KHÔNG chiếm con trỏ. Đây là cách ưu tiên.\n\
         2. screen_type / screen_key: chỉ gửi phím, KHÔNG chiếm con trỏ. Phím đi vào app đang focus nên phải xác nhận đúng app trước.\n\
         3. screen_click / screen_move / screen_scroll / screen_input: phương án cuối, chiếm con trỏ của người dùng. Luôn điền reason.\n\
         Chỉ xem màn hình: screen_capture (không điều khiển). Để chỉ quay một cửa sổ: screen_windows rồi screen_select {windowId}.\n\
         Mở một cuộc trò chuyện, nút hay mục danh sách: desk_find (role + name) rồi desk_act press. KHÔNG dùng screen_click cho việc này khi desk_act press làm được; báo người dùng nếu không làm được.\n\
         Cuộn nội dung: desk_find role=AXScrollBar rồi desk_act increment/decrement (macOS), không chiếm chuột.\n\
         Đọc cây: maxNodes 30–80 mỗi bước; nếu desk_tree báo quá dài thì thu hẹp window/ref thay vì tăng maxNodes.\n\
         App Electron (Zalo, Chrome, Slack...) thường không đưa nội dung vào cây trợ năng: nếu desk_find không thấy chữ cần đọc thì dùng screen_capture.",
    );
    if cfg!(target_os = "macos") {
        text.push_str(
            "\nTrên macOS: một lần click trái vào nút có AXPress được bấm qua trợ năng, không đưa con trỏ tới đó. \
             desk_notify, desk_dialog và desk_media không có trên macOS.",
        );
    }
    text
}

/// Định nghĩa tool gửi cho client qua `tools/list`
/// Định nghĩa tool `pm_edit_task` (sửa một task chưa khởi chạy, gọi `POST /api/delegation/plan/edit-task`).
fn pm_edit_task_tool() -> Value {
    json!({
        "name": "pm_edit_task",
        "description": "Sửa MỘT task CHƯA khởi chạy (status planned) của kế hoạch, kể cả khi kế hoạch đang chạy (executing): đổi model, title, role, prompt, scopeFiles, dependsOn, acceptanceCriteria, estimatedComplexity; trường không gửi thì giữ nguyên. Dùng sau mỗi task_completed: gọi delegate_quota, rà lại các task còn chờ rồi sửa nếu CLI sắp hết quota, bị chặn bởi mức tối thiểu, đang dồn tải, hoặc kết quả task trước làm prompt/phạm vi cần đổi. Task đã chạy/xong/lỗi bị từ chối (409): task lỗi dùng pm_add_task với replaces. model không được rỗng; model cùng CLI với điều phối viên mà quota 5h còn lại dưới mức tối thiểu bị 409; dependsOn sai hoặc tạo vòng lặp thì không ghi gì. Kế hoạch đang chờ duyệt dùng pm_edit_plan.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "planId": { "type": "string" },
                "task": {
                    "type": "object",
                    "properties": {
                        "id": { "type": "string", "description": "ID task cần sửa (đã có trong kế hoạch)." },
                        "title": { "type": "string" },
                        "role": { "type": "string" },
                        "model": { "type": "string", "minLength": 1, "description": "Model ID đầy đủ do điều phối viên chọn; không được để trống." },
                        "scopeFiles": { "type": "array", "items": { "type": "string" } },
                        "dependsOn": { "type": "array", "items": { "type": "string" } },
                        "prompt": { "type": "string" },
                        "acceptanceCriteria": { "type": "array", "items": { "type": "string" } },
                        "estimatedComplexity": { "type": "string", "enum": ["small", "medium", "large"] }
                    },
                    "required": ["id"]
                }
            },
            "required": ["planId", "task"]
        }
    })
}

/// Định nghĩa tool `pm_edit_plan` (sửa kế hoạch đang chờ duyệt, gọi `POST /api/delegation/plan/edit`).
fn pm_edit_plan_tool() -> Value {
    json!({
        "name": "pm_edit_plan",
        "description": "Sửa kế hoạch PM đang ở trạng thái pending_approval (chờ người dùng duyệt) theo ghi chú của người dùng, hoặc khi tự thấy cần chỉnh plan chưa duyệt. Chỉ dùng cho plan chờ duyệt; plan đã duyệt hoặc đang chạy bị từ chối (409). Mỗi ghi chú đang mở (noteStatus=open, xem delegate_plan_status) phải được trả lời trong replies, mỗi planTaskId một phản hồi. Trường không gửi thì giữ nguyên. Sau khi sửa, kế hoạch VẪN chờ duyệt: KHÔNG reject rồi nộp lại kế hoạch; hãy dừng lượt bằng một dòng trạng thái và chờ người dùng duyệt.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "parentConversationId": { "type": "string" },
                "planId": { "type": "string" },
                "goal": { "type": "string" },
                "assumptions": { "type": "array", "items": { "type": "string" } },
                "verificationSteps": { "type": "array", "items": { "type": "string" } },
                "tasks": {
                    "type": "array",
                    "description": "Task cần sửa hoặc thêm. id đã có thì sửa các trường được gửi; id mới thì thêm task (cần title, prompt).",
                    "items": {
                        "type": "object",
                        "properties": {
                            "id": { "type": "string" },
                            "title": { "type": "string" },
                            "role": { "type": "string" },
                            "model": { "type": "string", "minLength": 1, "description": "Model ID đầy đủ do điều phối viên chọn; không được để trống." },
                            "scopeFiles": { "type": "array", "items": { "type": "string" } },
                            "dependsOn": { "type": "array", "items": { "type": "string" } },
                            "prompt": { "type": "string" },
                            "acceptanceCriteria": { "type": "array", "items": { "type": "string" } },
                            "estimatedComplexity": { "type": "string", "enum": ["small", "medium", "large"] }
                        },
                        "required": ["id"]
                    }
                },
                "removeTaskIds": { "type": "array", "items": { "type": "string" }, "description": "Chỉ xóa được task đang planned hoặc queued." },
                "replies": {
                    "type": "array",
                    "description": "Phản hồi cho từng ghi chú của người dùng, mỗi planTaskId một phản hồi.",
                    "items": {
                        "type": "object",
                        "properties": {
                            "planTaskId": { "type": "string" },
                            "reply": { "type": "string" }
                        },
                        "required": ["planTaskId", "reply"]
                    }
                }
            },
            "required": ["parentConversationId", "planId"]
        }
    })
}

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
                    },
                    "windowId": {
                        "type": "integer",
                        "description": "Quay riêng một cửa sổ (id từ screen_windows) thay vì cả màn hình."
                    }
                }
            }
        },
        {
            "name": "screen_windows",
            "description": "Liệt kê cửa sổ app có thể quay riêng (id, tiêu đề, app, kích thước). Linux cần tiện ích GNOME muop-windows@muop.vn; macOS cần quyền Ghi màn hình. Dùng id với screen_select/screen_start (windowId) để chỉ thấy đúng cửa sổ đó, kể cả khi bị che.",
            "inputSchema": {
                "type": "object",
                "properties": {}
            }
        },
        {
            "name": "screen_select",
            "description": "Chuyển nguồn đang stream và điều khiển: màn hình theo index (0, 1, ...) trong screens của screen_status, hoặc riêng một cửa sổ theo windowId từ screen_windows. Chọn index để quay lại toàn màn hình.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "index": {
                        "type": "integer",
                        "description": "Chỉ số màn hình cần chuyển tới (0-based)."
                    },
                    "windowId": {
                        "type": "integer",
                        "description": "Id cửa sổ cần quay riêng (từ screen_windows)."
                    }
                }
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
            "description": "Di chuyển chuột và click trên chính máy hiện tại (không bị chặn loopback như trên app). Hỗ trợ tọa độ chuẩn hóa [0.0..1.0] hoặc pixel theo kích thước từ screen_capture. CHỈ dùng khi desk_find/desk_act không làm được; lệnh này chiếm con trỏ chuột của người dùng. Đây là PHƯƠNG ÁN CUỐI, sau desk_* và screen_type/screen_key.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "x": { "type": "number", "description": "Tọa độ X (0.0..1.0 nếu unit=normalized, hoặc pixel nếu unit=pixel)." },
                    "y": { "type": "number", "description": "Tọa độ Y (0.0..1.0 nếu unit=normalized, hoặc pixel nếu unit=pixel)." },
                    "button": { "type": "string", "enum": ["left", "right", "middle"], "description": "Nút chuột (mặc định left)." },
                    "clicks": { "type": "integer", "description": "Số lần bấm: 1=click, 2=double-click (mặc định 1)." },
                    "unit": { "type": "string", "enum": ["normalized", "pixel"], "description": "Hệ tọa độ (mặc định normalized)." },
                    "reason": { "type": "string", "description": "Nên điền: vì sao không dùng được desk_* (ví dụ: ứng dụng không hỗ trợ AT-SPI, nút canvas không có ref). Máy chủ ghi lại để kiểm tra." },
                    "autoEnableControl": { "type": "boolean", "description": "Tự bật quyền điều khiển nếu chưa bật (mặc định true)." },
                    "axOnly": { "type": "boolean", "description": "true (khuyến nghị để mở chat/nút trên macOS): chỉ bấm qua trợ năng tại điểm đó, KHÔNG đưa con trỏ thật tới. Nếu không có nút bấm được thì báo lỗi, không chiếm chuột. Chỉ áp dụng cho một click trái." }
                },
                "required": ["x", "y"]
            }
        },
        {
            "name": "screen_move",
            "description": "Di chuyển con trỏ chuột tới (x, y), hoặc kéo-thả (drag) từ (fromX, fromY) tới (x, y) trên chính máy hiện tại. CHỈ dùng khi desk_find/desk_act không làm được; lệnh này chiếm con trỏ chuột của người dùng. Đây là PHƯƠNG ÁN CUỐI, sau desk_* và screen_type/screen_key.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "x": { "type": "number" },
                    "y": { "type": "number" },
                    "fromX": { "type": "number", "description": "Tọa độ X bắt đầu kéo (tuỳ chọn, truyền cùng fromY)." },
                    "fromY": { "type": "number", "description": "Tọa độ Y bắt đầu kéo (tuỳ chọn, truyền cùng fromX)." },
                    "button": { "type": "string", "enum": ["left", "right", "middle"], "description": "Nút chuột giữ khi kéo (mặc định left)." },
                    "unit": { "type": "string", "enum": ["normalized", "pixel"] },
                    "reason": { "type": "string", "description": "Nên điền: vì sao không dùng được desk_* (ví dụ: ứng dụng không hỗ trợ AT-SPI, nút canvas không có ref). Máy chủ ghi lại để kiểm tra." },
                    "autoEnableControl": { "type": "boolean" }
                },
                "required": ["x", "y"]
            }
        },
        {
            "name": "screen_scroll",
            "description": "Cuộn chuột trên chính máy hiện tại (dy > 0 cuộn xuống, dy < 0 cuộn lên; dx > 0 cuộn phải). CHỈ dùng khi desk_find/desk_act không làm được; lệnh này chiếm con trỏ chuột của người dùng. Đây là PHƯƠNG ÁN CUỐI, sau desk_* và screen_type/screen_key.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "dx": { "type": "number", "description": "Số nấc cuộn ngang (mặc định 0)." },
                    "dy": { "type": "number", "description": "Số nấc cuộn dọc (mặc định 0; dương=xuống, âm=lên)." },
                    "x": { "type": "number", "description": "Tọa độ X đưa chuột tới trước khi cuộn (tuỳ chọn)." },
                    "y": { "type": "number", "description": "Tọa độ Y đưa chuột tới trước khi cuộn (tuỳ chọn)." },
                    "unit": { "type": "string", "enum": ["normalized", "pixel"] },
                    "reason": { "type": "string", "description": "Nên điền: vì sao không dùng được desk_* (ví dụ: ứng dụng không hỗ trợ AT-SPI, nút canvas không có ref). Máy chủ ghi lại để kiểm tra." },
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
                    "secret": { "type": "boolean", "description": "Nếu true, đánh dấu nội dung nhạy cảm (mã PIN/mật khẩu): không ghi nội dung vào log/ledger/phản hồi (mặc định false)." },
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
            "description": "Gửi hàng loạt sự kiện điều khiển thô (move, mouse_down, mouse_up, scroll, key_down, key_up, text, release_all) kèm delayMs tuỳ chọn giữa các bước trên chính máy hiện tại. CHỈ dùng khi desk_find/desk_act không làm được; lệnh này chiếm con trỏ chuột của người dùng. Đây là PHƯƠNG ÁN CUỐI, sau desk_* và screen_type/screen_key.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "events": {
                        "type": "array",
                        "items": { "type": "object" },
                        "description": "Danh sách sự kiện RemoteInputEvent, mỗi phần tử có thể kèm delayMs."
                    },
                    "unit": { "type": "string", "enum": ["normalized", "pixel"] },
                    "reason": { "type": "string", "description": "Nên điền: vì sao không dùng được desk_* (ví dụ: ứng dụng không hỗ trợ AT-SPI, nút canvas không có ref). Máy chủ ghi lại để kiểm tra." },
                    "autoEnableControl": { "type": "boolean" }
                },
                "required": ["events"]
            }
        }
    ]) {
        Value::Array(v) => v,
        _ => Vec::new(),
    };
    let mut desk_tools = desktop::tool_definitions();
    tools.append(&mut desk_tools);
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
            "name": "delegate_quota",
            "description": "Đọc quota từng CLI (Claude, Antigravity, Codex): quota 5h và tuần (đã dùng và còn lại), số task đang chạy, model khả dụng kèm lý do, mức quota 5h còn lại tối thiểu của điều phối viên. Chỉ đọc, không gọi CLI. Gọi TRƯỚC khi nộp kế hoạch, trước khi giao việc hoặc đổi model, và trước khi xử lý task_failed (bắt buộc khi failureKind là rate_limit). Quota chỉ là cổng chặn: chọn model theo vai trò và độ khó, không dồn việc vào CLI chỉ vì còn nhiều quota.",
            "inputSchema": {
                "type": "object",
                "properties": {
                    "parentConversationId": { "type": "string", "description": "ID conversation PM đang gọi (bắt buộc)." }
                },
                "required": ["parentConversationId"]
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
                    "model": { "type": "string", "description": "Model ID đầy đủ do điều phối viên tự chọn (theo bảng priority và delegate_quota)." },
                    "preferredRoleHint": { "type": "string", "description": "Tùy chọn: lọc ưu tiên model khớp roleHint." },
                    "parentStepIndex": { "type": "integer", "description": "Tùy chọn: chỉ số bước gọi trong transcript cha." }
                },
                "required": ["parentConversationId", "prompt", "model"]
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
                                "model": { "type": "string", "minLength": 1, "description": "BẮT BUỘC: Model ID đầy đủ do điều phối viên tự chọn theo bảng Priority và delegate_quota; không được để trống." },
                                "scopeFiles": { "type": "array", "items": { "type": "string" } },
                                "dependsOn": { "type": "array", "items": { "type": "string" } },
                                "prompt": { "type": "string" },
                                "acceptanceCriteria": { "type": "array", "items": { "type": "string" } },
                                "estimatedComplexity": { "type": "string", "enum": ["small", "medium", "large"] }
                            },
                            "required": ["id", "title", "role", "model", "scopeFiles", "prompt", "acceptanceCriteria"]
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
    // Tách khỏi macro json! lớn để tránh vượt giới hạn đệ quy của compiler.
    delegation_tools.push(pm_edit_plan_tool());
    delegation_tools.push(pm_edit_task_tool());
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
                    "serverInfo": { "name": SERVER_NAME, "version": env!("CARGO_PKG_VERSION") },
                    "instructions": mcp_instructions()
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
                    Ok(v) => {
                        let v = if is_screen_input_tool(name) {
                            redact_input_response(name, &args, v)
                        } else {
                            v
                        };
                        rpc_result(&id, format_tool_response(v))
                    }
                    Err(e) => {
                        let e = if is_screen_input_tool(name) {
                            redact_input_error(name, &args, e)
                        } else {
                            e
                        };
                        rpc_result(&id, tool_result(e, true))
                    }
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

/// `mcp_config.json` của agy trong một thư mục HOME tùy ý: `<home>/.gemini/config/mcp_config.json`.
pub fn agy_mcp_config_in_home(home: &std::path::Path) -> std::path::PathBuf {
    home.join(".gemini").join("config").join("mcp_config.json")
}

/// Kết quả của [`register_agy_in_home`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AgyHomeRegistration {
    /// Đã thêm mục `muop-agent` mới vào file.
    Added,
    /// Mục `muop-agent` đã có sẵn (kể cả do người dùng sửa tay): không ghi gì.
    AlreadyPresent,
}

/// Thêm mục `muop-agent` (chạy `<exe> mcp`, kèm `env.PORT`) vào `mcp_config.json` của agy trong `home`.
///
/// Ghi trực tiếp JSON thay vì gọi `agy mcp add`, vì lệnh đó chỉ ghi vào HOME của tiến trình hiện tại.
/// Idempotent: nếu đã có mục `muop-agent` thì không đổi file; các mục MCP khác được giữ nguyên.
/// File có JSON hỏng hoặc cấu trúc lạ thì trả lỗi và KHÔNG ghi đè.
pub fn register_agy_in_home(
    home: &std::path::Path,
    exe: &str,
    port: u16,
) -> Result<AgyHomeRegistration, String> {
    let path = agy_mcp_config_in_home(home);
    let mut root: Value = match std::fs::read_to_string(&path) {
        Ok(text) => serde_json::from_str(&text)
            .map_err(|e| format!("mcp_config.json không đọc được (không ghi đè): {e}"))?,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => json!({}),
        Err(e) => return Err(format!("Không đọc được mcp_config.json: {e}")),
    };
    let top = root
        .as_object_mut()
        .ok_or_else(|| "mcp_config.json không phải object JSON (không ghi đè)".to_string())?;
    let servers = top.entry("mcpServers").or_insert_with(|| json!({}));
    let map = servers
        .as_object_mut()
        .ok_or_else(|| "mcpServers không phải object (không ghi đè)".to_string())?;
    if map.contains_key(SERVER_NAME) {
        return Ok(AgyHomeRegistration::AlreadyPresent);
    }
    map.insert(
        SERVER_NAME.to_string(),
        json!({
            "command": exe,
            "args": ["mcp"],
            "env": { "PORT": port.to_string() },
            "disabled": false
        }),
    );
    write_json_atomic(&path, &root)?;
    Ok(AgyHomeRegistration::Added)
}

/// File `.claude.json` của Claude Code trong một thư mục HOME tùy ý: `<home>/.claude.json`.
pub fn claude_config_in_home(home: &std::path::Path) -> std::path::PathBuf {
    home.join(".claude.json")
}

/// Kết quả đăng ký MCP `muop-agent` trong cấu hình của một HOME.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HomeRegistration {
    /// Đã thêm mục `muop-agent` mới.
    Added,
    /// Đã cập nhật mục `muop-agent` (khi đường dẫn binary, đối số hoặc `env.PORT` đổi).
    Updated,
    /// Mục `muop-agent` đã có sẵn (giữ nguyên, không ghi lại file).
    AlreadyPresent,
}

/// Mục `mcpServers.muop-agent` chuẩn cho Claude Code (stdio, kèm `env.PORT`).
pub(crate) fn claude_mcp_entry(exe: &str, port: u16) -> Value {
    json!({
        "type": "stdio",
        "command": exe,
        "args": ["mcp"],
        "env": { "PORT": port.to_string() }
    })
}

fn read_claude_config_json(path: &std::path::Path) -> Result<Value, String> {
    match std::fs::symlink_metadata(path) {
        Ok(meta) if !meta.file_type().is_file() => {
            return Err(format!(
                "{} không phải file thường (không ghi đè)",
                path.display()
            ));
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(json!({})),
        Err(e) => return Err(format!("Không đọc được {}: {e}", path.display())),
        Ok(_) => {}
    }
    let text = std::fs::read_to_string(path)
        .map_err(|e| format!("Không đọc được {}: {e}", path.display()))?;
    serde_json::from_str(&text)
        .map_err(|e| format!(".claude.json không đọc được (không ghi đè): {e}"))
}

/// Thêm mục `muop-agent` (chạy `<exe> mcp`, kèm `env.PORT`) vào `<home>/.claude.json`.
///
/// Ghi trực tiếp JSON thay vì gọi `claude mcp add`, vì lệnh đó chỉ ghi vào HOME hiện tại.
/// Idempotent: nếu đã có mục `muop-agent` thì giữ nguyên (không đè chỉnh sửa tay).
/// File có JSON hỏng hoặc cấu trúc lạ thì trả lỗi và KHÔNG ghi đè.
pub fn register_claude_in_home(
    home: &std::path::Path,
    exe: &str,
    port: u16,
) -> Result<HomeRegistration, String> {
    let path = claude_config_in_home(home);
    let mut root = read_claude_config_json(&path)?;
    let top = root
        .as_object_mut()
        .ok_or_else(|| ".claude.json không phải object JSON (không ghi đè)".to_string())?;
    let servers = top.entry("mcpServers").or_insert_with(|| json!({}));
    let map = servers
        .as_object_mut()
        .ok_or_else(|| "mcpServers không phải object (không ghi đè)".to_string())?;
    if map.contains_key(SERVER_NAME) {
        return Ok(HomeRegistration::AlreadyPresent);
    }
    map.insert(SERVER_NAME.to_string(), claude_mcp_entry(exe, port));
    write_json_atomic_0600(&path, &root)?;
    Ok(HomeRegistration::Added)
}

/// Đảm bảo mục `muop-agent` trong `<home>/.claude.json` trỏ đúng binary `exe`, đối số `["mcp"]`
/// và `env.PORT = port`.
///
/// Dùng khi server khởi động để cập nhật lại đường dẫn binary cho mọi tài khoản sandbox Claude
/// (sau khi build/cài lại). Chỉ ghi JSON trong `home`, KHÔNG gọi CLI `claude`.
/// Giữ nguyên toàn bộ khóa khác trong `.claude.json`, các MCP server khác và biến `env` phụ.
/// File có JSON hỏng hoặc cấu trúc lạ thì trả lỗi và KHÔNG ghi đè.
pub fn ensure_claude_entry_in_home(
    home: &std::path::Path,
    exe: &str,
    port: u16,
) -> Result<HomeRegistration, String> {
    let path = claude_config_in_home(home);
    let mut root = read_claude_config_json(&path)?;
    let top = root
        .as_object_mut()
        .ok_or_else(|| ".claude.json không phải object JSON (không ghi đè)".to_string())?;
    let servers = top.entry("mcpServers").or_insert_with(|| json!({}));
    let map = servers
        .as_object_mut()
        .ok_or_else(|| "mcpServers không phải object (không ghi đè)".to_string())?;
    let port_str = port.to_string();

    let Some(existing) = map.get_mut(SERVER_NAME) else {
        map.insert(SERVER_NAME.to_string(), claude_mcp_entry(exe, port));
        write_json_atomic_0600(&path, &root)?;
        return Ok(HomeRegistration::Added);
    };

    let matches = existing.get("type").and_then(Value::as_str) == Some("stdio")
        && existing.get("command").and_then(Value::as_str) == Some(exe)
        && existing
            .get("args")
            .and_then(Value::as_array)
            .is_some_and(|args| args.len() == 1 && args[0].as_str() == Some("mcp"))
        && existing.pointer("/env/PORT").and_then(Value::as_str) == Some(port_str.as_str());
    if matches {
        return Ok(HomeRegistration::AlreadyPresent);
    }

    if let Some(obj) = existing.as_object_mut() {
        obj.insert("type".to_string(), json!("stdio"));
        obj.insert("command".to_string(), json!(exe));
        obj.insert("args".to_string(), json!(["mcp"]));
        let env = obj.entry("env").or_insert_with(|| json!({}));
        if let Some(env_map) = env.as_object_mut() {
            env_map.insert("PORT".to_string(), json!(port_str));
        } else {
            *env = json!({ "PORT": port_str });
        }
    } else {
        *existing = claude_mcp_entry(exe, port);
    }
    write_json_atomic_0600(&path, &root)?;
    Ok(HomeRegistration::Updated)
}

const CODEX_MCP_PATH: [&str; 2] = ["mcp_servers", SERVER_NAME];
const CODEX_ENV_PATH: [&str; 3] = ["mcp_servers", SERVER_NAME, "env"];
const CODEX_TOML_ERROR: &str = "Không nhận diện được cấu hình MCP trong config.toml";

#[derive(Clone, Copy)]
struct TomlInsertion {
    offset: usize,
    depth: usize,
    // Trong bảng inline, cờ cho biết đã có mục đứng trước điểm chèn.
    inline: Option<bool>,
}

#[derive(Default)]
struct CodexMcpEdits {
    insertions: std::collections::BTreeMap<Vec<String>, TomlInsertion>,
    values: std::collections::BTreeMap<Vec<String>, std::ops::Range<usize>>,
    has_server: bool,
}

fn codex_toml_tokens(text: &str) -> Vec<regex::Match<'_>> {
    static TOKENS: std::sync::OnceLock<regex::Regex> = std::sync::OnceLock::new();
    // Chuỗi và chú thích được đọc nguyên khối để dấu ngoặc hay tên bảng bên trong
    // chúng không bị nhận nhầm là cấu trúc TOML.
    TOKENS
        .get_or_init(|| {
            regex::Regex::new(
                r#"(?s)#[^\r\n]*|"{3}(?:\\.|[^"\\]|"{1,2}(?:\\.|[^"\\]))*?"{3,5}|'{3}.*?'{3,5}|"(?:\\.|[^"\\\r\n])*"|'[^'\r\n]*'|[a-zA-Z0-9_-]+|[^ \r\t]"#,
            )
            .expect("biểu thức tách token TOML hợp lệ")
        })
        .find_iter(text)
        .filter(|token| !token.as_str().starts_with('#'))
        .collect()
}

fn toml_string(token: &str) -> Option<String> {
    let (quote, multiline) = match token.as_bytes() {
        [b'\'', b'\'', b'\'', ..] if token.len() >= 6 => ("'''", true),
        [b'"', b'"', b'"', ..] if token.len() >= 6 => ("\"\"\"", true),
        [b'\'', ..] => ("'", false),
        [b'"', ..] => ("\"", false),
        _ => return None,
    };
    let inner = token.strip_prefix(quote)?.strip_suffix(quote)?;
    let inner = if multiline {
        inner
            .strip_prefix("\r\n")
            .or_else(|| inner.strip_prefix('\n'))
            .unwrap_or(inner)
            .replace("\r\n", "\n")
    } else {
        inner.to_string()
    };
    if quote.starts_with('\'') {
        return Some(inner);
    }
    if let Ok(value) = serde_json::from_str(token) {
        return Some(value);
    }
    let mut chars = inner.chars().peekable();
    let mut decoded = String::new();
    while let Some(ch) = chars.next() {
        if ch != '\\' {
            decoded.push(ch);
            continue;
        }
        let escape = chars.next()?;
        decoded.push(match escape {
            '"' | '\\' => escape,
            'b' => '\u{08}',
            't' => '\t',
            'n' => '\n',
            'f' => '\u{0c}',
            'r' => '\r',
            'e' => '\u{1b}',
            'u' | 'U' | 'x' => {
                let digits = match escape {
                    'u' => 4,
                    'U' => 8,
                    _ => 2,
                };
                let mut code = 0;
                for _ in 0..digits {
                    code = code * 16 + chars.next()?.to_digit(16)?;
                }
                char::from_u32(code)?
            }
            ' ' | '\t' | '\n' if multiline => {
                if escape != '\n' {
                    while chars.next_if(|c| matches!(c, ' ' | '\t')).is_some() {}
                    if chars.next()? != '\n' {
                        return None;
                    }
                }
                while chars.next_if(|c| matches!(c, ' ' | '\t' | '\n')).is_some() {}
                continue;
            }
            _ => return None,
        });
    }
    Some(decoded)
}

fn toml_key_path(tokens: &[regex::Match<'_>]) -> Result<Vec<String>, &'static str> {
    if tokens.len() % 2 == 0 {
        return Err(CODEX_TOML_ERROR);
    }
    tokens
        .iter()
        .enumerate()
        .filter_map(|(i, token)| {
            let token = token.as_str();
            if i % 2 == 1 {
                return (token != ".").then_some(Err(CODEX_TOML_ERROR));
            }
            Some(if token.starts_with(['"', '\'']) {
                toml_string(token).ok_or(CODEX_TOML_ERROR)
            } else if token
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
            {
                Ok(token.to_string())
            } else {
                Err(CODEX_TOML_ERROR)
            })
        })
        .collect()
}

/// Tìm điểm kết thúc của giá trị, bỏ qua dấu phân cách trong mảng và bảng inline.
fn toml_value_end(tokens: &[regex::Match<'_>], delimiter: &str) -> Result<usize, &'static str> {
    let mut closers = Vec::new();
    for (i, token) in tokens.iter().enumerate() {
        let token = token.as_str();
        if token == delimiter && closers.is_empty() {
            return Ok(i);
        }
        match token {
            "[" => closers.push("]"),
            "{" => closers.push("}"),
            "]" | "}" if closers.pop() != Some(token) => return Err(CODEX_TOML_ERROR),
            "\"" | "'" => return Err(CODEX_TOML_ERROR),
            _ => {}
        }
    }
    if closers.is_empty() {
        Ok(tokens.len())
    } else {
        Err(CODEX_TOML_ERROR)
    }
}

impl CodexMcpEdits {
    fn read_assignment(
        &mut self,
        parent: &[String],
        insertion: TomlInsertion,
        tokens: &[regex::Match<'_>],
    ) -> Result<(), &'static str> {
        let equals = tokens
            .iter()
            .position(|token| token.as_str() == "=")
            .ok_or(CODEX_TOML_ERROR)?;
        let mut key = parent.to_vec();
        key.extend(toml_key_path(&tokens[..equals])?);
        let value = &tokens[equals + 1..];
        let (Some(first), Some(last)) = (value.first(), value.last()) else {
            return Err(CODEX_TOML_ERROR);
        };
        self.has_server |= key.get(..2).is_some_and(|path| path == CODEX_MCP_PATH);
        // Khóa chấm định nghĩa các bảng ngầm. Khi thiếu khóa cùng bảng, dùng
        // điểm chèn của khóa chấm để tránh khai báo lại bảng bằng tiêu đề.
        for depth in parent.len() + 1..key.len().min(CODEX_ENV_PATH.len() + 1) {
            if key[..depth] == CODEX_ENV_PATH[..depth] {
                self.insertions
                    .entry(key[..depth].to_vec())
                    .or_insert(insertion);
            }
        }
        if CODEX_ENV_PATH
            .get(..key.len())
            .is_some_and(|path| key == path)
        {
            if first.as_str() != "{" || last.as_str() != "}" {
                return Err(CODEX_TOML_ERROR);
            }
            let inline = TomlInsertion {
                offset: last.start(),
                depth: key.len(),
                inline: Some(value.len() > 2),
            };
            self.insertions.insert(key.clone(), inline);
            let mut remaining = &value[1..value.len() - 1];
            while !remaining.is_empty() {
                remaining = &remaining[remaining
                    .iter()
                    .take_while(|token| token.as_str() == "\n")
                    .count()..];
                if remaining.is_empty() {
                    break;
                }
                let end = toml_value_end(remaining, ",")?;
                self.read_assignment(&key, inline, &remaining[..end])?;
                remaining = remaining.get(end + 1..).unwrap_or_default();
            }
        } else if key == ["mcp_servers", SERVER_NAME, "command"]
            || key == ["mcp_servers", SERVER_NAME, "args"]
            || key == ["mcp_servers", SERVER_NAME, "env", "PORT"]
        {
            if self.values.insert(key, first.start()..last.end()).is_some() {
                return Err(CODEX_TOML_ERROR);
            }
        }
        Ok(())
    }

    fn read(text: &str) -> Result<Self, &'static str> {
        let mut edits = Self::default();
        let tokens = codex_toml_tokens(text);
        let mut remaining = tokens.as_slice();
        let mut table = Vec::new();
        let mut insertion = TomlInsertion {
            offset: 0,
            depth: 0,
            inline: None,
        };

        while !remaining.is_empty() {
            let header = remaining[0].as_str() == "[";
            let end = toml_value_end(remaining, "\n")?;
            if header {
                let line = &remaining[..end];
                let array_table = line.get(1).is_some_and(|token| token.as_str() == "[");
                let brackets = if array_table { 2 } else { 1 };
                let key = line
                    .get(brackets..line.len().saturating_sub(brackets))
                    .filter(|_| line.last().is_some_and(|token| token.as_str() == "]"))
                    .ok_or(CODEX_TOML_ERROR)?;
                table = toml_key_path(key)?;
                edits.has_server |= table.get(..2).is_some_and(|path| path == CODEX_MCP_PATH);
                if table.len() <= CODEX_ENV_PATH.len() && table == CODEX_ENV_PATH[..table.len()] {
                    if array_table {
                        return Err(CODEX_TOML_ERROR);
                    }
                    insertion = TomlInsertion {
                        offset: remaining.get(end).map_or(text.len(), |token| token.end()),
                        depth: table.len(),
                        inline: None,
                    };
                    edits.insertions.insert(table.clone(), insertion);
                }
            } else if end != 0 {
                edits.read_assignment(&table, insertion, &remaining[..end])?;
            }
            remaining = remaining.get(end + 1..).unwrap_or_default();
        }
        Ok(edits)
    }
}

fn toml_mcp_value_matches(value: &str, expected: &str, array: bool) -> bool {
    if !array {
        return toml_string(value).as_deref() == Some(expected);
    }
    let tokens = codex_toml_tokens(value);
    let tokens: Vec<_> = tokens
        .iter()
        .map(|token| token.as_str())
        .filter(|token| *token != "\n")
        .collect();
    match tokens.as_slice() {
        ["[", arg, "]"] | ["[", arg, ",", "]"] => toml_string(arg).as_deref() == Some(expected),
        _ => false,
    }
}

fn update_codex_mcp(
    text: &str,
    exe: &str,
    port: u16,
) -> Result<(String, HomeRegistration), &'static str> {
    let edits = CodexMcpEdits::read(text)?;
    let port = port.to_string();
    let mut changes = Vec::new();
    let mut inserted = std::collections::BTreeMap::<usize, String>::new();
    let mut new_tables = std::collections::BTreeMap::<&[&str], String>::new();
    for (table, name, expected, array) in [
        (&CODEX_MCP_PATH[..], "command", exe, false),
        (&CODEX_MCP_PATH[..], "args", "mcp", true),
        (&CODEX_ENV_PATH[..], "PORT", port.as_str(), false),
    ] {
        let mut key: Vec<String> = table.iter().map(|part| (*part).to_string()).collect();
        key.push(name.to_string());
        let mut value = serde_json::Value::String(expected.to_string())
            .to_string()
            .replace('\u{7f}', "\\u007F");
        if array {
            value = format!("[{value}]");
        }
        let parent = &key[..key.len() - 1];
        if let Some(range) = edits.values.get(&key) {
            if !toml_mcp_value_matches(&text[range.clone()], expected, array) {
                changes.push((range.clone(), value));
            }
        } else if let Some(insertion) = edits.insertions.get(parent).or_else(|| {
            (1..parent.len())
                .rev()
                .filter_map(|depth| edits.insertions.get(&parent[..depth]))
                .find(|scope| scope.inline.is_some())
        }) {
            let assignment = format!("{} = {value}", key[insertion.depth..].join("."));
            let addition = inserted.entry(insertion.offset).or_default();
            if let Some(nonempty) = insertion.inline {
                if nonempty || !addition.is_empty() {
                    addition.push_str(", ");
                }
                addition.push_str(&assignment);
            } else {
                if insertion.offset == text.len() && !text.ends_with('\n') && addition.is_empty() {
                    addition.push('\n');
                }
                addition.push_str(&assignment);
                addition.push('\n');
            }
        } else {
            new_tables
                .entry(table)
                .or_default()
                .push_str(&format!("{name} = {value}\n"));
        }
    }
    if !new_tables.is_empty() {
        let addition = inserted.entry(text.len()).or_default();
        for (table, entries) in new_tables {
            if (!text.is_empty() || !addition.is_empty()) && !addition.ends_with("\n\n") {
                if addition.is_empty() && !text.ends_with('\n') {
                    addition.push('\n');
                }
                addition.push('\n');
            }
            addition.push_str(&format!("[{}]\n{entries}", table.join(".")));
        }
    }
    changes.extend(inserted.into_iter().map(|(at, value)| (at..at, value)));
    if changes.is_empty() {
        return Ok((String::new(), HomeRegistration::AlreadyPresent));
    }
    changes.sort_by_key(|(range, _)| (range.start, range.end));
    let mut output = text.to_string();
    for (range, value) in changes.into_iter().rev() {
        output.replace_range(range, &value);
    }
    let result = if edits.has_server {
        HomeRegistration::Updated
    } else {
        HomeRegistration::Added
    };
    Ok((output, result))
}

/// Cập nhật mục muop-agent trong config.toml của profile, giữ nguyên các thiết lập khác.
fn ensure_codex_entry(
    path: &std::path::Path,
    exe: &str,
    port: u16,
) -> Result<HomeRegistration, String> {
    let codex_dir = path.parent().expect("config.toml có thư mục cha");
    match std::fs::symlink_metadata(codex_dir) {
        Ok(meta) if !meta.is_dir() => {
            return Err(format!("{} không phải thư mục thật", codex_dir.display()));
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            let mut builder = std::fs::DirBuilder::new();
            #[cfg(unix)]
            {
                use std::os::unix::fs::DirBuilderExt;
                builder.mode(0o700);
            }
            builder
                .create(codex_dir)
                .map_err(|e| format!("Không tạo được {}: {e}", codex_dir.display()))?;
        }
        Err(e) => return Err(format!("Không đọc được {}: {e}", codex_dir.display())),
        _ => {}
    }
    let current = match std::fs::symlink_metadata(path) {
        Ok(meta) if meta.is_file() => std::fs::read_to_string(path)
            .map_err(|e| format!("Không đọc được {}: {e}", path.display()))?,
        Ok(_) => return Err(format!("{} không phải file thường", path.display())),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(e) => return Err(format!("Không đọc được {}: {e}", path.display())),
    };
    let (updated, result) = update_codex_mcp(&current, exe, port)?;
    if result != HomeRegistration::AlreadyPresent {
        write_config_atomic_0600(path, &updated)?;
    }
    Ok(result)
}

/// Ghi JSON qua file tạm rồi đổi tên, tạo thư mục cha nếu thiếu.
fn write_json_atomic(path: &std::path::Path, value: &Value) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| format!("Không tạo được thư mục: {e}"))?;
    }
    let text =
        serde_json::to_string_pretty(value).map_err(|e| format!("Không chuyển được JSON: {e}"))?;
    let tmp = path.with_extension("json.tmp");
    std::fs::write(&tmp, format!("{text}\n"))
        .map_err(|e| format!("Không ghi được file tạm: {e}"))?;
    std::fs::rename(&tmp, path).map_err(|e| format!("Không đổi được tên file cấu hình: {e}"))
}

/// Ghi JSON qua file tạm với quyền `0600` (trên Unix) rồi đổi tên nguyên tử.
pub(crate) fn write_json_atomic_0600(path: &std::path::Path, value: &Value) -> Result<(), String> {
    let text =
        serde_json::to_string_pretty(value).map_err(|e| format!("Không chuyển được JSON: {e}"))?;
    write_config_atomic_0600(path, &format!("{text}\n"))
}

fn write_config_atomic_0600(path: &std::path::Path, text: &str) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| format!("Không tạo được thư mục: {e}"))?;
    }
    let tmp = path.with_extension(format!("tmp-{}", uuid::Uuid::new_v4().simple()));
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut file = opts
        .open(&tmp)
        .map_err(|e| format!("Không mở được file tạm: {e}"))?;
    let result = (|| {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            file.set_permissions(std::fs::Permissions::from_mode(0o600))
                .map_err(|e| format!("Không đặt được quyền 0600 cho file tạm: {e}"))?;
        }
        file.write_all(text.as_bytes())
            .map_err(|e| format!("Không ghi được file tạm: {e}"))?;
        file.sync_all()
            .map_err(|e| format!("Không đồng bộ được file tạm: {e}"))?;
        drop(file);
        std::fs::rename(&tmp, path).map_err(|e| format!("Không đổi được tên file cấu hình: {e}"))
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    result
}

#[cfg(test)]
mod claude_home_tests {
    use super::*;

    fn temp_home(tag: &str) -> std::path::PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!(
            "muop-mcp-claude-home-{tag}-{}-{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn register_claude_creates_entry_with_port_0600_and_is_idempotent() {
        let home = temp_home("create");
        let r = register_claude_in_home(&home, "/opt/muop/muop-agent-server", 9911).unwrap();
        assert_eq!(r, HomeRegistration::Added);
        let path = claude_config_in_home(&home);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }
        let text = std::fs::read_to_string(&path).unwrap();
        let v: Value = serde_json::from_str(&text).unwrap();
        let entry = &v["mcpServers"][SERVER_NAME];
        assert_eq!(entry["type"], "stdio");
        assert_eq!(entry["command"], "/opt/muop/muop-agent-server");
        assert_eq!(entry["args"], json!(["mcp"]));
        assert_eq!(entry["env"]["PORT"], "9911");

        // Lần hai với exe/cổng khác: giữ nguyên chỉnh sửa / mục đã có
        let r2 = register_claude_in_home(&home, "/other/exe", 1).unwrap();
        assert_eq!(r2, HomeRegistration::AlreadyPresent);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), text);
        let _ = std::fs::remove_dir_all(&home);
    }

    #[test]
    fn ensure_claude_entry_updates_when_binary_or_port_changes_and_preserves_others() {
        let home = temp_home("update");
        let path = claude_config_in_home(&home);
        std::fs::write(
            &path,
            r#"{
                "hasCompletedOnboarding": true,
                "theme": "dark",
                "mcpServers": {
                    "other": {"type": "stdio", "command": "/bin/other", "args": ["x"]},
                    "muop-agent": {"type": "stdio", "command": "/old/exe", "args": ["mcp"], "env": {"PORT": "8787", "EXTRA": "keep"}}
                }
            }"#,
        )
        .unwrap();

        let r = ensure_claude_entry_in_home(&home, "/new/exe", 9911).unwrap();
        assert_eq!(r, HomeRegistration::Updated);
        let text = std::fs::read_to_string(&path).unwrap();
        let v: Value = serde_json::from_str(&text).unwrap();
        assert_eq!(v["hasCompletedOnboarding"], true);
        assert_eq!(v["theme"], "dark");
        assert_eq!(v["mcpServers"]["other"]["command"], "/bin/other");
        assert_eq!(v["mcpServers"][SERVER_NAME]["command"], "/new/exe");
        assert_eq!(v["mcpServers"][SERVER_NAME]["args"], json!(["mcp"]));
        assert_eq!(v["mcpServers"][SERVER_NAME]["env"]["PORT"], "9911");
        assert_eq!(v["mcpServers"][SERVER_NAME]["env"]["EXTRA"], "keep");

        // Gọi lại đúng exe + cổng: không ghi lại file
        let r2 = ensure_claude_entry_in_home(&home, "/new/exe", 9911).unwrap();
        assert_eq!(r2, HomeRegistration::AlreadyPresent);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), text);
        let _ = std::fs::remove_dir_all(&home);
    }

    #[test]
    fn claude_home_refuses_to_overwrite_broken_json() {
        let home = temp_home("broken");
        let path = claude_config_in_home(&home);
        std::fs::write(&path, "{ not json").unwrap();
        assert!(register_claude_in_home(&home, "/exe", 8787).is_err());
        assert!(ensure_claude_entry_in_home(&home, "/exe", 8787).is_err());
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "{ not json");
        let _ = std::fs::remove_dir_all(&home);
    }
}

#[cfg(test)]
mod agy_home_tests {
    use super::*;

    fn temp_home(tag: &str) -> std::path::PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!(
            "muop-mcp-home-{tag}-{}-{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn register_creates_entry_with_port_and_is_idempotent() {
        let home = temp_home("create");
        let r = register_agy_in_home(&home, "/opt/muop/muop-agent-server", 9911).unwrap();
        assert_eq!(r, AgyHomeRegistration::Added);
        let text = std::fs::read_to_string(agy_mcp_config_in_home(&home)).unwrap();
        let v: Value = serde_json::from_str(&text).unwrap();
        let entry = &v["mcpServers"][SERVER_NAME];
        assert_eq!(entry["command"], "/opt/muop/muop-agent-server");
        assert_eq!(entry["args"], json!(["mcp"]));
        assert_eq!(entry["env"]["PORT"], "9911");
        assert_eq!(entry["disabled"], false);

        // Lần hai: không đổi file
        let r2 = register_agy_in_home(&home, "/other/exe", 1).unwrap();
        assert_eq!(r2, AgyHomeRegistration::AlreadyPresent);
        assert_eq!(
            std::fs::read_to_string(agy_mcp_config_in_home(&home)).unwrap(),
            text
        );
        let _ = std::fs::remove_dir_all(&home);
    }

    #[test]
    fn register_keeps_user_entries_and_does_not_overwrite_edited_muop_agent() {
        let home = temp_home("keep");
        let path = agy_mcp_config_in_home(&home);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let user = r#"{"mcpServers":{"other":{"command":"/bin/x","args":["a"]},"muop-agent":{"command":"/mine/custom","args":["mcp","--x"],"disabled":true}}}"#;
        std::fs::write(&path, user).unwrap();
        let r = register_agy_in_home(&home, "/opt/muop/muop-agent-server", 8787).unwrap();
        assert_eq!(r, AgyHomeRegistration::AlreadyPresent);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), user);
        let _ = std::fs::remove_dir_all(&home);
    }

    #[test]
    fn register_adds_muop_agent_next_to_existing_servers() {
        let home = temp_home("add");
        let path = agy_mcp_config_in_home(&home);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, r#"{"mcpServers":{"other":{"command":"/bin/x"}}}"#).unwrap();
        assert_eq!(
            register_agy_in_home(&home, "/exe", 8787).unwrap(),
            AgyHomeRegistration::Added
        );
        let v: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        assert_eq!(v["mcpServers"]["other"]["command"], "/bin/x");
        assert_eq!(v["mcpServers"][SERVER_NAME]["command"], "/exe");
        let _ = std::fs::remove_dir_all(&home);
    }

    #[test]
    fn register_refuses_to_overwrite_broken_json() {
        let home = temp_home("broken");
        let path = agy_mcp_config_in_home(&home);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, "{ not json").unwrap();
        assert!(register_agy_in_home(&home, "/exe", 8787).is_err());
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "{ not json");
        let _ = std::fs::remove_dir_all(&home);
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
    fn screen_click_payload_carries_ax_only_flag() {
        let on = build_click_payload(&json!({"x": 250, "y": 296, "unit": "pixel", "axOnly": true}))
            .unwrap();
        assert_eq!(on["axOnly"], true);
        let off = build_click_payload(&json!({"x": 250, "y": 296, "unit": "pixel"})).unwrap();
        assert_eq!(off["axOnly"], false);
        let schema = tool_by_name("screen_click");
        assert_eq!(
            schema["inputSchema"]["properties"]["axOnly"]["type"],
            "boolean"
        );
    }

    #[test]
    fn desk_tools_are_filtered_per_platform() {
        use crate::mcp::desktop::{tool_available, tool_definitions_for};
        let names = |macos: bool| -> Vec<String> {
            tool_definitions_for(macos)
                .iter()
                .filter_map(|t| t["name"].as_str().map(str::to_string))
                .collect()
        };
        let linux = names(false);
        let mac = names(true);
        for name in ["desk_notify", "desk_dialog", "desk_media"] {
            assert!(linux.iter().any(|n| n == name), "Linux thiếu {name}");
            assert!(
                !mac.iter().any(|n| n == name),
                "macOS không được đăng ký {name}"
            );
            assert!(!tool_available(name, true));
            assert!(tool_available(name, false));
        }
        for name in [
            "desk_status",
            "desk_apps",
            "desk_tree",
            "desk_find",
            "desk_act",
            "desk_text",
            "desk_launch",
            "desk_open",
        ] {
            assert!(mac.iter().any(|n| n == name), "macOS thiếu {name}");
        }
        assert_eq!(linux.iter().filter(|n| n.starts_with("desk_")).count(), 11);
        assert_eq!(mac.iter().filter(|n| n.starts_with("desk_")).count(), 8);
    }

    #[test]
    fn initialize_sends_non_mouse_first_instructions() {
        let b = fake();
        let r = handle_message(
            &json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}),
            &b,
        )
        .unwrap();
        let text = r["result"]["instructions"].as_str().unwrap_or_default();
        assert!(text.contains("desk_apps"));
        assert!(text.contains("KHÔNG chiếm con trỏ"));
        assert!(text.find("desk_apps") < text.find("screen_click"));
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
                "screen_windows",
                "screen_select",
                "screen_stop",
                "screen_capture",
                "screen_click",
                "screen_move",
                "screen_scroll",
                "screen_type",
                "screen_key",
                "screen_input",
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
                "delegate_list_models",
                "delegate_quota",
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
                "pm_edit_plan",
                "pm_edit_task",
            ]
        );
    }

    #[test]
    fn pm_edit_plan_schema_requires_plan_and_replies_shape() {
        let tools = tool_definitions();
        let tool = tools
            .as_array()
            .unwrap()
            .iter()
            .find(|t| t["name"] == "pm_edit_plan")
            .expect("pm_edit_plan");
        let required = tool["inputSchema"]["required"].as_array().unwrap();
        assert!(required.contains(&json!("parentConversationId")));
        assert!(required.contains(&json!("planId")));
        assert!(tool["description"]
            .as_str()
            .unwrap()
            .contains("pending_approval"));
        let reply = &tool["inputSchema"]["properties"]["replies"]["items"];
        assert_eq!(reply["required"], json!(["planTaskId", "reply"]));
        let task = &tool["inputSchema"]["properties"]["tasks"]["items"];
        assert_eq!(task["required"], json!(["id"]));
    }

    #[test]
    fn delegate_quota_is_listed_and_read_only() {
        let tools = tool_definitions();
        let tool = tools
            .as_array()
            .unwrap()
            .iter()
            .find(|t| t["name"] == "delegate_quota")
            .expect("delegate_quota");
        assert_eq!(tool["inputSchema"]["required"][0], "parentConversationId");
        assert!(tool["description"].as_str().unwrap().contains("Chỉ đọc"));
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

    fn pm_tool_calls() -> [(&'static str, &'static str, Value); 7] {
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
                "pm_edit_plan",
                "/api/delegation/plan/edit",
                json!({
                    "parentConversationId": "parent", "planId": "plan", "goal": "Mục tiêu mới",
                    "tasks": [{"id": "T1", "prompt": "Sửa theo ghi chú"}],
                    "replies": [{"planTaskId": "T1", "reply": "Đã rút gọn phạm vi"}]
                }),
            ),
            (
                "pm_edit_task",
                "/api/delegation/plan/edit-task",
                json!({
                    "planId": "plan", "task": {"id": "T2", "model": "codex:gpt-6.2-sol-high", "prompt": "Sửa theo kết quả T1"}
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
                "mcp__muop-agent__screen_windows",
                "mcp__muop-agent__screen_select",
                "mcp__muop-agent__screen_stop",
                "mcp__muop-agent__screen_capture",
                "mcp__muop-agent__screen_click",
                "mcp__muop-agent__screen_move",
                "mcp__muop-agent__screen_scroll",
                "mcp__muop-agent__screen_type",
                "mcp__muop-agent__screen_key",
                "mcp__muop-agent__screen_input",
                "mcp__muop-agent__desk_status",
                "mcp__muop-agent__desk_apps",
                "mcp__muop-agent__desk_tree",
                "mcp__muop-agent__desk_find",
                "mcp__muop-agent__desk_act",
                "mcp__muop-agent__desk_text",
                "mcp__muop-agent__desk_launch",
                "mcp__muop-agent__desk_open",
                "mcp__muop-agent__desk_notify",
                "mcp__muop-agent__desk_dialog",
                "mcp__muop-agent__desk_media",
                "mcp__muop-agent__delegate_list_models",
                "mcp__muop-agent__delegate_quota",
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
                "mcp__muop-agent__pm_edit_plan",
                "mcp__muop-agent__pm_edit_task",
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

    fn tool_by_name(name: &str) -> Value {
        tool_definitions()
            .as_array()
            .unwrap()
            .iter()
            .find(|t| t["name"] == name)
            .cloned()
            .unwrap_or_else(|| panic!("thiếu tool {name}"))
    }

    #[test]
    fn desk_tools_have_valid_schemas_and_priority_descriptions() {
        let required: [(&str, &[&str]); 11] = [
            ("desk_status", &[]),
            ("desk_apps", &[]),
            ("desk_tree", &[]),
            ("desk_find", &[]),
            ("desk_act", &["ref", "action"]),
            ("desk_text", &["ref", "op"]),
            ("desk_launch", &["app"]),
            ("desk_open", &["target"]),
            ("desk_notify", &["title"]),
            ("desk_dialog", &["text"]),
            ("desk_media", &["op"]),
        ];
        for (name, req) in required {
            let tool = tool_by_name(name);
            let schema = &tool["inputSchema"];
            assert_eq!(schema["type"], "object", "{name}");
            let props = schema["properties"].as_object().unwrap();
            let got: Vec<&str> = schema["required"]
                .as_array()
                .map(|a| a.iter().map(|v| v.as_str().unwrap()).collect())
                .unwrap_or_default();
            assert_eq!(got, req, "{name}");
            assert!(req.iter().all(|k| props.contains_key(*k)), "{name}");
            let desc = tool["description"].as_str().unwrap();
            assert!(desc.contains("Ưu tiên desk_*"), "{name}: {desc}");
            assert!(desc.contains("desk_"), "{name}");
        }
        let find = tool_by_name("desk_find")["description"]
            .as_str()
            .unwrap()
            .to_string();
        assert!(find.contains("desk_apps → desk_tree/desk_find → desk_act/desk_text"));
        assert!(find.contains("enableA11y=true"));
        assert_eq!(
            tool_by_name("desk_tree")["inputSchema"]["properties"]["maxDepth"]["maximum"],
            8
        );
        assert_eq!(
            tool_by_name("desk_tree")["inputSchema"]["properties"]["maxNodes"]["maximum"],
            150
        );
        assert_eq!(
            tool_by_name("desk_apps")["inputSchema"]["properties"]["onlyWithWindows"]["type"],
            "boolean"
        );
        assert_eq!(
            tool_by_name("desk_notify")["inputSchema"]["properties"]["urgency"]["enum"],
            json!(["low", "normal", "critical"])
        );
        let dialog_props = &tool_by_name("desk_dialog")["inputSchema"]["properties"];
        assert_eq!(
            dialog_props["kind"]["enum"],
            json!(["info", "question", "entry", "list"])
        );
        assert_eq!(dialog_props["default"]["type"], "string");
        assert_eq!(dialog_props["options"]["type"], "array");
        assert_eq!(dialog_props["options"]["items"]["type"], "string");
        assert_eq!(dialog_props["timeoutSecs"]["maximum"], 120);
        assert_eq!(
            tool_by_name("desk_media")["inputSchema"]["properties"]["op"]["enum"],
            json!(["list", "status", "play", "pause", "toggle", "next", "previous"])
        );
    }

    #[test]
    fn mouse_tools_are_last_resort_and_accept_reason() {
        for name in [
            "screen_click",
            "screen_move",
            "screen_scroll",
            "screen_input",
        ] {
            let tool = tool_by_name(name);
            let desc = tool["description"].as_str().unwrap();
            assert!(desc.contains("PHƯƠNG ÁN CUỐI"), "{name}");
            assert!(
                desc.contains("CHỈ dùng khi desk_find/desk_act không làm được; lệnh này chiếm con trỏ chuột của người dùng"),
                "{name}"
            );
            assert_eq!(
                tool["inputSchema"]["properties"]["reason"]["type"], "string",
                "{name}"
            );
            let req = tool["inputSchema"]["required"]
                .as_array()
                .cloned()
                .unwrap_or_default();
            assert!(
                !req.iter().any(|v| v == "reason"),
                "{name}: reason không bắt buộc"
            );
        }
    }

    #[test]
    fn mouse_payloads_carry_reason_only_when_given() {
        let with = |args: Value| {
            [
                build_click_payload(&args).unwrap(),
                build_move_payload(&args).unwrap(),
                build_scroll_payload(&args).unwrap(),
                build_raw_input_payload(&args).unwrap(),
            ]
        };
        let base = json!({ "x": 0.5, "y": 0.5, "events": [{ "type": "move", "x": 1, "y": 1 }] });
        for p in with(base.clone()) {
            assert!(p.get("reason").is_none());
        }
        let mut given = base.clone();
        given["reason"] = json!("  Canvas không có AT-SPI  ");
        for p in with(given) {
            assert_eq!(p["reason"], "Canvas không có AT-SPI");
        }
        let mut blank = base.clone();
        blank["reason"] = json!("   ");
        for p in with(blank) {
            assert!(p.get("reason").is_none());
        }
        let mut long = base;
        long["reason"] = json!("a".repeat(900));
        assert_eq!(
            build_click_payload(&long).unwrap()["reason"]
                .as_str()
                .unwrap()
                .len(),
            500
        );
    }

    #[test]
    fn desk_payload_builders_reject_bad_input() {
        use super::desktop::{build_apps_only_with_windows, build_payload};
        assert_eq!(build_apps_only_with_windows(&json!({})), Ok(false));
        assert_eq!(
            build_apps_only_with_windows(&json!({ "onlyWithWindows": true })),
            Ok(true)
        );
        assert!(build_apps_only_with_windows(&json!({ "onlyWithWindows": "yes" })).is_err());

        let bad: [(&str, Value); 29] = [
            ("desk_tree", json!({ "maxDepth": 9 })),
            ("desk_tree", json!({ "maxDepth": -1 })),
            ("desk_tree", json!({ "maxNodes": 601 })),
            ("desk_tree", json!({ "maxNodes": 0 })),
            ("desk_tree", json!({ "interactiveOnly": "yes" })),
            ("desk_tree", json!("chuỗi")),
            ("desk_find", json!({})),
            ("desk_find", json!({ "role": "button", "limit": 101 })),
            ("desk_find", json!({ "name": "   " })),
            ("desk_act", json!({ "action": "click" })),
            ("desk_act", json!({ "ref": "n1" })),
            ("desk_act", json!({ "ref": 5, "action": "click" })),
            ("desk_text", json!({ "ref": "n1", "op": "other" })),
            ("desk_text", json!({ "ref": "n1", "op": "set" })),
            (
                "desk_text",
                json!({ "ref": "n1", "op": "set", "text": "x", "position": 2 }),
            ),
            (
                "desk_text",
                json!({ "ref": "n1", "op": "get", "position": -1 }),
            ),
            ("desk_launch", json!({})),
            ("desk_launch", json!({ "app": "x", "args": [1] })),
            ("desk_open", json!({ "target": "" })),
            ("desk_open", json!({ "uri": "/tmp/a.txt" })),
            ("desk_notify", json!({ "body": "thiếu tiêu đề" })),
            ("desk_notify", json!({ "title": "X", "urgency": "high" })),
            ("desk_dialog", json!({ "message": "?" })),
            ("desk_dialog", json!({ "text": "?", "timeoutSecs": 121 })),
            ("desk_dialog", json!({ "text": "?", "kind": "confirm" })),
            ("desk_dialog", json!({ "text": "?", "kind": "list" })),
            (
                "desk_dialog",
                json!({ "text": "?", "kind": "list", "options": [] }),
            ),
            ("desk_media", json!({ "op": "stop" })),
            ("desk_media", json!({ "action": "status" })),
        ];
        for (tool, args) in bad {
            let err = build_payload(tool, &args).unwrap_err();
            assert!(!err.is_empty(), "{tool} {args}");
        }
        let good: [(&str, Value); 13] = [
            (
                "desk_tree",
                json!({ "app": "gedit", "maxDepth": 8, "maxNodes": 150 }),
            ),
            ("desk_find", json!({ "nameContains": "Lưu", "limit": 100 })),
            (
                "desk_act",
                json!({ "ref": "n1", "action": "click", "value": 3 }),
            ),
            (
                "desk_text",
                json!({ "ref": "n1", "op": "get", "position": 20000 }),
            ),
            (
                "desk_text",
                json!({ "ref": "n1", "op": "insert", "text": "xin chào", "position": 4 }),
            ),
            (
                "desk_launch",
                json!({ "app": "firefox", "args": ["https://example.com"] }),
            ),
            ("desk_open", json!({ "target": "/tmp/a.txt" })),
            (
                "desk_notify",
                json!({ "title": "Xong", "body": "Hoàn tất", "urgency": "low" }),
            ),
            (
                "desk_dialog",
                json!({ "text": "Tiếp tục?", "timeoutSecs": 120 }),
            ),
            (
                "desk_dialog",
                json!({ "kind": "entry", "title": "Tên", "text": "Nhập tên", "default": "Mướp" }),
            ),
            (
                "desk_dialog",
                json!({ "kind": "list", "text": "Chọn một mục", "options": ["A", "B"] }),
            ),
            ("desk_media", json!({ "op": "list" })),
            ("desk_media", json!({ "op": "status", "player": "spotify" })),
        ];
        for (tool, args) in good {
            assert_eq!(build_payload(tool, &args).unwrap(), args, "{tool}");
        }
    }

    #[test]
    fn only_desk_dialog_uses_a_long_http_timeout() {
        use super::desktop::{http_timeout, TOOL_NAMES};
        for name in TOOL_NAMES {
            match name {
                "desk_dialog" => {
                    let t = http_timeout(name).unwrap();
                    assert!(t >= Duration::from_secs(125));
                    assert!(t > HTTP_TIMEOUT);
                }
                _ => assert_eq!(http_timeout(name), None, "{name}"),
            }
        }
        assert_eq!(http_timeout("screen_click"), None);
    }

    #[tokio::test]
    async fn desk_mcp_backend_maps_calls_to_the_rest_contract() {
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
            let status = backend.call("desk_status", &json!({})).unwrap();
            assert_eq!(
                (status["method"].as_str(), status["path"].as_str()),
                (Some("GET"), Some("/api/desktop/status"))
            );
            assert!(status.get("a11yEnable").is_none());
            let enabled = backend
                .call("desk_status", &json!({ "enableA11y": true }))
                .unwrap();
            assert_eq!(enabled["path"], "/api/desktop/status");
            assert_eq!(enabled["a11yEnable"]["path"], "/api/desktop/a11y/enable");
            assert_eq!(enabled["a11yEnable"]["method"], "POST");
            let apps = backend.call("desk_apps", &json!({})).unwrap();
            assert_eq!(
                (
                    apps["method"].as_str(),
                    apps["path"].as_str(),
                    apps["query"].as_str(),
                ),
                (Some("GET"), Some("/api/desktop/apps"), None)
            );
            let apps_filtered = backend
                .call("desk_apps", &json!({ "onlyWithWindows": true }))
                .unwrap();
            assert_eq!(
                (
                    apps_filtered["method"].as_str(),
                    apps_filtered["path"].as_str(),
                    apps_filtered["query"].as_str(),
                ),
                (
                    Some("GET"),
                    Some("/api/desktop/apps"),
                    Some("onlyWithWindows=true")
                )
            );
            for (tool, path, args) in [
                (
                    "desk_tree",
                    "/api/desktop/tree",
                    json!({ "app": "gedit", "maxDepth": 3 }),
                ),
                (
                    "desk_find",
                    "/api/desktop/find",
                    json!({ "role": "button" }),
                ),
                (
                    "desk_act",
                    "/api/desktop/act",
                    json!({ "ref": "n", "action": "click" }),
                ),
                (
                    "desk_text",
                    "/api/desktop/text",
                    json!({ "ref": "n", "op": "get" }),
                ),
                (
                    "desk_launch",
                    "/api/desktop/launch",
                    json!({ "app": "gedit" }),
                ),
                (
                    "desk_open",
                    "/api/desktop/open",
                    json!({ "target": "/tmp" }),
                ),
                (
                    "desk_notify",
                    "/api/desktop/notify",
                    json!({ "title": "t", "urgency": "normal" }),
                ),
                (
                    "desk_dialog",
                    "/api/desktop/dialog",
                    json!({ "kind": "question", "text": "m" }),
                ),
                (
                    "desk_media",
                    "/api/desktop/media",
                    json!({ "op": "next" }),
                ),
            ] {
                let r = backend.call(tool, &args).unwrap();
                assert_eq!(r["method"], "POST", "{tool}");
                assert_eq!(r["path"], path, "{tool}");
                assert_eq!(r["body"], args, "{tool}");
            }
            assert!(backend.call("desk_act", &json!({ "ref": "n" })).is_err());
            for (tool, args) in [
                (
                    "screen_click",
                    json!({ "x": 0.1, "y": 0.2, "reason": "canvas" }),
                ),
                (
                    "screen_move",
                    json!({ "x": 0.3, "y": 0.4, "reason": "kéo thả" }),
                ),
                ("screen_scroll", json!({ "dy": 3, "reason": "cuộn canvas" })),
                (
                    "screen_input",
                    json!({ "events": [{ "type": "move", "x": 0.1, "y": 0.2 }], "reason": "chuỗi thô" }),
                ),
            ] {
                let r = backend.call(tool, &args).unwrap();
                assert_eq!(r["path"], "/api/screen/input", "{tool}");
                assert_eq!(r["body"]["reason"], args["reason"], "{tool}");
            }
        })
        .await
        .unwrap();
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

    #[test]
    fn screen_type_schema_and_payload_include_secret_flag() {
        let schema = tool_by_name("screen_type");
        assert_eq!(
            schema["inputSchema"]["properties"]["secret"]["type"],
            "boolean"
        );
        let normal = build_type_payload(&json!({ "text": "hello" })).unwrap();
        assert_eq!(normal["secret"], false);
        let secret = build_type_payload(&json!({ "text": "424242", "secret": true })).unwrap();
        assert_eq!(secret["secret"], true);
    }

    #[test]
    fn redacts_secret_and_text_in_mcp_input_responses_and_errors() {
        let args = json!({ "text": "pin-778899", "secret": true });
        let echoed = json!({
            "ok": false,
            "applied": 0,
            "body": { "events": [{ "type": "text", "text": "pin-778899" }], "reason": "PIN" },
            "error": "Không gửi được pin-778899"
        });
        let redacted = redact_input_response("screen_type", &args, echoed);
        let serialized = redacted.to_string();
        assert!(!serialized.contains("pin-778899"), "{serialized}");
        assert!(redacted.get("body").is_none(), "{serialized}");
        assert_eq!(redacted["secret"], true);
        assert_eq!(redacted["error"], "Không gửi được ***");

        // Ngay cả khi secret=false vẫn che text/key của sự kiện phản hồi lại
        let raw_args = json!({
            "events": [
                { "type": "key_down", "key": "Digit9", "text": "987654" },
                { "type": "key_up", "key": "Digit9" }
            ]
        });
        let raw_echo = json!({
            "ok": true,
            "body": {
                "events": [
                    { "type": "key_down", "key": "Digit9", "text": "987654" },
                    { "type": "key_up", "key": "Digit9" }
                ]
            }
        });
        let raw_redacted = redact_input_response("screen_input", &raw_args, raw_echo);
        let raw_str = raw_redacted.to_string();
        assert!(!raw_str.contains("987654"), "{raw_str}");
        assert!(!raw_str.contains("Digit9"), "{raw_str}");
        assert_eq!(raw_redacted["body"]["events"][0]["text"], "***");
        assert_eq!(raw_redacted["body"]["events"][0]["key"], "***");
        assert_eq!(raw_redacted["body"]["events"][1]["key"], "***");

        // screen_input với secret=true không chuyển reason xuống REST
        let secret_raw = build_raw_input_payload(&json!({
            "secret": true,
            "reason": "Gõ PIN 1234",
            "events": [{ "type": "text", "text": "1234" }]
        }))
        .unwrap();
        assert_eq!(secret_raw["secret"], true);
        assert!(secret_raw.get("reason").is_none(), "{secret_raw}");
    }
}
