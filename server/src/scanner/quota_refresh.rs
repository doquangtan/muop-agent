//! Watcher làm mới quota và trạng thái tài khoản của Claude, Codex và agy. Đường đọc (REST, socket, bot, retry)
//! chỉ đọc DB, không gọi CLI hay RPC.
//!
//! Hai nhóm chu kỳ (`tick` chạy mỗi `TICK_EVERY`, chỉ kiểm tra đến hạn rồi khởi chạy job):
//! - `ACCOUNT_REFRESH_EVERY` (30 giây): kiểm tra trạng thái tài khoản, KHÔNG lấy limit qua API.
//!   Claude: `claude auth status`; Codex: `account/read`; agy: kiểm tra đăng nhập qua ACP (`agy_auth::watch_status`).
//! - `LIMIT_REFRESH_EVERY` (60 giây): lấy limit qua API bằng token. Claude: usage (`get_usage`);
//!   Codex: `account/rateLimits/read`; agy: quota qua hub (`agy_account::refresh`, do `agy_account::watch`).
//!
//! Ngoài chu kỳ, lượt chat cũng làm mới ngay limit của đúng provider khi bắt đầu và khi kết thúc (`request`).
//!
//! Mỗi job chạy trên luồng riêng (không chiếm worker của `infra::jobs`, vì fetch có thể chờ 30 giây),
//! cờ "đang chạy" chống chạy chồng. Chế độ cô lập (`MUOP_ISOLATED=1`) không chạm CLI hay RPC thật.

use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use crate::agy_account::AccountKey;
use crate::chat::provider::Provider;
use crate::chat::AppState;
use crate::cli_sandbox::CliKind;

/// Chu kỳ kiểm tra của `tick` (các chu kỳ 30 và 60 giây có sai số tối đa bằng nhịp này)
pub const TICK_EVERY: Duration = Duration::from_secs(5);
/// Nhóm không lấy limit qua API: kiểm tra trạng thái tài khoản
pub const ACCOUNT_REFRESH_EVERY: Duration = Duration::from_secs(30);
/// Nhóm lấy limit qua API bằng token (usage Claude, rateLimits Codex, quota agy qua hub)
pub const LIMIT_REFRESH_EVERY: Duration = Duration::from_secs(60);

static CLAUDE_BUSY: AtomicBool = AtomicBool::new(false);
static CODEX_LIMIT_BUSY: AtomicBool = AtomicBool::new(false);
static CODEX_ACCOUNT_BUSY: AtomicBool = AtomicBool::new(false);
/// Lần lấy limit Codex gần nhất (thành công hay không)
static CODEX_LIMIT_LAST: Mutex<Option<Instant>> = Mutex::new(None);
/// Lần kiểm tra tài khoản Codex gần nhất
static CODEX_ACCOUNT_LAST: Mutex<Option<Instant>> = Mutex::new(None);

/// Trạng thái watcher riêng cho từng tài khoản sandbox Claude/Codex (nhịp 30s/60s độc lập,
/// cờ chống chạy chồng và cờ `stopped` khi tài khoản bị xóa).
struct SandboxWatcherState {
    last_account: Option<Instant>,
    last_limit: Option<Instant>,
    account_busy: Arc<AtomicBool>,
    limit_busy: Arc<AtomicBool>,
    stopped: Arc<AtomicBool>,
    last_quota_json: Arc<Mutex<String>>,
}

impl Default for SandboxWatcherState {
    fn default() -> Self {
        Self {
            last_account: None,
            last_limit: None,
            account_busy: Arc::new(AtomicBool::new(false)),
            limit_busy: Arc::new(AtomicBool::new(false)),
            stopped: Arc::new(AtomicBool::new(false)),
            last_quota_json: Arc::new(Mutex::new(String::new())),
        }
    }
}

static CLAUDE_SANDBOX_WATCHERS: OnceLock<Mutex<HashMap<String, SandboxWatcherState>>> =
    OnceLock::new();
static CODEX_SANDBOX_WATCHERS: OnceLock<Mutex<HashMap<String, SandboxWatcherState>>> =
    OnceLock::new();

fn claude_sandbox_watchers() -> &'static Mutex<HashMap<String, SandboxWatcherState>> {
    CLAUDE_SANDBOX_WATCHERS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn codex_sandbox_watchers() -> &'static Mutex<HashMap<String, SandboxWatcherState>> {
    CODEX_SANDBOX_WATCHERS.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Gỡ watcher của những tài khoản không còn trong `active_ids` và đánh dấu `stopped = true`
/// để luồng nền đang chạy dở (nếu có) không phát thêm event hoặc ghi đè state sau khi xóa.
fn prune_watchers(map: &mut HashMap<String, SandboxWatcherState>, active_ids: &HashSet<String>) {
    let removed: Vec<String> = map
        .keys()
        .filter(|id| !active_ids.contains(*id))
        .cloned()
        .collect();
    for id in removed {
        if let Some(w) = map.remove(&id) {
            w.stopped.store(true, Ordering::SeqCst);
        }
    }
}

/// Gỡ một watcher cụ thể và đánh dấu `stopped = true`.
fn remove_watcher(map: &mut HashMap<String, SandboxWatcherState>, id: &str) -> bool {
    if let Some(w) = map.remove(id) {
        w.stopped.store(true, Ordering::SeqCst);
        true
    } else {
        false
    }
}

/// Dừng watcher quota cho tài khoản Claude sandbox (gọi khi xóa tài khoản).
#[allow(dead_code)]
pub fn forget_claude_account(id: &str) {
    let Some(id) = crate::claude_auth::normalize_account_id(Some(id)) else {
        return;
    };
    if let Ok(mut map) = claude_sandbox_watchers().lock() {
        remove_watcher(&mut map, &id);
    }
}

/// Dừng watcher quota cho tài khoản Codex sandbox (gọi khi xóa tài khoản).
#[allow(dead_code)]
pub fn forget_codex_account(id: &str) {
    let Some(id) = crate::codex_auth::normalize_account_id(Some(id)) else {
        return;
    };
    if let Ok(mut map) = codex_sandbox_watchers().lock() {
        remove_watcher(&mut map, &id);
    }
}

/// Dừng watcher quota cho tài khoản CLI sandbox theo `CliKind`.
#[allow(dead_code)]
pub fn forget_account(kind: CliKind, id: &str) {
    match kind {
        CliKind::Claude => forget_claude_account(id),
        CliKind::Codex => forget_codex_account(id),
    }
}

/// Đã đến hạn chưa: chưa thử lần nào, hoặc đã qua `every` kể từ lần thử gần nhất
pub(crate) fn is_due(last: Option<Instant>, every: Duration) -> bool {
    last.is_none_or(|t| t.elapsed() >= every)
}

/// Lúc lượt của `provider` bắt đầu hoặc kết thúc: làm mới limit của đúng provider đó, không chờ.
/// Agy Main không ở đây: `agy_account::request_refresh` đã lo; với tài khoản sandbox dùng [`request_agy`]
/// hoặc [`request_for_account`].
pub fn request(state: &AppState, provider: Provider) {
    request_for_account(state, provider, None);
}

/// Làm mới limit cho đúng `provider` và (khi `provider == Provider::Agy` kèm `agy_account = Some(key)`)
/// đúng tài khoản agy (`Main` hoặc `Sandbox`).
pub fn request_for_account(state: &AppState, provider: Provider, agy_account: Option<&AccountKey>) {
    if crate::infra::isolation::is_isolated() {
        return;
    }
    match provider {
        Provider::ClaudeCli => spawn_claude(state),
        Provider::Codex => spawn_codex_limit(state),
        Provider::Agy => {
            if let Some(account) = agy_account {
                crate::agy_account::request_refresh_for(account);
            }
        }
    }
}

/// Yêu cầu watcher nền làm mới quota cho đúng tài khoản Claude/Codex (`None` / `"main"` = Main).
#[allow(dead_code)]
pub fn request_for_cli_account(state: &AppState, provider: Provider, cli_account: Option<&str>) {
    if crate::infra::isolation::is_isolated() {
        return;
    }
    match provider {
        Provider::ClaudeCli => match crate::claude_auth::normalize_account_id(cli_account) {
            None => spawn_claude(state),
            Some(id) => spawn_claude_sandbox_limit(state, &id),
        },
        Provider::Codex => match crate::codex_auth::normalize_account_id(cli_account) {
            None => spawn_codex_limit(state),
            Some(id) => spawn_codex_sandbox_limit(state, &id),
        },
        Provider::Agy => {}
    }
}

/// Yêu cầu watcher nền làm mới quota cho đúng một tài khoản agy (`Main` hoặc `Sandbox`).
#[allow(dead_code)]
pub fn request_agy(account: &AccountKey) {
    if crate::infra::isolation::is_isolated() {
        return;
    }
    crate::agy_account::request_refresh_for(account);
}

/// Nhịp của watcher (gọi mỗi `TICK_EVERY` từ `main.rs`): chỉ kiểm tra đến hạn và khởi chạy, không chờ kết quả.
pub fn tick(state: &AppState) {
    if crate::infra::isolation::is_isolated() {
        return;
    }
    // Trạng thái tài khoản Claude (30 giây): spawn CLI ~0,3 giây nên chạy trên worker.
    // Tự kiểm tra tuổi dữ liệu đã lưu, nên gọi mỗi nhịp cũng không spawn thừa.
    crate::infra::jobs::submit("claude-auth-warm", || {
        crate::claude_auth::refresh_cli_auth_status_if_stale();
    });
    // Limit Claude (60 giây): `usage_refresh_due` tự kiểm tra chu kỳ và backoff
    if crate::claude::code::usage_refresh_due() {
        spawn_claude(state);
    }
    // Tài khoản Codex (30 giây) và limit Codex (60 giây)
    if is_due(
        *CODEX_ACCOUNT_LAST.lock().unwrap_or_else(|e| e.into_inner()),
        ACCOUNT_REFRESH_EVERY,
    ) {
        spawn_codex_account(state);
    }
    if is_due(
        *CODEX_LIMIT_LAST.lock().unwrap_or_else(|e| e.into_inner()),
        LIMIT_REFRESH_EVERY,
    ) {
        spawn_codex_limit(state);
    }
    tick_claude_sandboxes(state);
    tick_codex_sandboxes(state);
}

fn tick_claude_sandboxes(state: &AppState) {
    let rows = crate::infra::store::list_cli_sandbox_accounts(CliKind::Claude.provider_key())
        .unwrap_or_default();
    let active_ids: HashSet<String> = rows.iter().map(|r| r.id.clone()).collect();
    let mut due_account: Vec<String> = Vec::new();
    let mut due_limit: Vec<String> = Vec::new();
    {
        let mut map = claude_sandbox_watchers()
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        prune_watchers(&mut map, &active_ids);
        for id in &active_ids {
            let w = map.entry(id.clone()).or_default();
            if is_due(w.last_account, ACCOUNT_REFRESH_EVERY) {
                due_account.push(id.clone());
            }
            if is_due(w.last_limit, LIMIT_REFRESH_EVERY)
                && crate::claude::code::usage_refresh_due_for(Some(id))
            {
                due_limit.push(id.clone());
            }
        }
    }
    for id in due_account {
        spawn_claude_sandbox_account(state, &id);
    }
    for id in due_limit {
        spawn_claude_sandbox_limit(state, &id);
    }
}

fn tick_codex_sandboxes(state: &AppState) {
    let rows = crate::infra::store::list_cli_sandbox_accounts(CliKind::Codex.provider_key())
        .unwrap_or_default();
    let active_ids: HashSet<String> = rows.iter().map(|r| r.id.clone()).collect();
    let mut due_account: Vec<String> = Vec::new();
    let mut due_limit: Vec<String> = Vec::new();
    {
        let mut map = codex_sandbox_watchers()
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        prune_watchers(&mut map, &active_ids);
        for id in &active_ids {
            let w = map.entry(id.clone()).or_default();
            if is_due(w.last_account, ACCOUNT_REFRESH_EVERY) {
                due_account.push(id.clone());
            }
            if is_due(w.last_limit, LIMIT_REFRESH_EVERY) {
                due_limit.push(id.clone());
            }
        }
    }
    for id in due_account {
        spawn_codex_sandbox_account(state, &id);
    }
    for id in due_limit {
        spawn_codex_sandbox_limit(state, &id);
    }
}

fn emit_sandbox_quota_if_changed(
    state: &AppState,
    provider: &str,
    account_id: &str,
    stopped: &AtomicBool,
    last_json: &Mutex<String>,
    report: &crate::models::QuotaReport,
) {
    if stopped.load(Ordering::SeqCst) {
        return;
    }
    let payload = crate::scanner::sandbox_quota_update_payload(provider, account_id, report);
    let serialized = payload.to_string();
    if let Ok(mut last) = last_json.lock() {
        if *last == serialized {
            return;
        }
        *last = serialized;
    }
    if stopped.load(Ordering::SeqCst) {
        return;
    }
    if let Some(ns) = state.io.of("/") {
        let _ = ns.emit("quotas:update", &payload);
    }
}

fn spawn_claude_sandbox_account(state: &AppState, id: &str) {
    let (busy, stopped, last_json) = {
        let mut map = claude_sandbox_watchers()
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let w = map.entry(id.to_string()).or_default();
        w.last_account = Some(Instant::now());
        (
            w.account_busy.clone(),
            w.stopped.clone(),
            w.last_quota_json.clone(),
        )
    };
    let st = state.clone();
    let id = id.to_string();
    run_once_arc(busy, format!("quota-claude-sb-acct-{id}"), move || {
        if stopped.load(Ordering::SeqCst) {
            return;
        }
        crate::claude_auth::refresh_cli_auth_status_if_stale_for(Some(&id));
        let report = crate::scanner::claude_quota_report_for(Some(&id));
        emit_sandbox_quota_if_changed(&st, "claude", &id, &stopped, &last_json, &report);
    });
}

fn spawn_claude_sandbox_limit(state: &AppState, id: &str) {
    let (busy, stopped, last_json) = {
        let mut map = claude_sandbox_watchers()
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let w = map.entry(id.to_string()).or_default();
        w.last_limit = Some(Instant::now());
        (
            w.limit_busy.clone(),
            w.stopped.clone(),
            w.last_quota_json.clone(),
        )
    };
    let st = state.clone();
    let id = id.to_string();
    run_once_arc(busy, format!("quota-claude-sb-limit-{id}"), move || {
        if stopped.load(Ordering::SeqCst) {
            return;
        }
        // Chỉ lấy quota khi tài khoản đã đăng nhập
        if !crate::claude::code::claude_account_for(Some(&id)).0 {
            return;
        }
        crate::claude::code::refresh_usage_now_for(Some(&id));
        let report = crate::scanner::claude_quota_report_for(Some(&id));
        emit_sandbox_quota_if_changed(&st, "claude", &id, &stopped, &last_json, &report);
    });
}

fn spawn_codex_sandbox_account(state: &AppState, id: &str) {
    let (busy, stopped, last_json) = {
        let mut map = codex_sandbox_watchers()
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let w = map.entry(id.to_string()).or_default();
        w.last_account = Some(Instant::now());
        (
            w.account_busy.clone(),
            w.stopped.clone(),
            w.last_quota_json.clone(),
        )
    };
    let st = state.clone();
    let id = id.to_string();
    run_once_arc(busy, format!("quota-codex-sb-acct-{id}"), move || {
        if stopped.load(Ordering::SeqCst) {
            return;
        }
        let _ = crate::codex_auth::run_sync(crate::codex_auth::status_for(Some(&id)));
        let report = crate::scanner::codex_quota_cached_for(Some(&id));
        emit_sandbox_quota_if_changed(&st, "codex", &id, &stopped, &last_json, &report);
    });
}

fn spawn_codex_sandbox_limit(state: &AppState, id: &str) {
    let (busy, stopped, last_json) = {
        let mut map = codex_sandbox_watchers()
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let w = map.entry(id.to_string()).or_default();
        w.last_limit = Some(Instant::now());
        (
            w.limit_busy.clone(),
            w.stopped.clone(),
            w.last_quota_json.clone(),
        )
    };
    let st = state.clone();
    let id = id.to_string();
    run_once_arc(busy, format!("quota-codex-sb-limit-{id}"), move || {
        if stopped.load(Ordering::SeqCst) {
            return;
        }
        // Không đọc quota khi tài khoản chưa đăng nhập
        let logged_in = crate::codex_auth::run_sync(crate::codex_auth::status_for(Some(&id)))
            .map(|ev| ev.logged_in)
            .unwrap_or(false);
        if !logged_in || stopped.load(Ordering::SeqCst) {
            return;
        }
        match crate::codex_auth::run_sync(crate::scanner::refresh_codex_quota_for(Some(&id))) {
            Ok(Ok(())) => {}
            Ok(Err(e)) | Err(e) => eprintln!("quota Codex ({id}): {e}"),
        }
        let report = crate::scanner::codex_quota_cached_for(Some(&id));
        emit_sandbox_quota_if_changed(&st, "codex", &id, &stopped, &last_json, &report);
    });
}

fn spawn_claude(state: &AppState) {
    let st = state.clone();
    run_once(&CLAUDE_BUSY, "quota-claude", move || {
        crate::claude::code::refresh_usage_now();
        let _ = st.broadcast_quotas_update(false);
    });
}

/// Tài khoản Codex (30 giây, `account/read`): không lấy limit
fn spawn_codex_account(state: &AppState) {
    let st = state.clone();
    run_once(&CODEX_ACCOUNT_BUSY, "quota-codex-account", move || {
        if let Ok(mut last) = CODEX_ACCOUNT_LAST.lock() {
            *last = Some(Instant::now());
        }
        let _ = crate::codex_auth::run_sync(crate::codex_auth::status());
        let _ = st.broadcast_quotas_update(false);
    });
}

/// Limit Codex (60 giây, `account/rateLimits/read`). Lượt chat cũng gọi hàm này.
fn spawn_codex_limit(state: &AppState) {
    let st = state.clone();
    run_once(&CODEX_LIMIT_BUSY, "quota-codex-limit", move || {
        if let Ok(mut last) = CODEX_LIMIT_LAST.lock() {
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

/// Giống `run_once` nhưng nhận cờ `Arc<AtomicBool>` để dùng cho từng tài khoản sandbox động.
fn run_once_arc(busy: Arc<AtomicBool>, name: String, work: impl FnOnce() + Send + 'static) {
    if busy.swap(true, Ordering::SeqCst) {
        return;
    }
    let flag = busy.clone();
    let spawned = std::thread::Builder::new().name(name).spawn(move || {
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(work));
        flag.store(false, Ordering::SeqCst);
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

    /// Chu kỳ 30 và 60 giây: chưa thử thì đến hạn; mới thử thì chưa; quá chu kỳ thì đến hạn
    #[test]
    fn due_follows_account_and_limit_intervals() {
        let now = Instant::now();
        assert!(is_due(None, ACCOUNT_REFRESH_EVERY));
        assert!(!is_due(Some(now), ACCOUNT_REFRESH_EVERY));
        let ago = |s: u64| now.checked_sub(Duration::from_secs(s)).unwrap();
        assert!(is_due(Some(ago(31)), ACCOUNT_REFRESH_EVERY));
        assert!(!is_due(Some(ago(31)), LIMIT_REFRESH_EVERY));
        assert!(is_due(Some(ago(61)), LIMIT_REFRESH_EVERY));
    }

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

    #[test]
    fn deleting_account_prunes_and_stops_watcher() {
        let mut map: HashMap<String, SandboxWatcherState> = HashMap::new();
        map.insert("sb-a".into(), SandboxWatcherState::default());
        map.insert("sb-b".into(), SandboxWatcherState::default());
        let stopped_a = map["sb-a"].stopped.clone();
        let stopped_b = map["sb-b"].stopped.clone();

        let active: HashSet<String> = ["sb-b".to_string()].into_iter().collect();
        prune_watchers(&mut map, &active);

        assert!(!map.contains_key("sb-a"));
        assert!(stopped_a.load(Ordering::SeqCst), "watcher bị xóa phải dừng");
        assert!(map.contains_key("sb-b"));
        assert!(
            !stopped_b.load(Ordering::SeqCst),
            "watcher còn lại phải tiếp tục chạy"
        );

        assert!(remove_watcher(&mut map, "sb-b"));
        assert!(stopped_b.load(Ordering::SeqCst));
        assert!(!remove_watcher(&mut map, "sb-b"));
    }

    #[test]
    fn forget_account_stops_claude_and_codex_watchers_independently() {
        let claude_id = "sb-w-claude-01";
        let codex_id = "sb-w-codex-02";
        let stopped_c = {
            let mut map = claude_sandbox_watchers().lock().unwrap();
            let w = map.entry(claude_id.into()).or_default();
            w.stopped.clone()
        };
        let stopped_x = {
            let mut map = codex_sandbox_watchers().lock().unwrap();
            let w = map.entry(codex_id.into()).or_default();
            w.stopped.clone()
        };

        forget_account(CliKind::Claude, claude_id);
        assert!(stopped_c.load(Ordering::SeqCst));
        assert!(!stopped_x.load(Ordering::SeqCst));

        forget_account(CliKind::Codex, codex_id);
        assert!(stopped_x.load(Ordering::SeqCst));
    }
}
