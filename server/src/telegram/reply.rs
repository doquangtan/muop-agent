//! Gửi kết quả lượt chat vào chat riêng Telegram bằng `sendMessage` (`parse_mode: HTML`).
//!
//! Mã tin nhắn của lượt từ webhook có dạng `telegram:<chat_id>:<message_id>`, và `chat_id` của chat riêng
//! chính là id người dùng. Lượt chờ tác vụ nền, lượt khôi phục sau restart và lượt bị dừng được xử lý như
//! `zalobot::reply` (cùng ý nghĩa, xem tài liệu ở đó).
//!
//! Khi lượt được nhận, tin "Đang xử lý…" được gửi trước (`send_placeholder`) và `progress` cập nhật nó theo
//! stream. Kết quả cuối SỬA tin đó thành phần đầu tiên (không kèm nút bấm); phần còn lại gửi tin mới.

use super::html::{self, b, esc, i};
use super::{api, end_turn, load_config, progress};
use crate::infra::store;
use serde_json::Value;

const PREFIX: &str = "telegram:";
/// Chừa chỗ cho tiêu đề và dòng cuối khi một trả lời phải tách nhiều tin (giới hạn 4096 ký tự)
pub const CHUNK_CHARS: usize = api::TEXT_MAX_CHARS - 200;
/// Nội dung tin tạm khi lượt đang chạy
pub const PLACEHOLDER_TEXT: &str = "⏳ Đang xử lý…";
/// Nội dung khi người dùng dừng lượt
const STOPPED_TEXT: &str = "⏹ Đã dừng lượt xử lý.";

/// Mã tin nhắn của lượt chat được gửi từ webhook Telegram
pub fn client_message_id(chat_id: &str, message_id: &str) -> String {
    format!("{PREFIX}{chat_id}:{message_id}")
}

/// Mã tin nhắn gốc: bỏ tiền tố `handoff:` mà lượt bàn giao thêm vào
pub fn base_client_id(client_id: &str) -> &str {
    client_id.strip_prefix("handoff:").unwrap_or(client_id)
}

/// Lấy `chat_id` từ mã tin nhắn; `None` nếu lượt không đến từ Telegram
pub fn chat_of_client_id(client_id: &str) -> Option<String> {
    let client_id = base_client_id(client_id);
    let rest = client_id.strip_prefix(PREFIX)?;
    let (chat, _message) = rest.split_once(':')?;
    (!chat.is_empty()).then(|| chat.to_string())
}

/// Gọi khi lượt kết thúc. `waiting` = lượt xong nhưng còn tác vụ nền: chưa gửi, giữ nhãn và bản chờ.
/// Lượt thật sự kết thúc: ghi conversation của người dùng, bỏ đánh dấu đang chạy, rồi gửi kết quả.
/// Lượt bị dừng sửa tin "Đang xử lý…" thành thông báo dừng; lượt lỗi gửi thông báo lỗi.
/// Chạy trên luồng blocking vì `curl` đồng bộ.
pub fn on_turn_finished(
    client_id: &str,
    conversation_id: &str,
    ok: bool,
    answer: &str,
    error: &str,
    stopped: bool,
    waiting: bool,
) {
    let Some(chat_id) = chat_of_client_id(client_id) else {
        return;
    };
    // Ghi conversation cùng luồng với việc dựng tin trả lời: nhãn nút menu lấy từ conversation này
    let conv = (!conversation_id.is_empty()).then(|| conversation_id.to_string());
    let save_conv = {
        let chat = chat_id.clone();
        move || {
            if let Some(cid) = &conv {
                store::telegram_user_set_conversation(&chat, cid);
            }
        }
    };
    if waiting {
        // Chat vẫn bận và bản chờ còn trong DB: chưa có kết quả cuối để gửi; tin tạm vẫn được cập nhật
        tokio::task::spawn_blocking(save_conv);
        return;
    }
    end_turn(&chat_id);
    let meta = super::take_turn_meta(client_id);
    let meta = meta.map(|m| (m.project, m.footer, m.model));
    let base = base_client_id(client_id).to_string();
    let (answer, error) = (answer.to_string(), error.to_string());
    tokio::task::spawn_blocking(move || {
        save_conv();
        // Dừng cập nhật trước: id tin tạm lấy từ tiến trình (đúng cả khi vừa gửi xong), không thì từ DB
        let db_placeholder = store::telegram_pending_get(&base)
            .map(|p| p.placeholder_message_id)
            .unwrap_or(0);
        let placeholder = progress::finish(&base).unwrap_or(db_placeholder);
        store::telegram_pending_delete(&base);
        if stopped {
            settle_stopped(&chat_id, placeholder);
            return;
        }
        send_turn_reply(&chat_id, placeholder, ok, answer, error, meta);
    });
}

/// Lượt Telegram được nhận lại sau khi server khởi động lại đã kết thúc (`reconcile_adopted_turns`).
/// Lấy nhãn và chat từ `telegram_pending_replies`, rồi lấy câu trả lời cuối từ conversation.
pub fn on_recovered_turn_finished(conversation_id: &str) {
    let Some(pending) = store::telegram_pending_take_by_conversation(conversation_id) else {
        return;
    };
    end_turn(&pending.chat_id);
    // Chat trỏ về root của chuỗi (conversation giao diện), không phải thành viên đang chạy
    let root = crate::chat::thread::root_of(conversation_id);
    store::telegram_user_set_conversation(&pending.chat_id, &root);
    let (ok, answer, error) = match crate::scanner::get_single_session_with_streams(
        conversation_id,
        &std::collections::HashMap::new(),
    ) {
        Some(s) if s.status == "interrupted" => (
            false,
            String::new(),
            "lượt bị gián đoạn khi server khởi động lại".to_string(),
        ),
        Some(s) => (
            true,
            crate::zalobot::reply::last_answer(&s.steps),
            String::new(),
        ),
        None => (
            false,
            String::new(),
            "không đọc được cuộc trò chuyện".to_string(),
        ),
    };
    let meta = Some((pending.project, pending.footer, pending.model));
    tokio::task::spawn_blocking(move || {
        send_turn_reply(
            &pending.chat_id,
            pending.placeholder_message_id,
            ok,
            answer,
            error,
            meta,
        );
    });
}

/// Tác vụ nền của conversation đã hết mà CLI không đánh thức model nữa (`finish_wait`), hoặc người dùng đã dừng.
/// Lượt Telegram đang chờ được gửi kết quả đang giữ, trừ khi bị dừng thì chỉ báo đã dừng.
pub fn on_background_settled(conversation_id: &str, stopped: bool, answer: &str, error: &str) {
    let Some(pending) = store::telegram_pending_take_by_conversation(conversation_id) else {
        return;
    };
    end_turn(&pending.chat_id);
    let (answer, error) = (answer.to_string(), error.to_string());
    let meta = Some((pending.project, pending.footer, pending.model));
    tokio::task::spawn_blocking(move || {
        let placeholder =
            progress::finish(&pending.client_id).unwrap_or(pending.placeholder_message_id);
        if stopped {
            settle_stopped(&pending.chat_id, placeholder);
            return;
        }
        let ok = error.trim().is_empty();
        send_turn_reply(&pending.chat_id, placeholder, ok, answer, error, meta);
    });
}

/// Dựng và gửi kết quả của một lượt (đồng bộ: chạy trên luồng blocking). Không kèm nút bấm.
fn send_turn_reply(
    chat_id: &str,
    placeholder: i64,
    ok: bool,
    answer: String,
    error: String,
    meta: Option<(String, String, String)>,
) {
    let body: Vec<String> = if ok {
        let units = html::render_markdown(answer.trim());
        if units.iter().all(String::is_empty) {
            vec![i("(Lượt xử lý không có nội dung trả lời.)")]
        } else {
            units
        }
    } else {
        vec![format!("⚠️ {}{}", b("Lượt xử lý lỗi: "), esc(error.trim()))]
    };
    let mut units: Vec<String> = Vec::new();
    if let Some((project, footer, model)) = &meta {
        units.push(b(&format!("📁 {project}")));
        units.extend(body);
        units.push(footer.clone());
        for line in crate::bot_quota::quota_lines(model) {
            units.push(i(&line));
        }
    } else {
        units.extend(body);
    }
    if let Err(e) = deliver(chat_id, placeholder, &units) {
        tracing::warn!("[TELEGRAM] gửi kết quả vào chat {chat_id} thất bại: {e}");
    }
}

/// Gửi kết quả cuối. Nếu có tin "Đang xử lý…" thì sửa nó thành phần đầu, các phần còn lại gửi tin mới.
/// Không có tin đó, hoặc sửa thất bại, thì gửi toàn bộ như tin mới.
fn deliver(chat_id: &str, placeholder: i64, units: &[String]) -> Result<(), String> {
    if placeholder > 0 {
        let messages = html::pack(units, CHUNK_CHARS);
        if let Some((first, rest)) = messages.split_first() {
            match edit_message(chat_id, placeholder, first, None) {
                Ok(()) => {
                    for message in rest {
                        send_html(chat_id, message)?;
                    }
                    return Ok(());
                }
                Err(e) => {
                    tracing::warn!("[TELEGRAM] không sửa được tin tạm, gửi tin mới: {e}");
                }
            }
        }
    }
    send_units(chat_id, units)
}

/// Lượt bị dừng: sửa tin tạm thành thông báo dừng (nếu có tin tạm)
fn settle_stopped(chat_id: &str, placeholder: i64) {
    if placeholder > 0 {
        if let Err(e) = edit_message(chat_id, placeholder, &i(STOPPED_TEXT), None) {
            tracing::warn!("[TELEGRAM] không sửa được tin tạm khi dừng: {e}");
        }
    }
}

/// Gửi tin tạm (nội dung HTML đã dựng sẵn) khi lượt được nhận. Trả về id tin để `progress` và kết quả cuối dùng lại.
pub fn send_placeholder(chat_id: &str, html_text: &str) -> Result<i64, String> {
    send_message_id(chat_id, html_text, None)
}

/// Gửi một tin HTML (có thể kèm bàn phím nút bấm) và trả về id tin đã gửi
pub fn send_message_id(
    chat_id: &str,
    html_text: &str,
    markup: Option<&Value>,
) -> Result<i64, String> {
    let cfg = load_config();
    if cfg.token.is_empty() {
        return Err("Chưa cấu hình BOT_TOKEN".to_string());
    }
    let resp = api::send_message_markup(&cfg.token, chat_id, html_text, markup)?;
    if let Some(err) = api::api_error(&resp) {
        return Err(err);
    }
    let id = resp
        .pointer("/result/message_id")
        .and_then(Value::as_i64)
        .ok_or_else(|| "Telegram không trả mã tin nhắn".to_string())?;
    store::telegram_user_set_latest_bot_message(chat_id, id);
    Ok(id)
}

/// Gửi một tin HTML đã đóng gói (không kèm nút bấm)
fn send_html(chat_id: &str, message: &str) -> Result<(), String> {
    send_message_id(chat_id, message, None).map(|_| ())
}

/// Gửi các đơn vị HTML vào chat, gộp thành tin không vượt giới hạn; mỗi đơn vị không bị cắt giữa chừng
pub fn send_units(chat_id: &str, units: &[String]) -> Result<(), String> {
    send_units_markup(chat_id, units, None)
}

/// Như `send_units`, bàn phím nút bấm (nếu có) gắn vào tin cuối cùng
pub fn send_units_markup(
    chat_id: &str,
    units: &[String],
    markup: Option<&serde_json::Value>,
) -> Result<(), String> {
    let cfg = load_config();
    if cfg.token.is_empty() {
        return Err("Chưa cấu hình BOT_TOKEN".to_string());
    }
    let messages = html::pack(units, CHUNK_CHARS);
    let last = messages.len().saturating_sub(1);
    for (idx, message) in messages.iter().enumerate() {
        let kb = if idx == last { markup } else { None };
        // Qua send_message_id để tin cuối được ghi nhận là tin bot mới nhất của chat
        send_message_id(chat_id, message, kb)?;
    }
    Ok(())
}

/// Sửa tin đã gửi tại chỗ (nội dung và nút). Lỗi "message is not modified" coi là thành công.
pub fn edit_message(
    chat_id: &str,
    message_id: i64,
    html_text: &str,
    markup: Option<&serde_json::Value>,
) -> Result<(), String> {
    let cfg = load_config();
    if cfg.token.is_empty() {
        return Err("Chưa cấu hình BOT_TOKEN".to_string());
    }
    let resp = api::edit_message_markup(&cfg.token, chat_id, message_id, html_text, markup)?;
    match api::api_error(&resp) {
        Some(e) if e.contains("not modified") => Ok(()),
        Some(e) => Err(e),
        None => Ok(()),
    }
}

/// Tắt vòng quay trên nút vừa bấm, kèm thông báo ngắn (có thể rỗng). Lỗi chỉ ghi log.
pub fn answer_callback(callback_id: &str, text: &str) {
    let cfg = load_config();
    if cfg.token.is_empty() {
        return;
    }
    if let Err(e) = api::answer_callback_query(&cfg.token, callback_id, text) {
        tracing::warn!("[TELEGRAM] answerCallbackQuery thất bại: {e}");
    }
}

/// Gửi một thông báo thuần văn bản (escape thành một đơn vị)
pub fn send_plain(chat_id: &str, text: &str) -> Result<(), String> {
    send_units(chat_id, &[esc(text)])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn client_id_round_trip_and_handoff_prefix() {
        let id = client_message_id("42", "7");
        assert_eq!(id, "telegram:42:7");
        assert_eq!(chat_of_client_id(&id).as_deref(), Some("42"));
        assert_eq!(
            chat_of_client_id("handoff:telegram:42:7").as_deref(),
            Some("42")
        );
        assert_eq!(chat_of_client_id("zalo:g:m"), None);
        assert_eq!(chat_of_client_id("telegram::7"), None);
    }

    #[test]
    fn base_client_id_strips_handoff_prefix_only() {
        assert_eq!(base_client_id("handoff:telegram:1:2"), "telegram:1:2");
        assert_eq!(base_client_id("telegram:1:2"), "telegram:1:2");
    }

    #[test]
    fn chunk_limit_is_below_telegram_maximum() {
        assert!(CHUNK_CHARS < api::TEXT_MAX_CHARS);
    }
}
