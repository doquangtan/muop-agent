//! Gửi kết quả lượt chat vào chat Zalo bằng `sendMessage` (`parse_mode: html`).
//!
//! Lượt chat từ webhook mang mã `zalo:<chat_id>:<message_id>` trong `client_message_id`. Khi lượt kết thúc
//! (không còn lượt tự gửi lại), `chat::finish` gọi `on_turn_finished`, nên mã này đi theo cả lượt thử lại.

use super::html::{self, b, esc, i, line};
use super::{bot_api, bot_api::TEXT_MAX_CHARS, commands, end_turn, load_config};
use crate::infra::store;

const PREFIX: &str = "zalo:";
/// Chừa chỗ cho thẻ và dòng cuối khi một trả lời phải tách nhiều tin
const CHUNK_CHARS: usize = TEXT_MAX_CHARS - 100;

/// Mã tin nhắn của lượt chat được gửi từ webhook Zalo
pub fn client_message_id(chat_id: &str, message_id: &str) -> String {
    format!("{PREFIX}{chat_id}:{message_id}")
}

/// Mã tin nhắn gốc của lượt Zalo: bỏ tiền tố `handoff:` mà lượt bàn giao (chat/handoff.rs) thêm vào
pub fn base_client_id(client_id: &str) -> &str {
    client_id.strip_prefix("handoff:").unwrap_or(client_id)
}

/// Lấy `chat_id` từ mã tin nhắn; `None` nếu lượt không đến từ Zalo
pub fn chat_of_client_id(client_id: &str) -> Option<String> {
    let client_id = base_client_id(client_id);
    let rest = client_id.strip_prefix(PREFIX)?;
    let (chat, _message) = rest.split_once(':')?;
    (!chat.is_empty()).then(|| chat.to_string())
}

/// Gọi khi lượt kết thúc. `waiting` = lượt xong nhưng còn tác vụ nền: chưa gửi gì, giữ nhãn và bản chờ để gửi
/// kết quả cuối khi tác vụ xong (lượt tự sinh của CLI, hoặc [`on_background_settled`]). Lượt thật sự kết thúc
/// (không còn tác vụ, không còn lượt tự gửi lại): ghi conversation của nhóm, bỏ đánh dấu đang chạy, rồi gửi kết
/// quả. Lượt bị dừng thì không gửi gì; lượt lỗi gửi thông báo lỗi. Chạy trên luồng blocking vì `curl` đồng bộ.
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
    if !conversation_id.is_empty() {
        let (chat, cid) = (chat_id.clone(), conversation_id.to_string());
        tokio::task::spawn_blocking(move || {
            store::zalo_group_set_conversation(&chat, &cid);
        });
    }
    if waiting {
        // Nhóm vẫn bận (không gọi end_turn) và bản chờ còn trong DB: chưa có kết quả cuối để gửi
        return;
    }
    store::zalo_pending_delete(base_client_id(client_id));
    end_turn(&chat_id);
    let meta = super::take_turn_meta(client_id);
    if stopped {
        return;
    }
    let meta = meta.map(|m| (m.project, m.footer, m.model));
    let (answer, error) = (answer.to_string(), error.to_string());
    tokio::task::spawn_blocking(move || {
        send_turn_reply(&chat_id, ok, answer, error, meta);
    });
}

/// Lượt Zalo được nhận lại sau khi server khởi động lại đã kết thúc (`reconcile_adopted_turns`).
/// Không còn `client_message_id` trong bộ nhớ nên lấy nhãn và nhóm từ `zalo_pending_replies`, rồi lấy câu
/// trả lời cuối từ conversation. Chạy trên luồng blocking.
pub fn on_recovered_turn_finished(conversation_id: &str) {
    let Some(pending) = store::zalo_pending_take_by_conversation(conversation_id) else {
        return;
    };
    end_turn(&pending.chat_id);
    // Nhóm trỏ về root của chuỗi (conversation giao diện), không phải thành viên đang chạy
    let root = crate::chat::thread::root_of(conversation_id);
    store::zalo_group_set_conversation(&pending.chat_id, &root);
    let (ok, answer, error) = match crate::scanner::get_single_session_with_streams(
        conversation_id,
        &std::collections::HashMap::new(),
    ) {
        Some(s) if s.status == "interrupted" => (
            false,
            String::new(),
            "lượt bị gián đoạn khi server khởi động lại".to_string(),
        ),
        Some(s) => (true, last_answer(&s.steps), String::new()),
        None => (
            false,
            String::new(),
            "không đọc được cuộc trò chuyện".to_string(),
        ),
    };
    send_turn_reply(
        &pending.chat_id,
        ok,
        answer,
        error,
        Some((pending.project, pending.footer, pending.model)),
    );
}

/// Tác vụ nền của cuộc hội thoại đã hết mà CLI không đánh thức model nữa (`finish_wait`), hoặc người dùng đã
/// dừng. Lượt Zalo đang chờ được gửi kết quả đang giữ (`answer`/`error`), trừ khi bị dừng thì chỉ mở khóa nhóm.
/// Chạy trên luồng blocking vì `curl` đồng bộ.
pub fn on_background_settled(conversation_id: &str, stopped: bool, answer: &str, error: &str) {
    let Some(pending) = store::zalo_pending_take_by_conversation(conversation_id) else {
        return;
    };
    end_turn(&pending.chat_id);
    if stopped {
        return;
    }
    let ok = error.trim().is_empty();
    let (answer, error) = (answer.to_string(), error.to_string());
    let meta = Some((pending.project, pending.footer, pending.model));
    let chat_id = pending.chat_id;
    tokio::task::spawn_blocking(move || {
        send_turn_reply(&chat_id, ok, answer, error, meta);
    });
}

/// Câu trả lời cuối của lượt: các bước của trợ lý sau tin người dùng gần nhất, có nội dung, nối lại
pub(crate) fn last_answer(steps: &[crate::models::AgentStep]) -> String {
    let start = steps
        .iter()
        .rposition(|s| s.source.starts_with("USER") || s.step_type.starts_with("USER"))
        .map(|i| i + 1)
        .unwrap_or(0);
    steps[start..]
        .iter()
        .filter(|s| s.source.starts_with("MODEL") && !s.content.trim().is_empty())
        .map(|s| s.content.trim())
        .collect::<Vec<_>>()
        .join("\n\n")
}

/// Dựng và gửi tin trả lời của một lượt (đồng bộ: chạy trên luồng blocking)
fn send_turn_reply(
    chat_id: &str,
    ok: bool,
    answer: String,
    error: String,
    meta: Option<(String, String, String)>,
) {
    let body = if ok {
        let lines = html::render_markdown(answer.trim());
        if lines.is_empty() {
            line(&i("(Lượt xử lý không có nội dung trả lời.)"))
        } else {
            lines.join("\n")
        }
    } else {
        line(&format!(
            "⚠️ {}{}",
            b("Lượt xử lý lỗi: "),
            esc(error.trim())
        ))
    };
    // Định dạng: [Tên Project] / nội dung / @Tên model - Mức suy nghĩ
    let text = match meta {
        Some((project, footer, model)) => {
            // Dòng quota nằm dưới @model (cùng khối nhãn)
            // Mỗi cửa sổ quota một dòng (mỗi dòng là một <div>, Zalo không có <br>)
            let footer = crate::bot_quota::quota_lines(&model)
                .iter()
                .fold(footer, |acc, line| {
                    format!("{acc}{}", html::line(&html::i(line)))
                });
            commands::format_reply(&project, &body, &footer)
        }
        None => body,
    };
    if let Err(e) = send_html(chat_id, &text) {
        tracing::warn!("[ZALO_BOT] gửi kết quả vào nhóm {chat_id} thất bại: {e}");
    }
}

/// Hiện trạng thái "bot đang nhập" trong nhóm (`sendChatAction`). Lỗi chỉ ghi log, không ảnh hưởng lượt chat.
pub fn send_typing(chat_id: &str) -> Result<(), String> {
    let cfg = load_config();
    if cfg.token.is_empty() {
        return Err("Chưa cấu hình BOT_TOKEN".to_string());
    }
    let resp = bot_api::send_chat_action(&cfg.token, chat_id, "typing")?;
    match bot_api::api_error(&resp) {
        Some(err) => Err(err),
        None => Ok(()),
    }
}

/// Gửi nội dung HTML (các dòng đã dựng, ngăn bằng `\n`) vào chat, tách thành nhiều tin nếu quá dài
pub fn send_html(chat_id: &str, html_lines: &str) -> Result<(), String> {
    let cfg = load_config();
    if cfg.token.is_empty() {
        return Err("Chưa cấu hình BOT_TOKEN".to_string());
    }
    for chunk in pack_lines(html_lines, CHUNK_CHARS) {
        let resp = bot_api::send_html(&cfg.token, chat_id, &compact_html(&chunk))?;
        if let Some(err) = bot_api::api_error(&resp) {
            return Err(err);
        }
    }
    Ok(())
}

/// Gửi một thông báo thuần văn bản (được escape thành một dòng HTML)
pub fn send_plain(chat_id: &str, text: &str) -> Result<(), String> {
    send_html(chat_id, &html::notice(text))
}

/// Bỏ ký tự xuống dòng nằm giữa hai thẻ (`</div>\n<div>`). Zalo hiển thị ký tự này thành một khoảng
/// trống thêm giữa các dòng; mỗi dòng đã là khối `<div>` nên không cần nó để xuống dòng.
pub fn compact_html(chunk: &str) -> String {
    chunk.replace(">\n<", "><")
}

/// Gộp các dòng HTML thành tin không vượt `max` ký tự. Mỗi dòng là một `<div>` tự đóng nên tách giữa
/// hai dòng không làm hỏng thẻ. Một dòng đơn dài hơn `max` vẫn nằm trọn trong một tin.
pub fn pack_lines(text: &str, max: usize) -> Vec<String> {
    let mut chunks: Vec<String> = Vec::new();
    let mut current = String::new();
    let mut current_len = 0usize;
    for l in text.split('\n') {
        let len = l.chars().count();
        let sep = usize::from(!current.is_empty());
        if !current.is_empty() && current_len + sep + len > max {
            chunks.push(std::mem::take(&mut current));
            current_len = 0;
        }
        if !current.is_empty() {
            current.push('\n');
            current_len += 1;
        }
        current.push_str(l);
        current_len += len;
    }
    if !current.is_empty() {
        chunks.push(current);
    }
    chunks
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base_client_id_strips_handoff_prefix_only() {
        assert_eq!(base_client_id("handoff:zalo:c:m"), "zalo:c:m");
        assert_eq!(base_client_id("zalo:c:m"), "zalo:c:m");
    }

    #[test]
    fn last_answer_joins_model_steps_after_last_user_message() {
        use crate::models::AgentStep;
        let step = |source: &str, step_type: &str, content: &str| AgentStep {
            source: source.into(),
            step_type: step_type.into(),
            content: content.into(),
            ..Default::default()
        };
        let steps = vec![
            step("MODEL", "PLANNER_RESPONSE", "câu cũ"),
            step("USER_EXPLICIT", "USER_INPUT", "câu hỏi"),
            step("MODEL", "TOOL", ""),
            step("MODEL", "PLANNER_RESPONSE", "phần một"),
            step("SYSTEM", "SYSTEM_MESSAGE", "thông báo hệ thống"),
            step("MODEL", "PLANNER_RESPONSE", "phần hai"),
        ];
        assert_eq!(last_answer(&steps), "phần một\n\nphần hai");
        assert_eq!(last_answer(&[]), "");
    }

    #[test]
    fn compact_drops_newlines_between_tags_only() {
        assert_eq!(
            compact_html("<div>a</div>\n<div>b</div>"),
            "<div>a</div><div>b</div>"
        );
        assert_eq!(compact_html("<div>a\nb</div>"), "<div>a\nb</div>");
    }

    #[test]
    fn client_id_round_trip() {
        let id = client_message_id("6ede9afa", "2d758cb5e222177a4e35");
        assert_eq!(chat_of_client_id(&id).as_deref(), Some("6ede9afa"));
        assert_eq!(chat_of_client_id("app-message-1"), None);
        assert_eq!(chat_of_client_id("zalo::m1"), None);
        assert_eq!(
            chat_of_client_id("handoff:zalo:6ede9afa:2d758cb5e222177a4e35").as_deref(),
            Some("6ede9afa")
        );
    }

    #[test]
    fn packs_lines_within_limit_without_splitting_lines() {
        let lines: Vec<String> = (0..50).map(|n| format!("<div>dòng {n}</div>")).collect();
        let text = lines.join("\n");
        let chunks = pack_lines(&text, 200);
        assert!(chunks.len() > 1);
        assert!(chunks.iter().all(|c| c.chars().count() <= 200));
        // Không dòng nào bị cắt đôi: mỗi tin đều kết thúc bằng </div>
        assert!(chunks.iter().all(|c| c.ends_with("</div>")));
        assert_eq!(chunks.join("\n"), text);
    }

    #[test]
    fn short_text_is_one_chunk() {
        assert_eq!(
            pack_lines("<div>xin chào</div>", 2000),
            vec!["<div>xin chào</div>".to_string()]
        );
        assert!(pack_lines("", 2000).is_empty());
    }
}
