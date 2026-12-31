//! Những núm thời gian dành cho server PM chạy cô lập.

use std::{num::NonZeroU64, sync::OnceLock, time::Duration};

pub(crate) const EVENT_MAX_TIMEOUT_SECS: u64 = 25;
pub(super) const DEFAULT_WAKE_DEBOUNCE: Duration = Duration::from_secs(2);

fn knob_u64(
    name: &str,
    default: u64,
    min: u64,
    max: u64,
    env_lookup: impl Fn(&str) -> Option<String>,
) -> u64 {
    if env_lookup("MUOP_ISOLATED").as_deref() != Some("1") {
        return default;
    }
    env_lookup(name)
        .and_then(|value| value.parse().ok())
        .filter(|value| (min..=max).contains(value))
        .unwrap_or(default)
}

pub(crate) struct PmKnobs {
    decision_timeout_secs: Option<NonZeroU64>,
    pub(crate) idle_yield_polls: u32,
    pub(super) wake_debounce: Duration,
    pub(super) wake_retry: Duration,
    pub(super) waiter_grace: Duration,
    /// Chu kỳ đánh thức PM để kiểm tra task đang chạy (`health_check`).
    pub(super) health_interval: Duration,
    /// Task không có bước mới từ ngần này giây thì đánh dấu `stalled` trong `health_check`.
    pub(super) health_stall: Duration,
    pub(crate) event_max_timeout_secs: u64,
}

impl PmKnobs {
    pub(crate) fn read(env_lookup: impl Fn(&str) -> Option<String>) -> Self {
        let read = |name, default, min, max| knob_u64(name, default, min, max, &env_lookup);
        Self {
            decision_timeout_secs: NonZeroU64::new(read(
                "MUOP_PM_DECISION_TIMEOUT_SECS",
                0,
                1,
                3600,
            )),
            idle_yield_polls: read("MUOP_PM_IDLE_YIELD_POLLS", 12, 1, 100) as u32,
            wake_debounce: Duration::from_millis(read(
                "MUOP_PM_WAKE_DEBOUNCE_MS",
                DEFAULT_WAKE_DEBOUNCE.as_millis() as u64,
                0,
                10000,
            )),
            wake_retry: Duration::from_secs(read("MUOP_PM_WAKE_RETRY_SECS", 10, 1, 60)),
            waiter_grace: Duration::from_secs(read("MUOP_PM_WAITER_GRACE_SECS", 3, 0, 30)),
            health_interval: Duration::from_secs(read(
                "MUOP_PM_HEALTH_INTERVAL_SECS",
                600,
                1,
                3600,
            )),
            health_stall: Duration::from_secs(read("MUOP_PM_STALL_SECS", 600, 1, 86400)),
            event_max_timeout_secs: read(
                "MUOP_PM_EVENT_MAX_TIMEOUT_SECS",
                EVENT_MAX_TIMEOUT_SECS,
                1,
                EVENT_MAX_TIMEOUT_SECS,
            ),
        }
    }

    pub(super) fn decision_timeout_secs(&self, configured_mins: u32) -> i64 {
        self.decision_timeout_secs
            .map_or_else(|| i64::from(configured_mins) * 60, |secs| secs.get() as i64)
    }
}

pub(crate) fn get() -> &'static PmKnobs {
    static KNOBS: OnceLock<PmKnobs> = OnceLock::new();
    KNOBS.get_or_init(|| PmKnobs::read(|name| std::env::var(name).ok()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn knob_defaults_without_isolation_or_with_an_invalid_value() {
        let read = |isolated: Option<&str>, value: Option<&str>| {
            knob_u64("TEST_KNOB", 7, 1, 10, |name| match name {
                "MUOP_ISOLATED" => isolated.map(str::to_owned),
                "TEST_KNOB" => value.map(str::to_owned),
                _ => None,
            })
        };
        for isolated in [None, Some("0"), Some("true")] {
            assert_eq!(read(isolated, Some("2")), 7);
        }
        for value in [None, Some("0"), Some("11"), Some("-1"), Some("rác")] {
            assert_eq!(read(Some("1"), value), 7);
        }
        assert_eq!(read(Some("1"), Some("1")), 1);
        assert_eq!(read(Some("1"), Some("10")), 10);
    }

    #[test]
    fn all_knobs_preserve_defaults_without_isolation() {
        let knobs = PmKnobs::read(|name| (name != "MUOP_ISOLATED").then(|| "5".to_owned()));
        assert_eq!(knobs.decision_timeout_secs(15), 900);
        assert_eq!(knobs.decision_timeout_secs(240), 14400);
        assert_eq!(knobs.idle_yield_polls, 12);
        assert_eq!(knobs.wake_debounce, Duration::from_secs(2));
        assert_eq!(knobs.wake_retry, Duration::from_secs(10));
        assert_eq!(knobs.waiter_grace, Duration::from_secs(3));
        assert_eq!(knobs.event_max_timeout_secs, 25);
    }

    #[test]
    fn isolated_knobs_accept_inclusive_bounds_and_ignore_values_outside_them() {
        let read = |values: [&str; 6]| {
            PmKnobs::read(|name| {
                Some(
                    match name {
                        "MUOP_ISOLATED" => "1",
                        "MUOP_PM_DECISION_TIMEOUT_SECS" => values[0],
                        "MUOP_PM_IDLE_YIELD_POLLS" => values[1],
                        "MUOP_PM_WAKE_DEBOUNCE_MS" => values[2],
                        "MUOP_PM_WAKE_RETRY_SECS" => values[3],
                        "MUOP_PM_WAITER_GRACE_SECS" => values[4],
                        "MUOP_PM_EVENT_MAX_TIMEOUT_SECS" => values[5],
                        _ => return None,
                    }
                    .to_owned(),
                )
            })
        };
        let min = read(["1", "1", "0", "1", "0", "1"]);
        assert_eq!(min.decision_timeout_secs(15), 1);
        assert_eq!(min.idle_yield_polls, 1);
        assert_eq!(min.wake_debounce, Duration::ZERO);
        assert_eq!(min.wake_retry, Duration::from_secs(1));
        assert_eq!(min.waiter_grace, Duration::ZERO);
        assert_eq!(min.event_max_timeout_secs, 1);

        let max = read(["3600", "100", "10000", "60", "30", "25"]);
        assert_eq!(max.decision_timeout_secs(15), 3600);
        assert_eq!(max.idle_yield_polls, 100);
        assert_eq!(max.wake_debounce, Duration::from_secs(10));
        assert_eq!(max.wake_retry, Duration::from_secs(60));
        assert_eq!(max.waiter_grace, Duration::from_secs(30));
        assert_eq!(max.event_max_timeout_secs, 25);

        let invalid = read(["3601", "101", "10001", "61", "31", "26"]);
        assert_eq!(invalid.decision_timeout_secs(15), 900);
        assert_eq!(invalid.idle_yield_polls, 12);
        assert_eq!(invalid.wake_debounce, Duration::from_secs(2));
        assert_eq!(invalid.wake_retry, Duration::from_secs(10));
        assert_eq!(invalid.waiter_grace, Duration::from_secs(3));
        assert_eq!(invalid.event_max_timeout_secs, 25);
    }
}
