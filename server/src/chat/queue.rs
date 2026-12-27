//! Hai hàng đợi cho tin nhắn gửi khi lượt của cuộc hội thoại đang chạy.
//!
//! - `steer`: tin được chèn vào chính lượt đang chạy. Claude nhận qua stdin của tiến trình đang sống;
//!   agy nhận qua RPC `SendUserCascadeMessage` của hub. Không tạo lượt mới, nên không có tiến trình song song.
//! - `followUp`: tin được giữ trong bộ nhớ của server và gửi thành lượt mới khi lượt hiện tại kết thúc.
//!   Dùng khi provider không chèn được vào lượt đang chạy (agy đường ACP sẽ mở tiến trình thứ hai cho cùng
//!   cuộc hội thoại). Hàng này không lưu qua khởi động lại server.
//!
//! Không đảm bảo mỗi tin có câu trả lời riêng: khi tin được chèn, model có thể trả lời gộp trong lượt hiện tại.
//! Phản hồi `chat/send` có trường `delivery` để app báo cho người dùng biết tin đã đi theo hàng nào.

use crate::chat::AppState;
use crate::models::ChatSendRequest;
use std::collections::{HashMap, VecDeque};
use std::sync::{Mutex, OnceLock};

/// Tin đã chèn vào lượt đang chạy
pub(crate) const DELIVERY_STEER: &str = "steer";
/// Tin đã xếp hàng, gửi sau khi lượt hiện tại kết thúc
pub(crate) const DELIVERY_FOLLOW_UP: &str = "followUp";

type FollowUps = HashMap<String, VecDeque<ChatSendRequest>>;

fn follow_ups() -> &'static Mutex<FollowUps> {
    static QUEUE: OnceLock<Mutex<FollowUps>> = OnceLock::new();
    QUEUE.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Xếp một tin vào hàng follow-up của cuộc hội thoại. Trả về số tin đang chờ sau khi xếp.
pub(crate) fn push_follow_up(cid: &str, req: ChatSendRequest) -> usize {
    let Ok(mut map) = follow_ups().lock() else {
        return 0;
    };
    let queue = map.entry(cid.to_string()).or_default();
    queue.push_back(req);
    queue.len()
}

/// Lấy tin đầu tiên của hàng follow-up (FIFO)
fn pop_follow_up(cid: &str) -> Option<ChatSendRequest> {
    let mut map = follow_ups().lock().ok()?;
    let queue = map.get_mut(cid)?;
    let next = queue.pop_front();
    if queue.is_empty() {
        map.remove(cid);
    }
    next
}

/// Số tin đang chờ trong hàng follow-up của cuộc hội thoại
#[cfg(test)]
pub(crate) fn follow_up_count(cid: &str) -> usize {
    follow_ups()
        .lock()
        .map(|m| m.get(cid).map_or(0, VecDeque::len))
        .unwrap_or(0)
}

/// Gửi tin đầu tiên trong hàng follow-up khi lượt vừa kết thúc.
///
/// Gửi qua đúng đường gửi của người dùng nhưng KHÔNG đăng ký lại mã tin nhắn (`start_chat_turn_queued`): mã đã ở
/// trạng thái `accepted` từ lúc tin vào hàng, đăng ký lại sẽ bị coi là gửi trùng và tin không bao giờ chạy. Nếu lượt mới được bắt đầu, hoặc tin lại bị
/// xếp hàng vì lượt khác vẫn đang chạy (`ok`), dừng ở đó: lượt kế tiếp sẽ tự gọi lại hàm này khi kết thúc.
/// Nếu không gửi được (ví dụ project đã bị xóa), ghi log và thử tin kế tiếp.
pub(crate) fn drain_follow_up(state: &AppState, cid: &str) {
    if cid.trim().is_empty() {
        return;
    }
    let st = state.clone();
    let cid = cid.to_string();
    let job = async move {
        while let Some(req) = pop_follow_up(&cid) {
            let res = super::start::start_chat_turn_queued(st.clone(), req).await;
            if res.ok {
                st.broadcast_session_update(&res.conversation_id);
                break;
            }
            eprintln!(
                "[CHAT_QUEUE] conv='{cid}' không gửi được tin đang chờ: {}",
                res.error
            );
        }
    };
    match tokio::runtime::Handle::try_current() {
        Ok(handle) => {
            handle.spawn(job);
        }
        Err(_) => {
            std::thread::spawn(move || {
                if let Ok(rt) = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                {
                    rt.block_on(job);
                }
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn req(prompt: &str) -> ChatSendRequest {
        ChatSendRequest {
            prompt: prompt.to_string(),
            project_path: String::new(),
            conversation_id: String::new(),
            agent_name: String::new(),
            model: String::new(),
            images: Vec::new(),
            remote_project: None,
            client_message_id: None,
            pm_mode: false,
            agy_account_id: None,
        }
    }

    #[test]
    fn follow_ups_are_fifo_per_conversation() {
        let cid = "queue-test-fifo";
        assert_eq!(push_follow_up(cid, req("một")), 1);
        assert_eq!(push_follow_up(cid, req("hai")), 2);
        assert_eq!(push_follow_up("queue-test-other", req("khác")), 1);
        assert_eq!(pop_follow_up(cid).map(|r| r.prompt).as_deref(), Some("một"));
        assert_eq!(pop_follow_up(cid).map(|r| r.prompt).as_deref(), Some("hai"));
        assert!(pop_follow_up(cid).is_none());
        assert_eq!(follow_up_count("queue-test-other"), 1);
        pop_follow_up("queue-test-other");
    }
}
