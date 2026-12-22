//! Ghi quota Claude và Codex vào DB. Đường đọc (REST, socket, bot, retry) chỉ đọc DB, không gọi CLI hay RPC.
//!
//! Ghi xảy ra ở ba lúc (giống agy, xem `agy_account`):
//! - watcher nền (`tick`, mỗi nhịp 15 giây): khi đã qua chu kỳ `REFRESH_EVERY`;
//! - lúc user gửi lượt tới provider đó (`request` gọi khi lượt bắt đầu);
//! - lúc lượt của provider đó kết thúc, kể cả lỗi hoặc bị dừng (`request` gọi khi lượt kết thúc).
//!
//! Mỗi provider chạy trên luồng riêng (không chiếm worker của `infra::jobs`, vì fetch có thể chờ 30 giây),
//! cờ "đang chạy" chống chạy chồng. Chế độ cô lập (`MUOP_ISOLATED=1`) không chạm CLI hay RPC thật.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use crate::chat::provider::Provider;
use crate::chat::AppState;

/// Chu kỳ tối thiểu giữa hai lần ghi tự động (watcher). Lượt chat thì luôn ghi.
const REFRESH_EVERY: Duration = Duration::from_secs(300);

static CLAUDE_BUSY: AtomicBool = AtomicBool::new(false);
static CODEX_BUSY: AtomicBool = AtomicBool::new(false);
/// Lần thử lấy Codex gần nhất (thành công hay không), dùng cho chu kỳ của watcher
static CODEX_LAST_TRY: Mutex<Option<Instant>> = Mutex::new(None);

/// Lúc lượt của `provider` bắt đầu hoặc kết thúc: làm mới quota của đúng provider đó, không chờ.
/// Agy không ở đây: `agy_account::request_refresh` đã lo.
pub fn request(state: &AppState, provider: Provider) {
    if crate::infra::isolation::is_isolated() {
        return;
    }
    match provider {
        Provider::ClaudeCli => spawn_claude(state),
        Provider::Codex => spawn_codex(state),
        Provider::Agy => {}
    }
}

/// Nhịp của watcher nền (gọi mỗi 15 giây từ `main.rs`): chỉ kiểm tra và khởi chạy, không chờ kết quả.
pub fn tick(state: &AppState) {
    if crate::infra::isolation::is_isolated() {
        return;
    }
    // Làm nóng cache trạng thái đăng nhập Claude (spawn CLI ~0,3 giây, nên chạy trên worker, không trên runtime)
    crate::infra::jobs::submit("claude-auth-warm", || {
        crate::claude_auth::refresh_cli_auth_status_if_stale();
    });
    if crate::claude::code::usage_refresh_due() {
        spawn_claude(state);
    }
    if codex_due() {
        spawn_codex(state);
    }
}

fn codex_due() -> bool {
    match CODEX_LAST_TRY.lock() {
        Ok(last) => last.is_none_or(|t| t.elapsed() >= REFRESH_EVERY),
        Err(_) => false,
    }
}

fn spawn_claude(state: &AppState) {
    let st = state.clone();
    run_once(&CLAUDE_BUSY, "quota-claude", move || {
        crate::claude::code::refresh_usage_now();
        let _ = st.broadcast_quotas_update(false);
    });
}

fn spawn_codex(state: &AppState) {
    let st = state.clone();
    run_once(&CODEX_BUSY, "quota-codex", move || {
        if let Ok(mut last) = CODEX_LAST_TRY.lock() {
            *last = Some(Instant::now());
        }
        // Trạng thái đăng nhập trong bộ nhớ chỉ được làm mới khi có client hỏi, nên sau restart có thể còn "idle":
        // hỏi lại (account/read) trước, không đọc quota khi chưa đăng nhập.
        let logged_in = crate::codex_auth::run_sync(crate::codex_auth::status())
            .map(|ev| ev.logged_in)
            .unwrap_or(false);
        if !logged_in {
            return;
        }
        match crate::codex_auth::run_sync(crate::scanner::refresh_codex_quota()) {
            Ok(Ok(())) => {}
            Ok(Err(e)) | Err(e) => eprintln!("quota Codex: {e}"),
        }
        let _ = st.broadcast_quotas_update(false);
    });
}

/// Chạy `work` trên luồng riêng nếu chưa có lần chạy nào của cùng provider. Cờ được trả lại kể cả khi lỗi.
fn run_once(busy: &'static AtomicBool, name: &str, work: impl FnOnce() + Send + 'static) {
    if busy.swap(true, Ordering::SeqCst) {
        return;
    }
    let spawned = std::thread::Builder::new()
        .name(name.to_string())
        .spawn(move || {
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(work));
            busy.store(false, Ordering::SeqCst);
        });
    if spawned.is_err() {
        busy.store(false, Ordering::SeqCst);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;
    use std::sync::Arc;

    static TEST_BUSY: AtomicBool = AtomicBool::new(false);

    fn wait_until(cond: impl Fn() -> bool) -> bool {
        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline {
            if cond() {
                return true;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        cond()
    }

    /// Lần gọi khi provider đang chạy bị bỏ qua; khi xong, cờ được trả lại và lần sau chạy bình thường.
    #[test]
    fn run_once_skips_while_busy_and_releases_after() {
        let (tx, rx) = mpsc::channel::<()>();
        run_once(&TEST_BUSY, "test-busy-1", move || {
            let _ = rx.recv();
        });
        assert!(TEST_BUSY.load(Ordering::SeqCst));

        let skipped = Arc::new(AtomicBool::new(false));
        let flag = skipped.clone();
        run_once(&TEST_BUSY, "test-busy-2", move || {
            flag.store(true, Ordering::SeqCst);
        });

        tx.send(()).unwrap();
        assert!(wait_until(|| !TEST_BUSY.load(Ordering::SeqCst)));
        assert!(!skipped.load(Ordering::SeqCst), "lần chồng lên phải bị bỏ");

        let ran = Arc::new(AtomicBool::new(false));
        let flag = ran.clone();
        run_once(&TEST_BUSY, "test-busy-3", move || {
            flag.store(true, Ordering::SeqCst);
        });
        assert!(wait_until(|| ran.load(Ordering::SeqCst)));
    }
}
