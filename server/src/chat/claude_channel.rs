//! Kênh hỏi đáp với tiến trình Claude Code đang chạy.
//!
//! Claude Code chạy ở chế độ stream-json với `--permission-prompt-tool stdio`. Khi cần hỏi người dùng
//! (tool `AskUserQuestion`), CLI gửi `control_request` (`can_use_tool`) trên stdout và CHỜ
//! `control_response` trên stdin, nên lượt đứng yên cho tới khi có đáp án (đã kiểm chứng: trả lời sau
//! 20 giây vẫn được dùng trong cùng lượt).
//!
//! Server giữ stdin của từng tiến trình theo conversation. Tin nhắn tiếp theo của conversation có câu hỏi
//! đang chờ được ghi thành `control_response` vào đúng tiến trình đó, không khởi tạo lượt mới.

use super::*;
use std::sync::Arc;
use tokio::io::AsyncWriteExt;
use tokio::process::ChildStdin;

/// Tên tool hỏi người dùng của Claude Code
pub(crate) const ASK_USER_TOOL: &str = "AskUserQuestion";

/// Stdin của một tiến trình Claude, dùng chung giữa luồng đọc lượt và luồng nhận đáp án
pub(crate) type SharedStdin = Arc<tokio::sync::Mutex<ChildStdin>>;

/// Yêu cầu hỏi đang chờ đáp án
#[derive(Clone)]
pub(crate) struct PendingAsk {
    pub request_id: String,
    /// `input` gốc của tool (có `questions`), gửi lại trong `updatedInput`
    pub input: Value,
}

#[derive(Clone)]
pub(crate) struct ClaudeChannel {
    pub stdin: SharedStdin,
    pub pending: Option<PendingAsk>,
}

/// Các kênh đang mở, theo conversation id
pub(crate) type ClaudeChannels = Arc<std::sync::Mutex<HashMap<String, ClaudeChannel>>>;

/// Đăng ký (hoặc giữ) kênh của conversation. Gọi khi biết conversation id của lượt.
pub(crate) fn register(state: &AppState, cid: &str, stdin: &SharedStdin) {
    if let Ok(mut map) = state.claude_channels.lock() {
        map.entry(cid.to_string())
            .and_modify(|c| c.stdin = stdin.clone())
            .or_insert_with(|| ClaudeChannel {
                stdin: stdin.clone(),
                pending: None,
            });
    }
}

/// Gỡ kênh khi lượt kết thúc. Chỉ gỡ nếu kênh vẫn là của tiến trình này (lượt mới có thể đã thay thế).
pub(crate) fn unregister(state: &AppState, cid: &str, stdin: &SharedStdin) {
    if let Ok(mut map) = state.claude_channels.lock() {
        if map.get(cid).is_some_and(|c| Arc::ptr_eq(&c.stdin, stdin)) {
            map.remove(cid);
        }
    }
}

/// Ghi nhận câu hỏi đang chờ đáp án của conversation
pub(crate) fn set_pending(state: &AppState, cid: &str, request_id: &str, input: &Value) {
    if let Ok(mut map) = state.claude_channels.lock() {
        if let Some(channel) = map.get_mut(cid) {
            channel.pending = Some(PendingAsk {
                request_id: request_id.to_string(),
                input: input.clone(),
            });
        }
    }
}

/// Lấy (và xóa) câu hỏi đang chờ của conversation, kèm stdin của tiến trình
fn take_pending(state: &AppState, cid: &str) -> Option<(SharedStdin, PendingAsk)> {
    let mut map = state.claude_channels.lock().ok()?;
    let channel = map.get_mut(cid)?;
    let pending = channel.pending.take()?;
    Some((channel.stdin.clone(), pending))
}

/// Danh sách nội dung câu hỏi trong `input` của tool `AskUserQuestion`
pub(crate) fn question_texts(input: &Value) -> Vec<String> {
    input
        .get("questions")
        .and_then(|v| v.as_array())
        .map(|qs| {
            qs.iter()
                .filter_map(|q| q.get("question").and_then(|v| v.as_str()))
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect()
        })
        .unwrap_or_default()
}

/// Đáp án cho từng câu hỏi. Tin nhắn có dòng `- <câu hỏi>: <đáp án>` (định dạng app gửi) thì lấy đúng
/// đáp án của từng câu; không có thì toàn bộ tin nhắn là đáp án của mọi câu.
pub(crate) fn answers_for(text: &str, questions: &[String]) -> Vec<(String, String)> {
    let lines: Vec<&str> = text.lines().map(str::trim).collect();
    questions
        .iter()
        .map(|q| {
            let prefix = format!("- {q}: ");
            let structured = lines
                .iter()
                .find_map(|l| l.strip_prefix(prefix.as_str()))
                .map(|a| a.trim().to_string())
                .filter(|a| !a.is_empty());
            (
                q.clone(),
                structured.unwrap_or_else(|| text.trim().to_string()),
            )
        })
        .collect()
}

/// Dòng JSON `control_response` cho một yêu cầu hỏi, kèm đáp án trong `updatedInput.answers`
pub(crate) fn answer_line(request_id: &str, input: &Value, answers: &[(String, String)]) -> String {
    let mut updated = input.clone();
    let map: serde_json::Map<String, Value> = answers
        .iter()
        .map(|(q, a)| (q.clone(), Value::String(a.clone())))
        .collect();
    if let Some(obj) = updated.as_object_mut() {
        obj.insert("answers".to_string(), Value::Object(map));
    }
    response_line(
        request_id,
        json!({ "behavior": "allow", "updatedInput": updated }),
    )
}

/// Dòng JSON `control_response` từ chối một yêu cầu quyền (tool không được hỏi từ máy chủ)
pub(crate) fn deny_line(request_id: &str, message: &str) -> String {
    response_line(
        request_id,
        json!({ "behavior": "deny", "message": message }),
    )
}

fn response_line(request_id: &str, response: Value) -> String {
    let mut line = json!({
        "type": "control_response",
        "response": {
            "subtype": "success",
            "request_id": request_id,
            "response": response,
        },
    })
    .to_string();
    line.push('\n');
    line
}

/// Ghi một dòng vào stdin của tiến trình
pub(crate) async fn write_line(stdin: &SharedStdin, line: &str) -> Result<(), String> {
    let mut pipe = stdin.lock().await;
    pipe.write_all(line.as_bytes())
        .await
        .map_err(|e| format!("Không gửi được đáp án tới Claude: {e}"))?;
    pipe.flush()
        .await
        .map_err(|e| format!("Không gửi được đáp án tới Claude: {e}"))
}

/// Nếu conversation đang có câu hỏi chờ đáp án, ghi `text` làm đáp án vào tiến trình đang chờ.
///
/// - `None`: không có câu hỏi chờ, người gọi tiếp tục như một lượt chat thường.
/// - `Some(Ok(()))`: đã gửi đáp án; lượt hiện tại tiếp tục.
/// - `Some(Err(..))`: tiến trình không nhận được đáp án (ví dụ đã thoát); người gọi báo lỗi.
pub(crate) async fn try_answer(
    state: &AppState,
    cid: &str,
    text: &str,
) -> Option<Result<(), String>> {
    let (stdin, pending) = take_pending(state, cid)?;
    let questions = question_texts(&pending.input);
    let answers = answers_for(text, &questions);
    let line = answer_line(&pending.request_id, &pending.input, &answers);
    match write_line(&stdin, &line).await {
        Ok(()) => Some(Ok(())),
        Err(e) => {
            // Tiến trình đã chết: bỏ kênh để lần gửi sau mở lượt mới theo `--resume`
            unregister(state, cid, &stdin);
            Some(Err(e))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn input() -> Value {
        json!({
            "questions": [
                {"question": "Màu nào?", "options": [{"label": "Đỏ"}, {"label": "Xanh"}]},
                {"question": "Size?", "options": [{"label": "S"}]}
            ]
        })
    }

    #[test]
    fn question_texts_reads_each_question() {
        assert_eq!(
            question_texts(&input()),
            vec!["Màu nào?".to_string(), "Size?".to_string()]
        );
        assert!(question_texts(&json!({})).is_empty());
    }

    #[test]
    fn structured_answer_is_split_per_question() {
        let text = "Trả lời câu hỏi:\n- Màu nào?: Xanh\n- Size?: S, M";
        let qs = question_texts(&input());
        assert_eq!(
            answers_for(text, &qs),
            vec![
                ("Màu nào?".to_string(), "Xanh".to_string()),
                ("Size?".to_string(), "S, M".to_string()),
            ]
        );
    }

    #[test]
    fn free_text_answers_every_question() {
        let qs = question_texts(&input());
        let answers = answers_for("Đỏ", &qs);
        assert_eq!(answers[0].1, "Đỏ");
        assert_eq!(answers[1].1, "Đỏ");
    }

    #[test]
    fn answer_line_puts_answers_in_updated_input() {
        let line = answer_line(
            "req-1",
            &input(),
            &[("Màu nào?".to_string(), "Xanh".to_string())],
        );
        let v: Value = serde_json::from_str(line.trim()).unwrap();
        assert_eq!(v["type"], "control_response");
        assert_eq!(v["response"]["request_id"], "req-1");
        assert_eq!(v["response"]["response"]["behavior"], "allow");
        assert_eq!(
            v["response"]["response"]["updatedInput"]["answers"]["Màu nào?"],
            "Xanh"
        );
        // Giữ nguyên các trường gốc của tool
        assert!(v["response"]["response"]["updatedInput"]["questions"].is_array());
    }

    #[test]
    fn deny_line_is_a_denial_with_message() {
        let line = deny_line("req-2", "không hỗ trợ");
        let v: Value = serde_json::from_str(line.trim()).unwrap();
        assert_eq!(v["response"]["response"]["behavior"], "deny");
        assert_eq!(v["response"]["response"]["message"], "không hỗ trợ");
    }
}
