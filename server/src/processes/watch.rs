//! Đẩy danh sách tiến trình tới màn hình đang xem, thay cho việc app tự hỏi định kỳ.
//!
//! - Room `process-host:<hostId>`. Socket gọi `process:watch` để vào room, `process:unwatch` (hoặc ngắt kết nối) để rời.
//! - Khi có người xem, server chụp tiến trình mỗi vòng và phát `process:update`
//!   `{hostId, ok, error, snapshot}`. Mỗi máy chỉ có một vòng, dùng chung cho mọi người xem.
//! - Hết người xem thì vòng dừng. Việc kiểm tra "còn người xem" và "đánh dấu vòng đã dừng" làm trong cùng
//!   một khóa, nên không có lúc nào vừa có người xem mới mà vòng cũ đã kịp dừng mà không ai chạy tiếp.

use serde::Deserialize;
use serde_json::json;
use socketioxide::{extract::SocketRef, SocketIo};
use std::collections::{HashMap, HashSet};
use std::sync::{Mutex, MutexGuard, OnceLock};
use std::time::Duration;

/// Tiền tố room của một máy
pub const ROOM_PREFIX: &str = "process-host:";
/// Sự kiện gửi tới room mỗi lần chụp xong
pub const UPDATE_EVENT: &str = "process:update";
/// Nghỉ giữa hai lần chụp (lần chụp mất khoảng 1 giây để đo CPU)
const EVERY: Duration = Duration::from_secs(2);

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WatchRequest {
    #[serde(default)]
    pub host_id: i64,
}

#[derive(Default)]
struct Hub {
    /// máy → id socket đang xem
    subscribers: HashMap<i64, HashSet<String>>,
    /// máy đang có vòng chụp chạy
    running: HashSet<i64>,
    /// id socket → các máy socket đó đang xem
    joined: HashMap<String, HashSet<i64>>,
}

static HUB: OnceLock<Mutex<Hub>> = OnceLock::new();
static IO: OnceLock<SocketIo> = OnceLock::new();

fn hub() -> MutexGuard<'static, Hub> {
    HUB.get_or_init(|| Mutex::new(Hub::default()))
        .lock()
        .unwrap_or_else(|e| e.into_inner())
}

pub fn init(io: SocketIo) {
    let _ = IO.set(io);
}

pub fn room(host_id: i64) -> String {
    format!("{ROOM_PREFIX}{host_id}")
}

/// Ghi nhận socket xem máy. Trả về `true` nếu chưa có vòng chụp của máy (khi đó phải khởi động vòng).
fn subscribe(h: &mut Hub, host_id: i64, sid: &str) -> bool {
    h.joined.entry(sid.to_string()).or_default().insert(host_id);
    h.subscribers
        .entry(host_id)
        .or_default()
        .insert(sid.to_string());
    h.running.insert(host_id)
}

/// Bỏ một socket khỏi máy. Không còn người xem thì bỏ mục của máy (vòng sẽ tự dừng).
fn release(h: &mut Hub, host_id: i64, sid: &str) {
    if let Some(set) = h.joined.get_mut(sid) {
        set.remove(&host_id);
        if set.is_empty() {
            h.joined.remove(sid);
        }
    }
    let empty = match h.subscribers.get_mut(&host_id) {
        Some(set) => {
            set.remove(sid);
            set.is_empty()
        }
        None => false,
    };
    if empty {
        h.subscribers.remove(&host_id);
    }
}

/// Vòng chụp còn cần chạy: máy còn người xem. Nếu không còn thì đánh dấu vòng đã dừng (trong cùng khóa).
fn keep_running(host_id: i64) -> bool {
    let mut h = hub();
    let watched = h
        .subscribers
        .get(&host_id)
        .is_some_and(|set| !set.is_empty());
    if !watched {
        h.running.remove(&host_id);
    }
    watched
}

fn emit(host_id: i64, ok: bool, error: String, snapshot: impl serde::Serialize) {
    let Some(io) = IO.get() else {
        return;
    };
    let Some(ns) = io.of("/") else {
        return;
    };
    let payload = json!({
        "hostId": host_id,
        "ok": ok,
        "error": error,
        "snapshot": snapshot,
    });
    let _ = ns.to(room(host_id)).emit(UPDATE_EVENT, &payload);
}

fn spawn_loop(host_id: i64) {
    tokio::spawn(async move {
        while keep_running(host_id) {
            match crate::processes::snapshot(host_id).await {
                Ok(snap) => emit(host_id, true, String::new(), Some(snap)),
                Err(e) => emit(host_id, false, e, None::<()>),
            }
            tokio::time::sleep(EVERY).await;
        }
    });
}

/// `process:watch`: socket vào room của máy và bắt đầu chụp định kỳ nếu chưa có ai xem
pub fn watch(socket: &SocketRef, host_id: i64) {
    let _ = socket.join(room(host_id));
    let sid = socket.id.to_string();
    if subscribe(&mut hub(), host_id, &sid) {
        spawn_loop(host_id);
    }
}

/// `process:unwatch`: socket rời máy
pub fn unwatch(socket: &SocketRef, host_id: i64) {
    let _ = socket.leave(room(host_id));
    release(&mut hub(), host_id, &socket.id.to_string());
}

/// Socket ngắt kết nối: gỡ khỏi mọi máy đang xem
pub fn release_socket(sid: &str) {
    let mut h = hub();
    let hosts: Vec<i64> = h
        .joined
        .get(sid)
        .map(|set| set.iter().copied().collect())
        .unwrap_or_default();
    for host_id in hosts {
        release(&mut h, host_id, sid);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn first_viewer_starts_loop_and_last_one_out_drops_it() {
        let mut h = Hub::default();
        assert!(
            subscribe(&mut h, 3, "sock-a"),
            "người xem đầu tiên bắt đầu vòng"
        );
        assert!(
            !subscribe(&mut h, 3, "sock-b"),
            "vòng đang chạy thì không bắt đầu thêm"
        );
        release(&mut h, 3, "sock-a");
        assert!(h.subscribers.contains_key(&3), "còn một người xem");
        release(&mut h, 3, "sock-b");
        assert!(h.subscribers.is_empty());
        assert!(h.joined.is_empty());
    }

    #[test]
    fn disconnect_releases_only_that_socket_hosts() {
        let mut h = Hub::default();
        subscribe(&mut h, 1, "sock-1");
        subscribe(&mut h, 2, "sock-1");
        subscribe(&mut h, 2, "sock-2");
        let hosts: Vec<i64> = h.joined["sock-1"].iter().copied().collect();
        for host in hosts {
            release(&mut h, host, "sock-1");
        }
        assert!(!h.subscribers.contains_key(&1));
        assert!(h.subscribers.contains_key(&2), "máy 2 còn sock-2 xem");
    }

    #[test]
    fn room_name_is_prefixed_by_host_id() {
        assert_eq!(room(7), "process-host:7");
    }
}
