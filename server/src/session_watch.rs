//! Vòng theo dõi thay đổi session (mỗi 1,5 giây): phát delta theo room và tóm tắt sidebar.
//!
//! Toàn bộ phần đọc đĩa, quét DB và dựng session chạy trong `spawn_blocking`. Trước đây chạy trực tiếp trên
//! worker của tokio nên mỗi lần đổi làm đứng các request khác (chat gửi tin, API), xem AGENTS.md mục 5.2.

use std::collections::{HashMap, HashSet};
use std::time::Duration;

use crate::chat::AppState;
use crate::scanner;

/// Chu kỳ kiểm tra thay đổi
const TICK: Duration = Duration::from_millis(1500);

/// Trạng thái giữ qua các lần kiểm tra. Đưa vào và lấy ra khỏi `spawn_blocking`
struct WatchState {
    tracker: scanner::SessionChangeTracker,
    running: HashMap<String, bool>,
}

/// Chạy vòng lặp theo dõi cho đến khi tiến trình thoát
pub async fn run(state: AppState) {
    let mut ticker = tokio::time::interval(TICK);
    let mut ws = WatchState {
        tracker: scanner::init_session_change_tracker(),
        running: HashMap::new(),
    };
    loop {
        ticker.tick().await;
        let st = state.clone();
        let input = ws;
        let next = tokio::task::spawn_blocking(move || {
            let mut ws = input;
            poll_once(&st, &mut ws);
            ws
        })
        .await;
        ws = match next {
            Ok(ws) => ws,
            Err(e) => {
                // Lỗi panic trong lần kiểm tra: dựng lại trạng thái và thử tiếp ở lần sau
                tracing::warn!("Vòng theo dõi session lỗi, dựng lại trạng thái: {e}");
                WatchState {
                    tracker: scanner::init_session_change_tracker(),
                    running: HashMap::new(),
                }
            }
        };
    }
}

/// Một lần kiểm tra: chạy đồng bộ, gọi từ `spawn_blocking`
fn poll_once(state: &AppState, ws: &mut WatchState) {
    // Lượt đã nhận lại mà tiến trình đã kết thúc: đóng stream và làm mới session
    let mut recovered: HashMap<_, _> = state
        .active_streams
        .lock()
        .map(|streams| {
            streams
                .iter()
                .filter(|(_, s)| s.active_step_type == "recovered")
                .map(|(id, s)| (id.clone(), s.clone()))
                .collect()
        })
        .unwrap_or_default();
    let closed = crate::chat::recovery::reconcile_adopted_turns(state);
    for cid in &closed {
        if let Some(stream) = recovered.remove(cid) {
            state.finish_recovered_stream(stream);
        }
        // Lượt từ Zalo được nhận lại: gửi câu trả lời vào nhóm (không đi qua `finish_turn`)
        crate::zalobot::reply::on_recovered_turn_finished(cid);
        // Tương tự cho lượt Telegram (bản chờ nằm trong bảng riêng)
        crate::telegram::reply::on_recovered_turn_finished(cid);
        // Lượt nhận lại đã kết thúc (không đi qua `finish_turn`): gửi tin đang xếp hàng follow-up của nó
        crate::chat::queue::drain_follow_up(state, cid);
        crate::delegation::wake::kick(cid);
    }
    let changes = scanner::detect_changed_sessions(&mut ws.tracker);

    // Theo dõi chuyển trạng thái thay vì sao chép toàn bộ văn bản mỗi lần có token.
    let running: HashMap<_, _> = state
        .active_streams
        .lock()
        .map(|streams| {
            streams
                .iter()
                .map(|(id, s)| (id.clone(), s.is_running))
                .collect()
        })
        .unwrap_or_default();
    let mut changed = changes.changed_sessions;
    changed.extend(closed);
    changed.extend(
        running
            .iter()
            .filter(|(id, status)| ws.running.get(*id) != Some(*status))
            .map(|(id, _)| id.clone()),
    );
    changed.extend(
        ws.running
            .keys()
            .filter(|id| !running.contains_key(*id))
            .cloned(),
    );
    ws.running = running;
    let mut roots: HashSet<_> = changed
        .iter()
        .map(|id| crate::conversation_sync::root_id(id))
        .collect();
    for rid in &changes.removed_ids {
        let root = crate::conversation_sync::root_id(rid);
        if root != *rid {
            roots.insert(root);
            continue;
        }
        roots.remove(rid);
        crate::socket::remove_conversation(&state.io, rid);
    }
    for root in roots {
        state.publish_root(&root);
    }

    if changes.projects_changed {
        state.broadcast_projects_update();
    }
}
