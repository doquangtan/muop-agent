//! Tóm tắt ngắn kết quả tool dùng chung cho các provider (Claude và agy): đưa vào thông tin thao tác
//! của lượt và vào delta/bàn giao.

use serde_json::Value;

/// Độ dài tối đa của tóm tắt một kết quả tool
pub const TOOL_RESULT_BRIEF_CHARS: usize = 240;

/// Tóm tắt ngắn một kết quả tool: nếu là JSON object thì lấy các trường đơn giản (chuỗi ngắn một dòng, số, bool),
/// còn lại lấy đầu văn bản với khoảng trắng gọn lại.
pub fn brief_tool_result(text: &str) -> String {
    let t = text.trim();
    let mut out = String::new();
    if let Ok(Value::Object(map)) = serde_json::from_str::<Value>(t) {
        let parts: Vec<String> = map
            .iter()
            .filter_map(|(k, v)| match v {
                Value::String(s) if s.chars().count() <= 80 && !s.contains('\n') => {
                    Some(format!("{k}={s}"))
                }
                Value::Number(_) | Value::Bool(_) => Some(format!("{k}={v}")),
                _ => None,
            })
            .collect();
        out = parts.join(", ");
    }
    if out.is_empty() {
        out = t.split_whitespace().collect::<Vec<_>>().join(" ");
    }
    if out.chars().count() > TOOL_RESULT_BRIEF_CHARS {
        let head: String = out.chars().take(TOOL_RESULT_BRIEF_CHARS).collect();
        out = format!("{head}…");
    }
    out
}
