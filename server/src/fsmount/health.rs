//! Trạng thái liên lạc với máy gửi. Module này không phụ thuộc FUSE nên biên dịch trên mọi nền tảng.

use std::sync::{Mutex, MutexGuard};
use std::time::{Duration, Instant};

use reqwest::blocking::Client;

/// Sau một lỗi kết nối, các thao tác trong khoảng này bị từ chối ngay, không gọi mạng lại
pub const BREAKER_OPEN: Duration = Duration::from_secs(5);

/// Trạng thái liên lạc với máy gửi. Dùng chung giữa mount (ghi nhận lỗi) và watchdog (kiểm tra,
/// gỡ mount bị bỏ quên). Sau lỗi kết nối thì `is_down` đúng trong `BREAKER_OPEN`: các thao tác sau
/// đó lỗi ngay, không chờ timeout từng cái một.
#[derive(Default)]
pub struct Health {
    state: Mutex<HealthState>,
}

#[derive(Default)]
struct HealthState {
    /// Mốc của lỗi đầu tiên trong chuỗi lỗi hiện tại (None khi đang khỏe)
    failing_since: Option<Instant>,
    /// Trước mốc này các thao tác bị từ chối ngay
    down_until: Option<Instant>,
}

impl Health {
    fn lock(&self) -> MutexGuard<'_, HealthState> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Đang trong thời gian ngắt kết nối: không gọi mạng
    pub fn is_down(&self, now: Instant) -> bool {
        self.lock().down_until.is_some_and(|t| now < t)
    }

    /// Đang có chuỗi lỗi chưa được xác nhận là đã hết
    pub fn is_failing(&self) -> bool {
        self.lock().failing_since.is_some()
    }

    /// Thời gian liên tục không liên lạc được (0 khi đang khỏe)
    pub fn down_for(&self, now: Instant) -> Duration {
        self.lock()
            .failing_since
            .map_or(Duration::ZERO, |t| now.saturating_duration_since(t))
    }

    pub fn mark_failed(&self, now: Instant) {
        let mut s = self.lock();
        s.failing_since.get_or_insert(now);
        s.down_until = Some(now + BREAKER_OPEN);
    }

    pub fn mark_ok(&self) {
        let mut s = self.lock();
        s.failing_since = None;
        s.down_until = None;
    }
}

/// Kiểm tra máy gửi còn trả lời không (`GET /api/ping`, tối đa 2 giây). Không dùng cho thao tác file.
pub fn probe_origin(origin: &str) -> bool {
    Client::builder()
        .timeout(Duration::from_secs(2))
        .connect_timeout(Duration::from_secs(2))
        .build()
        .ok()
        .and_then(|c| {
            c.get(format!("{}/api/ping", origin.trim_end_matches('/')))
                .send()
                .ok()
        })
        .is_some_and(|r| r.status().is_success())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn health_breaker_opens_after_failure_and_closes_on_success() {
        let h = Health::default();
        let t0 = Instant::now();
        assert!(!h.is_down(t0));
        h.mark_failed(t0);
        assert!(h.is_down(t0));
        assert!(h.is_failing());
        // Hết thời gian ngắt vẫn coi là đang lỗi cho tới khi có một thao tác thành công
        assert!(!h.is_down(t0 + BREAKER_OPEN + Duration::from_millis(1)));
        assert!(h.is_failing());
        assert_eq!(
            h.down_for(t0 + Duration::from_secs(7)),
            Duration::from_secs(7)
        );
        h.mark_ok();
        assert!(!h.is_failing());
        assert_eq!(h.down_for(t0 + Duration::from_secs(9)), Duration::ZERO);
    }
}
