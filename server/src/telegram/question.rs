//! Câu hỏi của AI gửi qua Telegram (Claude `AskUserQuestion`, agy `ask_question`).
//!
//! Khi AI hỏi:
//! 1. Tin stream đang chạy được đóng lại, giữ nội dung đã stream (`progress::take_segment`).
//! 2. Gửi tin câu hỏi MỚI kèm nút đáp án (callback `aq:<id>:<câu>:<đáp án>`). Người dùng cũng có thể gõ đáp án.
//! 3. Khi đủ đáp án, tin câu hỏi chuyển sang "đã trả lời" (bỏ nút) và:
//!    - Claude: lượt còn đang chạy, đáp án được ghi vào tiến trình (`try_answer`); mở tin stream MỚI để tiếp tục.
//!    - agy: lượt đã kết thúc; đáp án là lượt mới (agy tự nối vào câu hỏi đang chờ); tin stream của lượt mới
//!      là tin tiếp theo.
//!
//! Chỉ một câu hỏi mở cho mỗi chat (`telegram_questions.status = 'open'`).

use super::html::{b, esc};
use super::webhook::{self, Incoming};
use super::{end_turn, load_config, progress, reply};
use crate::chat::AppState;
use crate::infra::store::{self, TelegramQuestion, TelegramUserRow};
use crate::models::ChatSendRequest;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

/// Số đáp án tối đa hiện thành nút cho mỗi câu (tránh bàn phím quá dài)
const MAX_OPTIONS: usize = 8;
/// Độ dài tối đa của nhãn nút
const BUTTON_CHARS: usize = 40;
/// Nhắc hiện trong tin đóng đoạn stream khi đang chờ đáp án
const WAITING_NOTE: &str = "⏸ Đang chờ bạn trả lời câu hỏi bên dưới.";

/// Một câu hỏi và các đáp án có sẵn (đáp án có thể rỗng: người dùng gõ tự do)
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct QSpec {
    pub question: String,
    pub options: Vec<String>,
}

/// Câu hỏi từ tham số của tool: object có `questions` (mảng hoặc chuỗi JSON), hoặc chính là mảng câu hỏi.
/// Đáp án là chuỗi hoặc object có `label`. Câu không có nội dung bị bỏ qua.
pub fn specs_from_args(args: &Value) -> Vec<QSpec> {
    let raw = args
        .get("questions")
        .cloned()
        .unwrap_or_else(|| args.clone());
    let list = match raw {
        Value::String(text) => serde_json::from_str::<Value>(&text).unwrap_or(Value::Null),
        other => other,
    };
    let Some(items) = list.as_array() else {
        return Vec::new();
    };
    items
        .iter()
        .filter_map(|item| {
            let question = item.get("question")?.as_str()?.trim().to_string();
            if question.is_empty() {
                return None;
            }
            let options = item
                .get("options")
                .and_then(Value::as_array)
                .map(|opts| {
                    opts.iter()
                        .filter_map(|o| match o {
                            Value::String(s) => Some(s.trim().to_string()),
                            Value::Object(_) => o
                                .get("label")
                                .and_then(Value::as_str)
                                .map(|s| s.trim().to_string()),
                            _ => None,
                        })
                        .filter(|s| !s.is_empty())
                        .take(MAX_OPTIONS)
                        .collect()
                })
                .unwrap_or_default();
            Some(QSpec { question, options })
        })
        .collect()
}

/// Khi Claude hỏi (`AskUserQuestion` đang chờ đáp án): mở câu hỏi cho chat của conversation. Lượt còn chạy.
pub fn on_claude_asked(state: AppState, conversation_id: String, input: Value) {
    let specs = specs_from_args(&input);
    if specs.is_empty() {
        return;
    }
    tokio::task::spawn_blocking(move || open(&state, &conversation_id, specs, false));
}

/// Mở câu hỏi cho chat của conversation (chạy trong luồng blocking: dùng curl).
/// `ends_turn`: lượt đã kết thúc vì câu hỏi (agy), nên bỏ bản chờ và đánh dấu hết bận.
pub fn open(state: &AppState, conversation_id: &str, specs: Vec<QSpec>, ends_turn: bool) {
    if specs.is_empty() {
        return;
    }
    let Some(pending) = store::telegram_pending_by_conversation(conversation_id) else {
        // Không có bản chờ Telegram của conversation: câu hỏi chỉ hiện trên app. Ghi log để
        // phân biệt với lỗi gửi (lỗi gửi đã có log riêng bên dưới).
        tracing::warn!(
            "[TELEGRAM] câu hỏi của {conversation_id} không có bản chờ Telegram, không gửi lên Telegram"
        );
        return;
    };
    // Đóng tin stream của đoạn hiện tại, giữ nội dung đã stream
    let streamed_now = progress::stream_text_for(state, conversation_id);
    let (placeholder, last_text) = progress::take_segment(&pending.client_id)
        .unwrap_or((pending.placeholder_message_id, String::new()));
    let placeholder = if placeholder == 0 {
        pending.placeholder_message_id
    } else {
        placeholder
    };
    let body = if streamed_now.trim().is_empty() {
        last_text
    } else {
        streamed_now
    };
    let segment = progress::closed_segment_html(&body, WAITING_NOTE);
    if placeholder > 0 {
        if let Err(e) = reply::edit_message(&pending.chat_id, placeholder, &segment, None) {
            tracing::warn!("[TELEGRAM] không đóng được tin stream khi hỏi: {e}");
        }
    } else if let Err(e) = reply::send_message_id(&pending.chat_id, &segment, None) {
        tracing::warn!("[TELEGRAM] không gửi được tin stream khi hỏi: {e}");
    }

    // Tin câu hỏi mới kèm nút đáp án
    let source = if ends_turn { "agy" } else { "claude" };
    let specs_json = serde_json::to_string(&specs).unwrap_or_else(|_| "[]".to_string());
    let Some(id) = store::telegram_question_insert(
        &pending.chat_id,
        &pending.client_id,
        conversation_id,
        source,
        &specs_json,
        &pending.model,
        &pending.project_path,
    ) else {
        tracing::warn!("[TELEGRAM] không lưu được câu hỏi của conversation {conversation_id}");
        return;
    };
    let answers = vec![None; specs.len()];
    let (html, markup) = render_open(id, &specs, &answers);
    match reply::send_message_id(&pending.chat_id, &html, Some(&markup)) {
        Ok(message_id) => {
            store::telegram_question_set_message(id, message_id);
        }
        Err(e) => tracing::warn!("[TELEGRAM] không gửi được tin câu hỏi: {e}"),
    }

    if ends_turn {
        // Lượt agy đã kết thúc: hết bận, bỏ bản chờ (đáp án sẽ là lượt mới với bản chờ mới)
        end_turn(&pending.chat_id);
        store::telegram_pending_delete(&pending.client_id);
    }
}

/// Tin câu hỏi khi còn chờ đáp án: danh sách câu hỏi, đáp án đã chọn, và bàn phím nút
fn render_open(id: i64, specs: &[QSpec], answers: &[Option<String>]) -> (String, Value) {
    let mut lines = vec![b("❓ Cần bạn trả lời")];
    for (i, spec) in specs.iter().enumerate() {
        lines.push(format!("{}. {}", i + 1, b(&spec.question)));
        if let Some(answer) = &answers[i] {
            lines.push(format!("   ✅ {}", esc(answer)));
        }
    }
    let hint = if specs.iter().any(|s| s.options.is_empty()) {
        "Gõ câu trả lời, hoặc /huy để bỏ câu hỏi."
    } else {
        "Bấm đáp án bên dưới, hoặc gõ đúng nội dung đáp án. /huy để bỏ câu hỏi."
    };
    lines.push(esc(hint));
    let mut rows: Vec<Value> = Vec::new();
    for (i, spec) in specs.iter().enumerate() {
        for (j, option) in spec.options.iter().enumerate() {
            let chosen = answers[i].as_deref() == Some(option.as_str());
            let label = truncate(option, BUTTON_CHARS);
            let text = if chosen {
                format!("✓ {label}")
            } else {
                label
            };
            rows.push(json!([{ "text": text, "callback_data": format!("aq:{id}:{i}:{j}") }]));
        }
    }
    (lines.join("\n"), json!({ "inline_keyboard": rows }))
}

/// Tin câu hỏi sau khi đã trả lời đủ: không còn nút
fn render_answered(specs: &[QSpec], answers: &[Option<String>]) -> String {
    let mut lines = vec![b("✅ Đã trả lời")];
    for (i, spec) in specs.iter().enumerate() {
        let answer = answers[i].clone().unwrap_or_default();
        lines.push(format!(
            "{}. {} → {}",
            i + 1,
            b(&spec.question),
            esc(&answer)
        ));
    }
    lines.join("\n")
}

fn truncate(text: &str, max: usize) -> String {
    if text.chars().count() <= max {
        return text.to_string();
    }
    let head: String = text.chars().take(max.saturating_sub(1)).collect();
    format!("{head}…")
}

fn load_specs(json_text: &str) -> Vec<QSpec> {
    serde_json::from_str(json_text).unwrap_or_default()
}

fn load_answers(json_text: &str, count: usize) -> Vec<Option<String>> {
    let mut answers: Vec<Option<String>> = serde_json::from_str(json_text).unwrap_or_default();
    answers.resize(count, None);
    answers
}

fn all_answered(answers: &[Option<String>]) -> bool {
    answers
        .iter()
        .all(|a| a.as_deref().is_some_and(|s| !s.is_empty()))
}

/// Nội dung gửi lại cho AI, cùng định dạng mà app dùng: `Trả lời câu hỏi:` và một dòng cho mỗi câu
pub fn answer_text(specs: &[QSpec], answers: &[Option<String>]) -> String {
    let lines: Vec<String> = specs
        .iter()
        .zip(answers.iter())
        .map(|(spec, answer)| {
            format!(
                "- {}: {}",
                spec.question,
                answer.clone().unwrap_or_default()
            )
        })
        .collect();
    format!("Trả lời câu hỏi:\n{}", lines.join("\n"))
}

/// Đáp án từ tin nhắn gõ tay. Dòng `- <câu hỏi>: <đáp án>` được ưu tiên; một câu hỏi thì cả tin là đáp án.
/// Câu nào không có đáp án trong tin thì `None` (giữ đáp án cũ).
/// Đáp án từ tin văn bản, chỉ nhận khi khớp một lựa chọn (không phân biệt hoa thường).
/// Câu không có lựa chọn thì nhận nguyên văn.
pub fn answers_from_options(text: &str, specs: &[QSpec]) -> Vec<Option<String>> {
    answers_from_text(text, specs)
        .into_iter()
        .zip(specs.iter())
        .map(|(value, spec)| {
            let value = value?;
            if spec.options.is_empty() {
                return Some(value);
            }
            let wanted = value.to_lowercase();
            spec.options
                .iter()
                .find(|o| o.to_lowercase() == wanted)
                .cloned()
        })
        .collect()
}

pub fn answers_from_text(text: &str, specs: &[QSpec]) -> Vec<Option<String>> {
    let lines: Vec<&str> = text.lines().map(str::trim).collect();
    specs
        .iter()
        .map(|spec| {
            let prefix = format!("- {}: ", spec.question);
            let structured = lines
                .iter()
                .find_map(|l| l.strip_prefix(prefix.as_str()))
                .map(|a| a.trim().to_string())
                .filter(|a| !a.is_empty());
            structured.or_else(|| {
                let whole = text.trim();
                let plain = whole
                    .strip_prefix("Trả lời câu hỏi:")
                    .map(str::trim)
                    .unwrap_or(whole);
                let looks_structured = lines.iter().any(|l| l.starts_with("- "));
                (specs.len() == 1 && !looks_structured && !plain.is_empty())
                    .then(|| plain.to_string())
            })
        })
        .collect()
}

/// Nút bấm đáp án (`aq:<id>:<câu>:<đáp án>`)
pub async fn on_callback(state: &AppState, cb: &webhook::Callback) {
    let parts: Vec<&str> = cb.data.split(':').collect();
    let (Some(id), Some(qi), Some(oi)) = (
        parts.get(1).and_then(|v| v.parse::<i64>().ok()),
        parts.get(2).and_then(|v| v.parse::<usize>().ok()),
        parts.get(3).and_then(|v| v.parse::<usize>().ok()),
    ) else {
        answer(&cb.id, "");
        return;
    };
    let chat = cb.chat_id.clone();
    let question = blocking(move || store::telegram_question_by_id(id))
        .await
        .flatten();
    let user = blocking({
        let chat = chat.clone();
        move || store::telegram_user_get(&chat)
    })
    .await
    .flatten();
    let allowed = user.as_ref().is_some_and(|u| u.allowed);
    let Some(question) = question.filter(|q| q.chat_id == chat && q.status == "open") else {
        answer(&cb.id, "Câu hỏi này đã được trả lời hoặc đã đóng");
        return;
    };
    if !allowed {
        answer(&cb.id, "Bạn chưa được cho phép dùng bot");
        return;
    }
    let specs = load_specs(&question.specs_json);
    let mut answers = load_answers(&question.answers_json, specs.len());
    let Some(option) = specs.get(qi).and_then(|s| s.options.get(oi)).cloned() else {
        answer(&cb.id, "Đáp án không còn hợp lệ");
        return;
    };
    answers[qi] = Some(option);
    answer(&cb.id, "Đã chọn");
    if all_answered(&answers) {
        if let Some(user) = user {
            submit(state, &question, &specs, &answers, &user).await;
        }
    } else {
        save_and_render(&question, &specs, &answers).await;
    }
}

/// Tin nhắn gõ tay khi có câu hỏi đang mở của chat: thành đáp án. Trả `true` nếu đã xử lý như đáp án.
pub async fn on_text(state: &AppState, inc: &Incoming, user: &TelegramUserRow, text: &str) -> bool {
    if text.trim().is_empty() {
        return false;
    }
    let chat = inc.chat_id.clone();
    let Some(question) = blocking(move || store::telegram_question_open_for_chat(&chat))
        .await
        .flatten()
    else {
        return false;
    };
    let specs = load_specs(&question.specs_json);
    let mut answers = load_answers(&question.answers_json, specs.len());
    let given = answers_from_options(text, &specs);
    if given.iter().all(Option::is_none) {
        // Không khớp đáp án nào: tin này là lượt mới. Câu hỏi cũ đóng để không chặn chat
        close_question(state, &question, "Câu hỏi đã đóng vì bạn gửi tin khác.").await;
        return false;
    }
    for (slot, value) in answers.iter_mut().zip(given) {
        if value.is_some() {
            *slot = value;
        }
    }
    if all_answered(&answers) {
        submit(state, &question, &specs, &answers, user).await;
    } else {
        save_and_render(&question, &specs, &answers).await;
    }
    true
}

/// Đóng câu hỏi đang mở (không còn nhận đáp án) và báo lý do trên tin câu hỏi
async fn close_question(state: &AppState, question: &TelegramQuestion, reason: &str) {
    let id = question.id;
    let message_id = question.message_id;
    let chat = question.chat_id.clone();
    let html = format!("{}\n{}", b("❓ Câu hỏi đã đóng"), esc(reason));
    blocking(move || {
        store::telegram_question_set_status(id, "closed");
        if message_id > 0 {
            if let Err(e) = reply::edit_message(&chat, message_id, &html, None) {
                tracing::warn!("[TELEGRAM] không sửa được tin câu hỏi đã đóng: {e}");
            }
        }
    })
    .await;
    if question.source == "claude" {
        let cid = question.conversation_id.clone();
        crate::chat::cancel_claude_question(state, &cid, reason).await;
        // Chờ lượt dừng hẳn để tin tiếp theo chạy được như lượt mới (không bị báo "bận")
        for _ in 0..50 {
            let running = state
                .active_streams
                .lock()
                .ok()
                .and_then(|m| m.get(&cid).map(|s| s.is_running))
                .unwrap_or(false);
            if !running {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        }
    }
}

/// Lệnh /huy: bỏ câu hỏi đang mở của chat. `false` nếu không có câu hỏi nào.
pub async fn cancel_open(state: &AppState, chat_id: &str) -> bool {
    let chat = chat_id.to_string();
    let Some(question) = blocking(move || store::telegram_question_open_for_chat(&chat))
        .await
        .flatten()
    else {
        return false;
    };
    close_question(state, &question, "Đã bỏ câu hỏi theo yêu cầu.").await;
    say(chat_id, "Đã bỏ câu hỏi.").await;
    true
}

/// Lưu đápân hiện có và vẽ lại tin câu hỏi (còn câu chưa trả lời)
async fn save_and_render(question: &TelegramQuestion, specs: &[QSpec], answers: &[Option<String>]) {
    let answers_json = serde_json::to_string(answers).unwrap_or_else(|_| "[]".to_string());
    let id = question.id;
    let message_id = question.message_id;
    let chat = question.chat_id.clone();
    let (html, markup) = render_open(id, specs, answers);
    blocking(move || {
        store::telegram_question_set_answers(id, &answers_json);
        if message_id > 0 {
            if let Err(e) = reply::edit_message(&chat, message_id, &html, Some(&markup)) {
                tracing::warn!("[TELEGRAM] không sửa được tin câu hỏi: {e}");
            }
        }
    })
    .await;
}

/// Đủ đáp án: tin câu hỏi chuyển sang "đã trả lời", rồi gửi đáp án cho AI theo loại lượt
async fn submit(
    state: &AppState,
    question: &TelegramQuestion,
    specs: &[QSpec],
    answers: &[Option<String>],
    user: &TelegramUserRow,
) {
    let text = answer_text(specs, answers);
    let answered_html = render_answered(specs, answers);
    let answers_json = serde_json::to_string(answers).unwrap_or_else(|_| "[]".to_string());
    let (id, message_id, chat) = (question.id, question.message_id, question.chat_id.clone());
    blocking(move || {
        store::telegram_question_set_answers(id, &answers_json);
        store::telegram_question_set_status(id, "answered");
        if message_id > 0 {
            if let Err(e) = reply::edit_message(&chat, message_id, &answered_html, None) {
                tracing::warn!("[TELEGRAM] không sửa được tin câu hỏi đã trả lời: {e}");
            }
        }
    })
    .await;

    if question.source == "claude" {
        // Lượt còn chạy: đáp án vào tiến trình đang chờ; tin stream mới cho phần tiếp theo
        progress::start(state.clone(), question.client_id.clone());
        let model = if question.model.is_empty() {
            crate::zalobot::resolve_model(&load_config().model).unwrap_or_default()
        } else {
            question.model.clone()
        };
        let req = ChatSendRequest {
            prompt: text,
            project_path: question.project_path.clone(),
            conversation_id: question.conversation_id.clone(),
            agent_name: String::new(),
            model,
            images: Vec::new(),
            remote_project: None,
            client_message_id: None,
            pm_mode: false,
            agy_account_id: None,
        };
        let res = crate::chat::handoff::send_routed(state.clone(), req).await;
        if !res.ok {
            tracing::warn!("[TELEGRAM] gửi đáp án cho Claude thất bại: {}", res.error);
            say(
                &question.chat_id,
                &format!("Không gửi được đáp án: {}", res.error),
            )
            .await;
        }
        return;
    }

    // agy: lượt đã kết thúc; đáp án là lượt mới, tin stream của lượt đó là tin tiếp theo
    let chat_id = question.chat_id.clone();
    let busy = blocking({
        let chat_id = chat_id.clone();
        move || !super::try_begin_turn(&chat_id)
    })
    .await
    .unwrap_or(true);
    if busy {
        say(
            &chat_id,
            "⏳ Cuộc hội thoại đang xử lý tin trước. Vui lòng thử lại sau.",
        )
        .await;
        return;
    }
    webhook::launch_turn(
        state,
        &chat_id,
        &format!("q{}", question.id),
        user,
        text,
        None,
        None,
    )
    .await;
}

/// Chạy việc đồng bộ (curl, DB) trên luồng blocking
async fn blocking<T: Send + 'static>(f: impl FnOnce() -> T + Send + 'static) -> Option<T> {
    tokio::task::spawn_blocking(f).await.ok()
}

/// Gửi tin chữ thường vào chat (lỗi chỉ ghi log), không chặn luồng async
async fn say(chat_id: &str, text: &str) {
    let (chat, text) = (chat_id.to_string(), text.to_string());
    blocking(move || {
        if let Err(e) = reply::send_plain(&chat, &text) {
            tracing::warn!("[TELEGRAM] gửi tin vào chat {chat} thất bại: {e}");
        }
    })
    .await;
}

/// Trả lời nút bấm (tắt vòng quay), không chặn luồng async
fn answer(callback_id: &str, text: &str) {
    let id = callback_id.to_string();
    let text = text.to_string();
    tokio::task::spawn_blocking(move || reply::answer_callback(&id, &text));
}

#[cfg(test)]
mod tests {
    #[test]
    fn answers_from_options_accepts_only_listed_options() {
        let specs = vec![QSpec {
            question: "Chọn màu cho bản thử?".to_string(),
            options: vec!["Đỏ".to_string(), "Xanh".to_string()],
        }];
        assert_eq!(
            answers_from_options("xanh", &specs),
            vec![Some("Xanh".to_string())]
        );
        assert_eq!(
            answers_from_options("Dùng công cụ AskUserQuestion hỏi tôi một câu", &specs),
            vec![None]
        );
        let free = vec![QSpec {
            question: "Tên?".to_string(),
            options: vec![],
        }];
        assert_eq!(
            answers_from_options("An", &free),
            vec![Some("An".to_string())]
        );
    }

    use super::*;

    fn specs() -> Vec<QSpec> {
        vec![
            QSpec {
                question: "Màu nào?".into(),
                options: vec!["Đỏ".into(), "Xanh".into()],
            },
            QSpec {
                question: "Size?".into(),
                options: vec![],
            },
        ]
    }

    #[test]
    fn specs_read_claude_input_and_agy_json_string() {
        let claude = json!({"questions": [
            {"question": "Màu nào?", "options": [{"label": "Đỏ"}, "Xanh"]},
            {"question": "  ", "options": []}
        ]});
        let got = specs_from_args(&claude);
        assert_eq!(got.len(), 1);
        assert_eq!(got[0].options, vec!["Đỏ".to_string(), "Xanh".to_string()]);

        let agy = json!({"questions": "[{\"question\":\"Size?\",\"options\":[\"S\",\"M\"]}]"});
        assert_eq!(specs_from_args(&agy)[0].question, "Size?");
        assert!(specs_from_args(&json!({})).is_empty());
    }

    #[test]
    fn answer_text_matches_app_format() {
        let answers = vec![Some("Xanh".to_string()), Some("S".to_string())];
        assert_eq!(
            answer_text(&specs(), &answers),
            "Trả lời câu hỏi:\n- Màu nào?: Xanh\n- Size?: S"
        );
    }

    #[test]
    fn text_answers_structured_and_single_question() {
        // Một câu hỏi: cả tin là đáp án
        let one = vec![specs()[0].clone()];
        assert_eq!(answers_from_text("Đỏ", &one), vec![Some("Đỏ".to_string())]);
        // Nhiều câu hỏi: dòng có cấu trúc, câu thiếu thì None
        let got = answers_from_text("Trả lời câu hỏi:\n- Màu nào?: Xanh", &specs());
        assert_eq!(got, vec![Some("Xanh".to_string()), None]);
        // Nhiều câu hỏi mà gõ tự do không có cấu trúc: không đoán
        assert_eq!(answers_from_text("tùy", &specs()), vec![None, None]);
    }

    #[test]
    fn open_render_has_buttons_with_short_callbacks() {
        let answers = vec![Some("Xanh".to_string()), None];
        let (html, markup) = render_open(12, &specs(), &answers);
        assert!(html.contains("Màu nào?"));
        assert!(html.contains("✅ Xanh"));
        let rows = markup["inline_keyboard"].as_array().unwrap();
        // 2 đáp án của câu 1 (Xanh đang chọn có dấu ✓), câu 2 không có đáp án
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[1][0]["text"], "✓ Xanh");
        assert_eq!(rows[0][0]["callback_data"], "aq:12:0:0");
        for row in rows {
            assert!(row[0]["callback_data"].as_str().unwrap().len() <= 64);
        }
    }

    #[test]
    fn completion_needs_every_answer() {
        assert!(!all_answered(&[Some("Đỏ".to_string()), None]));
        assert!(all_answered(&[
            Some("Đỏ".to_string()),
            Some("S".to_string())
        ]));
        assert!(!all_answered(&[Some(String::new())]));
    }
}
