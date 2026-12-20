//! Tin "Đang xử lý…" của lượt Telegram và cập nhật theo stream.
//!
//! Khi lượt được nhận, `start` chạy một tác vụ nền. Lần đầu nó gửi tin tạm NGAY (không chờ stream), để người
//! dùng thấy bot đã nhận. Nếu gửi lỗi (mạng chập chờn) thì thử lại sau `RETRY_INTERVAL` cho đến khi được.
//! Khi đã có tin tạm, cứ mỗi `PROGRESS_INTERVAL` nó sửa tin đó thành phần cuối của văn bản đang stream.
//! `finish` dừng việc này dưới cùng khóa với lần gửi/sửa đang chạy, nên không có lần ghi nào đến sau kết quả
//! cuối, và trả về id tin tạm để kết quả cuối sửa đúng tin đó.

use super::html::{self, i};
use super::reply;
use crate::chat::AppState;
use crate::infra::store;
use crate::models::ChatTurnStreamState;
use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
use std::time::Duration;

/// Khoảng cách giữa hai lần cập nhật tin tạm khi đã có tin
pub const PROGRESS_INTERVAL: Duration = Duration::from_secs(60);
/// Khoảng thử lại khi chưa gửi được tin tạm (lỗi mạng)
const RETRY_INTERVAL: Duration = Duration::from_secs(5);
/// Số ký tự cuối của văn bản stream đưa vào tin (tin Telegram tối đa 4096 ký tự)
const TAIL_CHARS: usize = 3000;

struct Entry {
    done: bool,
    task: Option<tokio::task::JoinHandle<()>>,
    /// Id tin tạm đã gửi (0 = chưa gửi được)
    placeholder: i64,
    /// Văn bản stream của lần cập nhật gần nhất (để đoạn đã đóng vẫn giữ được nội dung)
    last_text: String,
}

type Shared = Arc<Mutex<Entry>>;

fn registry() -> &'static Mutex<HashMap<String, Shared>> {
    static CELL: OnceLock<Mutex<HashMap<String, Shared>>> = OnceLock::new();
    CELL.get_or_init(Default::default)
}

/// Khóa không bao giờ "hỏng": một lần panic không được làm kẹt các lượt sau
fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

/// Bắt đầu tin tạm và cập nhật theo stream cho lượt `client_id`. Gọi trong runtime tokio.
pub fn start(state: AppState, client_id: String) {
    let entry: Shared = Arc::new(Mutex::new(Entry {
        done: false,
        task: None,
        placeholder: 0,
        last_text: String::new(),
    }));
    lock(registry()).insert(client_id.clone(), entry.clone());
    let shared = entry.clone();
    let task = tokio::spawn(async move {
        loop {
            let (st, cid, sh) = (state.clone(), client_id.clone(), shared.clone());
            let keep_going = tokio::task::spawn_blocking(move || tick(&st, &cid, &sh))
                .await
                .unwrap_or(false);
            if !keep_going {
                break;
            }
            let has_placeholder = lock(&shared).placeholder != 0;
            tokio::time::sleep(if has_placeholder {
                PROGRESS_INTERVAL
            } else {
                RETRY_INTERVAL
            })
            .await;
        }
    });
    lock(&entry).task = Some(task);
}

/// Một lần cập nhật (chạy trên luồng blocking). `false` khi không cần tiếp tục.
fn tick(state: &AppState, client_id: &str, entry: &Shared) -> bool {
    // Giữ khóa suốt lần gửi/sửa: `finish` chờ lần này xong, rồi mới lấy id tin tạm
    let mut guard = lock(entry);
    if guard.done {
        return false;
    }
    let Some(pending) = store::telegram_pending_get(client_id) else {
        return false;
    };
    let stream = current_stream(state, &pending.conversation_id);
    let text = stream
        .as_ref()
        .map(|s| s.streaming_text.clone())
        .unwrap_or_default();
    if !text.trim().is_empty() {
        guard.last_text = text.clone();
    }
    let html = progress_html(&text, &now_hhmm());
    if guard.placeholder == 0 {
        match reply::send_placeholder(&pending.chat_id, &html) {
            Ok(id) => {
                guard.placeholder = id;
                store::telegram_pending_set_placeholder(client_id, id);
            }
            Err(e) => {
                tracing::warn!("[TELEGRAM] chưa gửi được tin Đang xử lý, sẽ thử lại: {e}");
            }
        }
    } else if let Err(e) = reply::edit_message(&pending.chat_id, guard.placeholder, &html, None) {
        tracing::warn!("[TELEGRAM] cập nhật tin đang xử lý thất bại: {e}");
    }
    true
}

/// Lượt đang chạy của conversation (hoặc của các thành viên cùng chuỗi). `None` nếu không còn chạy.
fn current_stream(state: &AppState, conversation_id: &str) -> Option<ChatTurnStreamState> {
    if conversation_id.is_empty() {
        return None;
    }
    let streams = state.active_streams.lock().ok()?;
    std::iter::once(conversation_id.to_string())
        .chain(crate::chat::thread::chain_conversation_ids(conversation_id))
        .find_map(|id| streams.get(&id).filter(|s| s.is_running).cloned())
}

/// Dừng cập nhật của lượt và trả về id tin tạm đã gửi (`Some(0)` nếu chưa gửi được; `None` nếu lượt
/// không có tác vụ cập nhật). Chờ lần gửi/sửa đang chạy (nếu có) xong trước khi trả về.
/// Gọi trong luồng blocking (dùng khóa đồng bộ).
pub fn finish(client_id: &str) -> Option<i64> {
    take_segment(client_id).map(|(placeholder, _)| placeholder)
}

/// Như `finish`, và thêm văn bản stream gần nhất của đoạn (để tin đóng đoạn vẫn có nội dung)
pub fn take_segment(client_id: &str) -> Option<(i64, String)> {
    let entry = lock(registry()).remove(client_id)?;
    let (placeholder, last_text, task) = {
        let mut g = lock(&entry);
        g.done = true;
        (g.placeholder, g.last_text.clone(), g.task.take())
    };
    if let Some(task) = task {
        task.abort();
    }
    Some((placeholder, last_text))
}

/// Văn bản stream đang chạy của conversation (rỗng nếu không có)
pub fn stream_text_for(state: &AppState, conversation_id: &str) -> String {
    current_stream(state, conversation_id)
        .map(|s| s.streaming_text)
        .unwrap_or_default()
}

/// Tin đóng một đoạn stream (đang chờ đáp án, hoặc đã dừng): chỉ nội dung đã stream, không dòng trạng thái
pub fn closed_segment_html(streaming: &str, note: &str) -> String {
    let mut units: Vec<String> = Vec::new();
    let body = tail(streaming.trim(), TAIL_CHARS);
    if !body.is_empty() {
        units.extend(html::render_markdown(&body));
    }
    units.push(i(note));
    let messages = html::pack(&units, reply::CHUNK_CHARS);
    messages.last().cloned().unwrap_or_default()
}

/// Nội dung tin tạm: tiêu đề kèm giờ cập nhật, rồi phần cuối của văn bản đang stream (nếu có).
/// Trả về một tin HTML duy nhất, không vượt giới hạn Telegram.
pub fn progress_html(streaming: &str, time: &str) -> String {
    // Nội dung stream trước, dòng trạng thái luôn ở cuối tin
    let mut units: Vec<String> = Vec::new();
    let body = tail(streaming.trim(), TAIL_CHARS);
    if !body.is_empty() {
        units.extend(html::render_markdown(&body));
    }
    units.push(i(&format!("{} (cập nhật {time})", reply::PLACEHOLDER_TEXT)));
    let messages = html::pack(&units, reply::CHUNK_CHARS);
    // Văn bản dài có thể tách nhiều tin: chỉ hiện tin cuối (phần mới nhất)
    messages.last().cloned().unwrap_or_default()
}

/// Giữ `max` ký tự cuối, bắt đầu từ đầu một dòng để không cắt giữa dòng markdown
fn tail(text: &str, max: usize) -> String {
    let count = text.chars().count();
    if count <= max {
        return text.to_string();
    }
    let start: String = text.chars().skip(count - max).collect();
    match start.find('\n') {
        Some(pos) => start[pos + 1..].to_string(),
        None => start,
    }
}

fn now_hhmm() -> String {
    chrono::Local::now().format("%H:%M").to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tail_keeps_last_chars_from_a_line_start() {
        assert_eq!(tail("abc", 10), "abc");
        assert_eq!(tail("ab\ncdef", 4), "cdef");
        assert_eq!(tail("line1\nline2\nline3", 8), "line3");
    }

    #[test]
    fn progress_html_has_header_and_stream_body() {
        let html = progress_html("", "10:30");
        assert!(html.contains("Đang xử lý"));
        assert!(html.contains("10:30"));
        let html = progress_html("Xin chào **bạn**", "10:31");
        assert!(html.contains("Xin chào"));
        assert!(html.len() <= 4096);
        // Dòng trạng thái nằm SAU nội dung stream
        let at = html.find("Xin chào").unwrap();
        let status = html.find("Đang xử lý").unwrap();
        assert!(
            at < status,
            "nội dung phải đứng trước dòng trạng thái: {html}"
        );
    }

    #[test]
    fn progress_html_stays_within_limit_for_long_stream() {
        let long = "chữ ".repeat(5000);
        let html = progress_html(&long, "10:32");
        assert!(html.chars().count() <= reply::CHUNK_CHARS);
    }
}
