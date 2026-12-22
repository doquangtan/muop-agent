//! Nhật ký PM và đồng bộ các lượt chờ sự kiện của model điều phối.

use crate::chat::AppState;
use crate::infra::store;
use crate::models::PmEventDto;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::future::Future;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;
use tokio::sync::Notify;
use tokio::time::{self, Instant};

const BATCH_WINDOW: Duration = Duration::from_millis(300);

#[derive(Default)]
struct ParentWaiter {
    notify: Arc<Notify>,
    last_seen: Option<Instant>,
    consecutive_idle: u32,
}

fn waiters() -> &'static Mutex<HashMap<String, ParentWaiter>> {
    static WAITERS: OnceLock<Mutex<HashMap<String, ParentWaiter>>> = OnceLock::new();
    WAITERS.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Trả seq đã ghi, hoặc 0 nếu không ghi được sự kiện.
pub fn append(
    state: &AppState,
    parent: &str,
    plan_id: &str,
    kind: &str,
    task_id: &str,
    payload: Value,
) -> i64 {
    let Some(event) = persist(parent, plan_id, kind, task_id, payload) else {
        return 0;
    };
    let _ = state.io.emit(
        "pm:event",
        &json!({ "parentConversationId": parent, "event": event }),
    );
    event.seq
}

/// Dùng khi đối soát lần khởi động, trước khi server nhận kết nối socket.
pub(super) fn persist(
    parent: &str,
    plan_id: &str,
    kind: &str,
    task_id: &str,
    payload: Value,
) -> Option<PmEventDto> {
    let event = store::pm_event_append(parent, plan_id, kind, task_id, payload);
    if event.is_some() {
        if let Ok(map) = waiters().lock() {
            if let Some(waiter) = map.get(parent) {
                waiter.notify.notify_waiters();
            }
        }
    } else {
        tracing::error!(parent, plan_id, kind, task_id, "Không ghi được sự kiện PM");
    }
    event
}

pub async fn wait_batch(parent: &str, after_seq: i64, timeout: Duration) -> Vec<PmEventDto> {
    let notify = {
        let mut map = waiters().lock().unwrap_or_else(|err| err.into_inner());
        map.entry(parent.to_string()).or_default().notify.clone()
    };
    let parent = parent.to_string();
    wait_for_events(&notify, timeout, move || {
        let parent = parent.clone();
        async move {
            tokio::task::spawn_blocking(move || {
                store::pm_events_after(&parent, after_seq, usize::MAX)
            })
            .await
            .unwrap_or_default()
        }
    })
    .await
}

async fn wait_for_events<F>(
    notify: &Notify,
    timeout: Duration,
    mut read: impl FnMut() -> F,
) -> Vec<PmEventDto>
where
    F: Future<Output = Vec<PmEventDto>>,
{
    let deadline = Instant::now().checked_add(timeout);
    loop {
        // Đăng ký trước khi đọc SQLite để không lỡ thông báo giữa lúc đọc và chờ.
        let notified = notify.notified();
        let first = read().await;
        if !first.is_empty() {
            // Timeout áp dụng lúc chưa có sự kiện. Lô đã mở luôn gom đủ cửa sổ 300 ms.
            time::sleep(BATCH_WINDOW).await;
            let mut batch = read().await;
            // Giữ bản đã đọc nếu sự kiện bị dọn trong khi chờ (do waiter khác đã ack).
            if let Some(first_seq) = first.last().map(|event| event.seq) {
                batch.retain(|event| event.seq > first_seq);
            }
            return first.into_iter().chain(batch).collect();
        }
        match deadline {
            Some(deadline) => {
                if Instant::now() >= deadline || time::timeout_at(deadline, notified).await.is_err()
                {
                    return Vec::new();
                }
            }
            None => notified.await,
        }
    }
}

pub fn waiter_touch(parent: &str) {
    if let Ok(mut map) = waiters().lock() {
        map.entry(parent.to_string()).or_default().last_seen = Some(Instant::now());
    }
}

pub fn waiter_seen_within(parent: &str, since: Duration) -> bool {
    waiters()
        .lock()
        .ok()
        .and_then(|map| map.get(parent)?.last_seen)
        .is_some_and(|last_seen| last_seen.elapsed() <= since)
}

pub fn note_idle(parent: &str) -> u32 {
    let Ok(mut map) = waiters().lock() else {
        return 0;
    };
    let waiter = map.entry(parent.to_string()).or_default();
    waiter.consecutive_idle = waiter.consecutive_idle.saturating_add(1);
    waiter.consecutive_idle
}

pub fn reset_idle(parent: &str) {
    if let Ok(mut map) = waiters().lock() {
        if let Some(waiter) = map.get_mut(parent) {
            waiter.consecutive_idle = 0;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn event(seq: i64) -> PmEventDto {
        PmEventDto {
            seq,
            parent_conversation_id: "parent".to_string(),
            plan_id: "plan".to_string(),
            kind: "task_completed".to_string(),
            task_id: "task".to_string(),
            created_at: chrono::Utc::now().to_rfc3339(),
            payload: json!({}),
        }
    }

    #[tokio::test]
    async fn wait_groups_events_arriving_inside_the_300_ms_window() {
        let notify = Notify::new();
        let pending = Mutex::new(Vec::new());
        let start = Instant::now();
        let (batch, _) = tokio::join!(
            wait_for_events(&notify, Duration::from_millis(250), || {
                std::future::ready(pending.lock().unwrap().clone())
            }),
            async {
                pending.lock().unwrap().push(event(1));
                notify.notify_waiters();
                time::sleep(Duration::from_millis(150)).await;
                pending.lock().unwrap().push(event(2));
                notify.notify_waiters();
            }
        );
        assert!(start.elapsed() >= BATCH_WINDOW);
        assert_eq!(batch.iter().map(|e| e.seq).collect::<Vec<_>>(), [1, 2]);
    }

    #[tokio::test]
    async fn wait_returns_empty_at_timeout() {
        let notify = Notify::new();
        let timeout = Duration::from_millis(15);
        let start = Instant::now();
        let batch = wait_for_events(&notify, timeout, || std::future::ready(Vec::new())).await;
        assert!(batch.is_empty());
        assert!(start.elapsed() >= timeout);
    }

    #[test]
    fn waiter_presence_and_idle_count_are_scoped_to_parent() {
        let parent = "pm-events-test-waiter";
        let window = Duration::from_secs(1);
        assert!(!waiter_seen_within(parent, window));
        waiter_touch(parent);
        assert!(waiter_seen_within(parent, window));
        assert!(!waiter_seen_within("pm-events-other-waiter", window));
        assert_eq!(note_idle(parent), 1);
        assert_eq!(note_idle(parent), 2);
        reset_idle(parent);
        assert_eq!(note_idle(parent), 1);
    }
}
