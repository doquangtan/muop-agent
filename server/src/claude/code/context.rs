//! Phân rã cửa sổ ngữ cảnh của một conversation Claude, giống lệnh `/context`.
//!
//! Dùng control request `get_context_usage` của CLI (cùng giao thức SDK mà extension dùng): CLI nạp lại
//! conversation bằng `--resume`, tự đếm token từng thành phần (system prompt, tool, MCP, skill, bộ nhớ,
//! tin nhắn...) rồi trả về. Không gọi model nên không tốn token, và không ghi transcript.

use super::control;
use serde_json::Value;

/// Kết quả thô của `get_context_usage` cho conversation `--resume` trong `cwd` trên tài khoản chính.
/// `extra_args` là tham số chọn model, system prompt, thư mục (xem `chat::claude_context_args`).
pub fn context_usage_raw(extra_args: &[String], cwd: &str) -> Result<Value, String> {
    context_usage_raw_for(None, extra_args, cwd)
}

/// Giống [`context_usage_raw`] nhưng hỗ trợ tài khoản sandbox (`Some(id)` bọc `bwrap`).
#[allow(dead_code)]
pub fn context_usage_raw_for(
    account: Option<&str>,
    extra_args: &[String],
    cwd: &str,
) -> Result<Value, String> {
    let replies = control::query_session_for(account, extra_args, cwd, &["get_context_usage"])?;
    match replies.replies.into_iter().next() {
        Some((_, reply)) => reply,
        None => Err("Claude Code CLI không trả về dữ liệu context".to_string()),
    }
}
