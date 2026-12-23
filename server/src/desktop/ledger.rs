//! Sổ con trỏ chỉ giữ 200 lần gần nhất trong RAM, dùng đồng hồ đơn điệu.

use std::collections::VecDeque;
use std::sync::{LazyLock, Mutex, MutexGuard};
use std::time::{Duration, Instant};

const CAPACITY: usize = 200;
static LEDGER: LazyLock<Mutex<Ledger>> = LazyLock::new(Mutex::default);

#[derive(Clone, Debug)]
pub struct PointerEntry {
    pub at: Instant,
    pub reason: String,
    pub source: String,
}

#[derive(Default)]
struct Ledger {
    entries: VecDeque<PointerEntry>,
}

impl Ledger {
    fn record_at(&mut self, now: Instant, reason: &str, source: &str) {
        if self.entries.len() == CAPACITY {
            self.entries.pop_back();
        }
        self.entries.push_front(PointerEntry {
            at: now,
            reason: reason.to_owned(),
            source: source.to_owned(),
        });
    }

    fn count_at(&self, now: Instant, window: Duration) -> usize {
        self.entries
            .iter()
            .filter(|entry| {
                now.checked_duration_since(entry.at)
                    .is_some_and(|age| age <= window)
            })
            .count()
    }

    fn recent(&self, n: usize) -> Vec<PointerEntry> {
        self.entries.iter().take(n).cloned().collect()
    }
}

fn ledger() -> MutexGuard<'static, Ledger> {
    LEDGER.lock().unwrap_or_else(|err| err.into_inner())
}

pub fn record_pointer(reason: &str, source: &str) {
    ledger().record_at(Instant::now(), reason, source);
}

pub fn recent_count(window: Duration) -> usize {
    ledger().count_at(Instant::now(), window)
}

/// Mục mới nhất đứng đầu.
pub fn recent_entries(n: usize) -> Vec<PointerEntry> {
    ledger().recent(n)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn counts_only_entries_in_window_including_boundary() {
        let mut log = Ledger::default();
        let start = Instant::now();
        let window = Duration::from_secs(600);
        let end = start + window;
        log.record_at(start, "Không có hành động", "screen_click");
        log.record_at(end, "Không có thanh cuộn", "screen_scroll");
        assert_eq!(log.count_at(start, window), 1);
        assert_eq!(log.count_at(end, window), 2);
        assert_eq!(log.count_at(end + Duration::from_nanos(1), window), 1);
        assert_eq!(log.count_at(end + window * 2, window), 0);
    }

    #[test]
    fn evicts_oldest_and_returns_newest_first() {
        let mut log = Ledger::default();
        let now = Instant::now();
        for i in 0..=200 {
            log.record_at(now, &i.to_string(), "screen_move");
        }
        let all = log.recent(usize::MAX);
        assert_eq!(all.len(), 200);
        assert_eq!(all.last().unwrap().reason, "1");
        assert!(log.recent(0).is_empty());
        let pair = log.recent(2);
        assert_eq!(pair.len(), 2);
        assert_eq!(pair[0].reason, "200");
        assert_eq!(pair[1].reason, "199");
        assert_eq!(pair[1].source, "screen_move");
    }
}
