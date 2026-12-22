//! Vòng theo dõi thay đổi session (mỗi 1,5 giây): phát `session:update`, `streams:update`, `projects:update`.
//!
//! Toàn bộ phần đọc đĩa, quét DB và dựng session chạy trong `spawn_blocking`. Trước đây chạy trực tiếp trên
//! worker của tokio nên mỗi lần đổi làm đứng các request khác (chat gửi tin, API), xem AGENTS.md mục 5.2.

use std::time::Duration;

use serde_json::json;

use crate::chat::AppState;
use crate::scanner;

/// Chu kỳ kiểm tra thay đổi
const TICK: Duration = Duration::from_millis(1500);

/// Trạng thái giữ qua các lần kiểm tra. Đưa vào và lấy ra khỏi `spawn_blocking`
struct WatchState {
    tracker: scanner::SessionChangeTracker,
    last_streams: Option<String>,
}

/// Chạy vòng lặp theo dõi cho đến khi tiến trình thoát
pub async fn run(state: AppState) {
    let mut ticker = tokio::time::interval(TICK);
    let mut ws = WatchState {
        tracker: scanner::init_session_change_tracker(),
        last_streams: None,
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
                    last_streams: None,
                }
            }
        };
    }
}

/// Một lần kiểm tra: chạy đồng bộ, gọi từ `spawn_blocking`
fn poll_once(state: &AppState, ws: &mut WatchState) {
    // Lượt đã nhận lại mà tiến trình đã kết thúc: đóng stream và làm mới session
    for cid in crate::chat::recovery::reconcile_adopted_turns(state) {
        // Lượt từ Zalo được nhận lại: gửi câu trả lời vào nhóm (không đi qua `finish_turn`)
        crate::zalobot::reply::on_recovered_turn_finished(&cid);
        // Tương tự cho lượt Telegram (bản chờ nằm trong bảng riêng)
        crate::telegram::reply::on_recovered_turn_finished(&cid);
        state.broadcast_session_update(&cid);
        // Lượt nhận lại đã kết thúc (không đi qua `finish_turn`): gửi tin đang xếp hàng follow-up của nó
        crate::chat::queue::drain_follow_up(state, &cid);
        crate::delegation::wake::kick(&cid);
    }
    let changes = scanner::detect_changed_sessions(&mut ws.tracker);

    for rid in &changes.removed_ids {
        if crate::delegation::is_delegated_child(rid) {
            continue;
        }
        if let Some(io) = state.io.of("/") {
            let _ = io.emit("session:removed", &json!({ "id": rid }));
        }
    }

    let streams_now = state
        .active_streams
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();
    let visible_streams: std::collections::HashMap<_, _> = streams_now
        .iter()
        .filter(|(id, _)| !crate::delegation::is_delegated_child(id))
        .map(|(k, v)| (k.clone(), v.clone()))
        .collect();
    if let Ok(serialized) = serde_json::to_string(&visible_streams) {
        if ws.last_streams.as_deref() != Some(serialized.as_str()) {
            ws.last_streams = Some(serialized);
            if let Some(io) = state.io.of("/") {
                let _ = io.emit(
                    "streams:update",
                    &json!({ "activeStreams": crate::chat::thread::root_streams(&visible_streams) }),
                );
            }
        }
    }

    if !changes.changed_sessions.is_empty() {
        let mut emitted = std::collections::HashSet::new();
        for sid in &changes.changed_sessions {
            let target =
                crate::delegation::root_for_delegated_child(sid).unwrap_or_else(|| sid.clone());
            if emitted.insert(target.clone()) {
                state.broadcast_session_update(&target);
            }
        }
    }

    if changes.projects_changed {
        state.broadcast_projects_update();
    }
}
