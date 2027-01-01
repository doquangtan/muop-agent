//! Tóm tắt ngắn kết quả tool dùng chung cho các provider (Claude, agy, Codex và OpenCode):
//! đưa vào thông tin thao tác của lượt và vào delta/bàn giao.

use serde_json::Value;

/// Độ dài tối đa của tóm tắt một kết quả tool
pub const TOOL_RESULT_BRIEF_CHARS: usize = 240;

/// Tóm tắt ngắn một kết quả tool:
/// - Nếu là JSON object: lấy các trường đơn giản (chuỗi ngắn một dòng, số, bool).
/// - Nếu là mảng khối nội dung dạng OpenCode/MCP (`[{"type":"text","text":"..."}]`): gom phần `text`.
/// - Còn lại: lấy đầu văn bản với khoảng trắng gọn lại.
pub fn brief_tool_result(text: &str) -> String {
    let t = text.trim();
    let mut out = String::new();
    match serde_json::from_str::<Value>(t) {
        Ok(Value::Object(map)) => {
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
        Ok(Value::Array(items)) => {
            let texts: Vec<&str> = items
                .iter()
                .filter_map(|item| item.get("text").and_then(Value::as_str))
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .collect();
            if !texts.is_empty() {
                out = texts
                    .join(" ")
                    .split_whitespace()
                    .collect::<Vec<_>>()
                    .join(" ");
            }
        }
        _ => {}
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn opencode_text_blocks_and_structured_errors_summarize_cleanly() {
        let blocks = r#"[{"type":"text","text":"Read file /tmp/a.txt, lines 1-1\n1: hello"}]"#;
        assert_eq!(
            brief_tool_result(blocks),
            "Read file /tmp/a.txt, lines 1-1 1: hello"
        );
        let err = r#"{"type":"aborted","message":"Step interrupted"}"#;
        assert_eq!(
            brief_tool_result(err),
            "message=Step interrupted, type=aborted"
        );
        let plain = "  line 1\n\tline 2  ";
        assert_eq!(brief_tool_result(plain), "line 1 line 2");
    }
}
