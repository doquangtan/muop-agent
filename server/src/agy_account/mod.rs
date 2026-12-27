//! Thông tin tài khoản agy (email, gói, quota) lưu vào DB, watcher nền cập nhật định kỳ cho từng tài khoản.
//!
//! Mọi thông tin đi qua hub riêng theo `(Role, AccountKey)` (`hub.rs`), giống extension Antigravity:
//! `GetUserStatus` (email, gói), `RetrieveUserQuotaSummary` (quota), `GetAuthStatus` (xác minh).
//! Client chỉ đọc DB, không gọi hub hay API.
//! - Tài khoản `AccountKey::Main` giữ nguyên hành vi và tên file trạng thái cũ.
//! - Mỗi tài khoản `AccountKey::Sandbox(id)` có hub chạy trong `bwrap`, cổng và token riêng, watcher 5 giây riêng,
//!   và một dòng riêng trong bảng `agy_account` (khóa `account_id`).

mod hub;

pub(crate) use hub::recorded_pids as recorded_hub_pids;
pub(crate) use hub::recorded_pids_for as recorded_hub_pids_for;
pub mod verification;

pub use verification::AgyVerificationRequired;

use crate::agy_hub::HubClient;
use crate::infra::store;
use crate::models::ModelQuotaGroup;
use rusqlite::{params, Connection};
use std::collections::{HashMap, HashSet};
use std::fmt;
use std::path::PathBuf;
use std::sync::{Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

/// Chu kỳ kiểm tra của watcher
const TICK: Duration = Duration::from_secs(5);
/// Lấy lại quota qua hub sau khoảng này (khi vẫn đăng nhập). Nhóm lấy limit qua API: 60 giây.
/// Hub đo quota theo lúc nó khởi động ("hub quota cũ"), nên mỗi lần làm mới phải dựng lại hub tài khoản.
const LIMIT_REFRESH_EVERY: Duration = Duration::from_secs(60);
/// Sau lỗi thì chờ trước khi thử lại (ngắn để màn Tài khoản có dữ liệu sớm sau khi đăng nhập)
const RETRY_AFTER: Duration = Duration::from_secs(15);
/// Sau khi hub không khởi động được, chờ bấy lâu mới thử lại (watcher không bị chặn liên tục)
const HUB_RETRY_AFTER: Duration = RETRY_AFTER;

/// Khóa tài khoản agy: tài khoản mặc định ngoài sandbox (`Main`) hoặc một tài khoản sandbox (`Sandbox(id)`).
#[derive(Clone, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum AccountKey {
    Main,
    Sandbox(String),
}

impl AccountKey {
    /// Giá trị cột `account_id` trong bảng `agy_account` cho tài khoản Main.
    pub const MAIN_DB_ID: &'static str = "main";

    /// Chuyển tham số `accountId` (từ query API hoặc DB) thành [`AccountKey`].
    /// `None`, chuỗi rỗng hoặc `"main"` trả về `AccountKey::Main`; chuỗi khác phải hợp lệ qua `agy_sandbox::validate_id`.
    pub fn from_account_id(account_id: Option<&str>) -> Result<Self, String> {
        let Some(raw) = account_id.map(str::trim).filter(|s| !s.is_empty()) else {
            return Ok(Self::Main);
        };
        if raw == Self::MAIN_DB_ID {
            return Ok(Self::Main);
        }
        crate::agy_sandbox::validate_id(raw)?;
        Ok(Self::Sandbox(raw.to_string()))
    }

    /// Khóa lưu trong DB và biến môi trường `MUOP_AGY_ACCOUNT`.
    pub fn db_id(&self) -> &str {
        match self {
            Self::Main => Self::MAIN_DB_ID,
            Self::Sandbox(id) => id.as_str(),
        }
    }

    /// Mã sandbox nếu là `Sandbox`, `None` nếu là `Main`.
    #[allow(dead_code)]
    pub fn sandbox_id(&self) -> Option<&str> {
        match self {
            Self::Main => None,
            Self::Sandbox(id) => Some(id.as_str()),
        }
    }

    pub fn is_main(&self) -> bool {
        matches!(self, Self::Main)
    }

    /// Thư mục `.gemini/antigravity` của tài khoản này (host cho `Main`, `agy-sandboxes/<id>/home/...` cho `Sandbox`).
    pub fn antigravity_dir(&self) -> Result<PathBuf, String> {
        match self {
            Self::Main => Ok(crate::infra::paths::antigravity_dir()),
            Self::Sandbox(id) => Ok(crate::agy_sandbox::SandboxProfile::new(id)?.antigravity_dir()),
        }
    }

    /// Thư mục log của `agy` thuộc tài khoản này.
    pub fn log_dir(&self) -> Result<PathBuf, String> {
        Ok(self.antigravity_dir()?.join("log"))
    }
}

impl fmt::Display for AccountKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.db_id())
    }
}

/// Tập các tài khoản được yêu cầu làm mới ngay ở nhịp watcher kế tiếp (Main khởi đầu sẵn = true).
static FORCE_REFRESH: OnceLock<Mutex<HashSet<AccountKey>>> = OnceLock::new();

fn force_set() -> std::sync::MutexGuard<'static, HashSet<AccountKey>> {
    FORCE_REFRESH
        .get_or_init(|| {
            let mut set = HashSet::new();
            set.insert(AccountKey::Main);
            Mutex::new(set)
        })
        .lock()
        .unwrap_or_else(|e| e.into_inner())
}

fn mark_force(account: &AccountKey) {
    force_set().insert(account.clone());
}

fn take_force(account: &AccountKey) -> bool {
    force_set().remove(account)
}

/// Thông tin tài khoản đã lưu
#[derive(Debug, Clone)]
pub struct AccountSnapshot {
    pub email: String,
    pub plan: String,
    pub quota: Vec<ModelQuotaGroup>,
}

// ---------------------------------------------------------------------------
// Lưu trữ bảng `agy_account` theo `account_id` (tự động migration từ bảng cũ 1 dòng `id = 1`)
// ---------------------------------------------------------------------------

static ACCOUNT_DB: OnceLock<Option<Mutex<Connection>>> = OnceLock::new();

fn open_account_db() -> Option<Connection> {
    let path = crate::infra::paths::db_path();
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).ok()?;
    }
    let conn = Connection::open(&path).ok()?;
    let _ = conn.execute_batch("PRAGMA journal_mode=WAL; PRAGMA busy_timeout=5000;");
    if let Err(e) = ensure_agy_account_schema(&conn) {
        eprintln!("agy_account: migration bảng agy_account thất bại: {e}");
        return None;
    }
    Some(conn)
}

fn with_account_db<T>(f: impl FnOnce(&Connection) -> Option<T>) -> Option<T> {
    let mutex = ACCOUNT_DB.get_or_init(|| open_account_db().map(Mutex::new));
    let conn = mutex.as_ref()?.lock().ok()?;
    f(&conn)
}

/// Đảm bảo bảng `agy_account` có cột `account_id TEXT PRIMARY KEY DEFAULT 'main'` và giữ tương thích
/// ngược với `store::load_agy_account()` / `store::save_agy_account()` (`id = 1` cho Main).
/// Nếu bảng đang ở dạng cũ (`id INTEGER PRIMARY KEY CHECK (id = 1)`), di chuyển an toàn dòng cũ sang
/// `account_id = 'main', id = 1` trong một transaction.
pub(crate) fn ensure_agy_account_schema(conn: &Connection) -> Result<(), rusqlite::Error> {
    let mut stmt = conn.prepare("PRAGMA table_info(agy_account)")?;
    let cols: Vec<String> = stmt
        .query_map([], |r| r.get::<_, String>(1))?
        .filter_map(Result::ok)
        .collect();
    drop(stmt);

    if cols.is_empty() {
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS agy_account (
                 account_id TEXT PRIMARY KEY DEFAULT 'main',
                 id INTEGER UNIQUE,
                 email TEXT NOT NULL,
                 plan TEXT NOT NULL,
                 quota_json TEXT NOT NULL,
                 updated_at TEXT NOT NULL
             );",
        )?;
        return Ok(());
    }

    if cols.iter().any(|c| c == "account_id") {
        return Ok(());
    }

    conn.execute_batch(
        "BEGIN IMMEDIATE;
         CREATE TABLE agy_account_new (
             account_id TEXT PRIMARY KEY DEFAULT 'main',
             id INTEGER UNIQUE,
             email TEXT NOT NULL,
             plan TEXT NOT NULL,
             quota_json TEXT NOT NULL,
             updated_at TEXT NOT NULL
         );
         INSERT INTO agy_account_new (account_id, id, email, plan, quota_json, updated_at)
         SELECT 'main', 1, email, plan, quota_json, updated_at FROM agy_account;
         DROP TABLE agy_account;
         ALTER TABLE agy_account_new RENAME TO agy_account;
         COMMIT;",
    )?;
    Ok(())
}

pub(crate) fn save_account_on(
    conn: &Connection,
    account: &AccountKey,
    email: &str,
    plan: &str,
    quota_json: &str,
) -> Result<(), rusqlite::Error> {
    let now = chrono::Utc::now().to_rfc3339();
    match account {
        AccountKey::Main => {
            conn.execute(
                "INSERT OR REPLACE INTO agy_account (account_id, id, email, plan, quota_json, updated_at)
                 VALUES (?1, 1, ?2, ?3, ?4, ?5)",
                params![AccountKey::MAIN_DB_ID, email, plan, quota_json, now],
            )?;
        }
        AccountKey::Sandbox(id) => {
            conn.execute(
                "INSERT OR REPLACE INTO agy_account (account_id, id, email, plan, quota_json, updated_at)
                 VALUES (?1, NULL, ?2, ?3, ?4, ?5)",
                params![id, email, plan, quota_json, now],
            )?;
        }
    }
    Ok(())
}

pub(crate) fn load_account_on(conn: &Connection, account: &AccountKey) -> Option<AccountSnapshot> {
    conn.query_row(
        "SELECT email, plan, quota_json FROM agy_account WHERE account_id = ?1",
        params![account.db_id()],
        |r| {
            let email: String = r.get(0)?;
            let plan: String = r.get(1)?;
            let quota_json: String = r.get(2)?;
            let quota = serde_json::from_str(&quota_json).unwrap_or_default();
            Ok(AccountSnapshot { email, plan, quota })
        },
    )
    .ok()
}

pub(crate) fn clear_account_on(conn: &Connection, account: &AccountKey) -> bool {
    conn.execute(
        "DELETE FROM agy_account WHERE account_id = ?1",
        params![account.db_id()],
    )
    .is_ok()
}

/// Thông tin tài khoản Main từ DB (không hỏi hub)
pub fn snapshot() -> Option<AccountSnapshot> {
    snapshot_for(&AccountKey::Main)
}

/// Thông tin một tài khoản (`Main` hoặc `Sandbox`) từ DB (không hỏi hub)
pub fn snapshot_for(account: &AccountKey) -> Option<AccountSnapshot> {
    with_account_db(|conn| load_account_on(conn, account))
}

/// Khởi động watcher nền (nhịp 5 giây cho Main và từng tài khoản sandbox đã đăng nhập).
/// Gọi một lần khi khởi tạo socket.
pub fn start() {
    thread::spawn(watch);
}

/// Gọi khi trạng thái đăng nhập agy Main đổi. Dựng lại hub tài khoản, hub lượt chat dựng lại khi không còn lượt chờ
/// (không ngắt lượt hay câu hỏi đang chờ trả lời). Khi đăng nhập thì watcher lấy thông tin của tài khoản mới ở
/// lượt kế tiếp. KHÔNG xóa DB khi báo chưa đăng nhập: trạng thái tạm thời lúc khởi động (agy chưa sẵn sàng) từng
/// làm mất email và gói đã lưu. Xóa thông tin chỉ khi đăng xuất thành công (`clear_on_logout`).
pub fn on_login_changed(logged_in: bool) {
    on_login_changed_for(&AccountKey::Main, logged_in);
}

/// Gọi khi trạng thái đăng nhập của một tài khoản (`Main` hoặc `Sandbox`) thay đổi.
pub fn on_login_changed_for(account: &AccountKey, logged_in: bool) {
    hub::shutdown_account_for(account);
    hub::request_chat_restart_for(account);
    if logged_in {
        mark_force(account);
    }
}

/// Xóa thông tin tài khoản Main đã lưu sau khi đăng xuất thành công
pub fn clear_on_logout() {
    clear_on_logout_for(&AccountKey::Main);
}

/// Xóa thông tin tài khoản đã lưu sau khi đăng xuất thành công cho đúng `account`.
pub fn clear_on_logout_for(account: &AccountKey) {
    verification::clear_for(account);
    let _ = with_account_db(|conn| Some(clear_account_on(conn, account)));
    crate::scanner::clear_antigravity_quota_cache_for(account);
    if let AccountKey::Sandbox(id) = account {
        let _ = store::update_agy_sandbox_identity(id, "", "");
        hub::shutdown_for(account);
    }
}

/// Thông tin yêu cầu xác minh tài khoản agy Main hiện hành (None nếu tài khoản bình thường)
pub fn verification_required() -> Option<AgyVerificationRequired> {
    verification::current()
}

/// Thông tin yêu cầu xác minh hiện hành của một tài khoản cụ thể.
pub fn verification_required_for(account: &AccountKey) -> Option<AgyVerificationRequired> {
    verification::current_for(account)
}

/// Xóa trạng thái cần xác minh tài khoản Main khi lượt chat agy vừa chạy thành công.
/// Đẩy `agy:auth:update` và `quotas:update` nếu trước đó đang có cảnh báo.
pub fn clear_verification_required() -> bool {
    clear_verification_required_for(&AccountKey::Main)
}

/// Xóa trạng thái cần xác minh của một tài khoản cụ thể khi lượt chat vừa chạy thành công.
pub fn clear_verification_required_for(account: &AccountKey) -> bool {
    if !verification::clear_for(account) {
        return false;
    }
    crate::scanner::clear_antigravity_quota_cache_for(account);
    request_refresh_for(account);
    if account.is_main() {
        crate::agy_auth::republish_logged_in();
        crate::agy_auth::push_quotas();
    }
    true
}

/// Kiểm tra một lượt chat agy Main thất bại (hoặc không có câu trả lời) có phải do Google yêu cầu
/// xác minh tài khoản (`VALIDATION_REQUIRED` / Verification Required) không.
pub fn detect_for_chat_turn(
    cid: &str,
    started_at: &str,
    raw_error: &str,
) -> Option<AgyVerificationRequired> {
    detect_for_chat_turn_for(&AccountKey::Main, cid, started_at, raw_error)
}

/// Như [`detect_for_chat_turn`] nhưng cho một tài khoản cụ thể (`Main` hoặc `Sandbox`).
pub fn detect_for_chat_turn_for(
    account: &AccountKey,
    cid: &str,
    started_at: &str,
    raw_error: &str,
) -> Option<AgyVerificationRequired> {
    let since = chrono::DateTime::parse_from_rfc3339(started_at)
        .map(|dt| std::time::SystemTime::from(dt.with_timezone(&chrono::Utc)))
        .unwrap_or_else(|_| std::time::SystemTime::now());
    let mut detected = verification::parse_from_text(raw_error).or_else(|| {
        let target_cid = (!cid.is_empty()).then_some(cid);
        verification::find_recent_in_logs_for(account, since, target_cid)
    })?;

    if detected.url.is_empty() {
        if let Ok(Some(fresh)) = probe_hub_verification_for(account) {
            if !fresh.url.is_empty() {
                detected = fresh;
            }
        }
    }
    if detected.url.is_empty() {
        if let Some(from_logs) =
            verification::find_recent_in_logs_for(account, std::time::SystemTime::now(), None)
        {
            if !from_logs.url.is_empty() {
                detected.url = from_logs.url;
            }
        }
    }
    verification::set_for(account, detected);
    let stored = verification::current_for(account)?;
    crate::scanner::clear_antigravity_quota_cache_for(account);
    if account.is_main() {
        crate::agy_auth::republish_logged_in();
        crate::agy_auth::push_quotas();
    }
    Some(stored)
}

/// Kiểm tra lại trạng thái xác minh tài khoản agy Main theo yêu cầu người dùng.
pub fn recheck_verification() -> Result<Option<AgyVerificationRequired>, String> {
    recheck_verification_for(&AccountKey::Main)
}

/// Kiểm tra lại trạng thái xác minh của một tài khoản cụ thể (`Main` hoặc `Sandbox`).
pub fn recheck_verification_for(
    account: &AccountKey,
) -> Result<Option<AgyVerificationRequired>, String> {
    crate::scanner::clear_antigravity_quota_cache_for(account);
    let notify = |acc: &AccountKey| {
        crate::scanner::clear_antigravity_quota_cache_for(acc);
        if acc.is_main() {
            crate::agy_auth::republish_logged_in();
            crate::agy_auth::push_quotas();
        }
    };
    match probe_hub_verification_for(account) {
        Ok(None) => {
            verification::clear_for(account);
            let _ = refresh_for(account);
            notify(account);
            Ok(None)
        }
        Ok(Some(info)) => {
            verification::set_for(account, info);
            let stored = verification::current_for(account);
            notify(account);
            Ok(stored)
        }
        Err(_) => match refresh_for(account) {
            Ok(()) => {
                verification::clear_for(account);
                notify(account);
                Ok(None)
            }
            Err(e) => {
                notify(account);
                if let Some(info) = verification::current_for(account) {
                    Ok(Some(info))
                } else {
                    Err(e)
                }
            }
        },
    }
}

#[derive(Default)]
struct WatchState {
    last_ok: Option<Instant>,
    last_try: Option<Instant>,
    /// Sau khi hub không khởi động được thì chờ tới mốc này mới thử lại (tránh chặn watcher mỗi nhịp)
    hub_retry_at: Option<Instant>,
}

fn watch() {
    let mut main_state = WatchState::default();
    let mut sandbox_states: HashMap<AccountKey, WatchState> = HashMap::new();
    loop {
        thread::sleep(TICK);
        watch_tick_main(&mut main_state);
        watch_tick_sandboxes(&mut sandbox_states);
    }
}

fn watch_tick_main(st: &mut WatchState) {
    // Hub dùng chung Main: giữ sống khi đã đăng nhập, dựng lại nếu tiến trình hub đã chết. Hỏi đăng nhập qua ACP
    // (có cache) chứ không đọc trạng thái đã lưu: lúc khởi động trạng thái là "idle" tới khi `watch_status` chạy.
    if st.hub_retry_at.is_none_or(|t| Instant::now() >= t) {
        let signed_in = matches!(crate::agy_auth::status(), Ok(true));
        if signed_in {
            match hub::account_client_for(&AccountKey::Main) {
                Ok(_) => st.hub_retry_at = None,
                Err(e) => {
                    eprintln!("agy_account: hub [main] chưa sẵn sàng: {e}");
                    st.hub_retry_at = Some(Instant::now() + HUB_RETRY_AFTER);
                }
            }
        } else {
            st.hub_retry_at = Some(Instant::now() + HUB_RETRY_AFTER);
        }
    }
    if !crate::agy_auth::current().logged_in {
        return;
    }
    let forced = take_force(&AccountKey::Main);
    let fresh = st
        .last_ok
        .is_some_and(|t| t.elapsed() < LIMIT_REFRESH_EVERY);
    let retry_ok = st.last_try.is_none_or(|t| t.elapsed() >= RETRY_AFTER);
    if !(forced || (!fresh && retry_ok)) {
        return;
    }
    st.last_try = Some(Instant::now());
    match refresh_for(&AccountKey::Main) {
        Ok(()) => {
            st.last_ok = Some(Instant::now());
            // Client tải lại email/gói và quota của tài khoản mới
            crate::agy_auth::republish_logged_in();
            crate::agy_auth::push_quotas();
        }
        Err(e) => {
            // Thử lại sau RETRY_AFTER (không đặt lại FORCE: nếu không sẽ thử lại mỗi nhịp và khởi động hub liên tục)
            eprintln!("agy_account: lấy thông tin tài khoản [main] thất bại: {e}");
        }
    }
}

/// Nhịp watcher 5 giây cho từng tài khoản sandbox đã đăng nhập (chỉ trên Linux, không chạy khi cô lập).
fn watch_tick_sandboxes(states: &mut HashMap<AccountKey, WatchState>) {
    if !crate::agy_sandbox::is_supported() || crate::infra::isolation::is_isolated() {
        return;
    }
    let Ok(accounts) = store::list_agy_sandbox_accounts() else {
        return;
    };
    let active_keys: HashSet<AccountKey> = accounts
        .iter()
        .filter(|a| a.enabled)
        .map(|a| AccountKey::Sandbox(a.id.clone()))
        .collect();

    // Tài khoản bị xóa hoặc bị tắt: dọn state watcher và đóng hub của nó
    let stale_keys: Vec<AccountKey> = states
        .keys()
        .filter(|k| !active_keys.contains(*k))
        .cloned()
        .collect();
    for key in stale_keys {
        states.remove(&key);
        hub::shutdown_for(&key);
    }

    for acc in accounts.into_iter().filter(|a| a.enabled) {
        let key = AccountKey::Sandbox(acc.id);
        if crate::agy_auth::login_active_for(&key) {
            continue;
        }
        let forced = take_force(&key);
        let logged_in = !acc.email.trim().is_empty()
            || crate::agy_auth::current_for(&key).logged_in
            || snapshot_for(&key).is_some_and(|s| !s.email.is_empty())
            || hub::account_client_running_for(&key).is_some();
        if !forced && !logged_in {
            continue;
        }
        let st = states.entry(key.clone()).or_default();
        if st.hub_retry_at.is_none_or(|t| Instant::now() >= t) {
            match hub::account_client_for(&key) {
                Ok(_) => st.hub_retry_at = None,
                Err(e) => {
                    eprintln!("agy_account: hub [{key}] chưa sẵn sàng: {e}");
                    st.hub_retry_at = Some(Instant::now() + HUB_RETRY_AFTER);
                    continue;
                }
            }
        }
        let fresh = st
            .last_ok
            .is_some_and(|t| t.elapsed() < LIMIT_REFRESH_EVERY);
        let retry_ok = st.last_try.is_none_or(|t| t.elapsed() >= RETRY_AFTER);
        if !(forced || (!fresh && retry_ok)) {
            continue;
        }
        st.last_try = Some(Instant::now());
        match refresh_for(&key) {
            Ok(()) => {
                st.last_ok = Some(Instant::now());
                crate::scanner::clear_antigravity_quota_cache_for(&key);
            }
            Err(e) => {
                eprintln!("agy_account: lấy thông tin tài khoản [{key}] thất bại: {e}");
            }
        }
    }
}

/// Hub tài khoản Main (mở nếu chưa có): quota, email, quyền, context window. Lượt chat không dùng hub này.
/// `None` khi chưa đăng nhập hoặc hub không lên.
pub fn hub_client() -> Option<HubClient> {
    hub_client_for(&AccountKey::Main)
}

/// Hub tài khoản cho `account` (mở nếu chưa có). `None` khi chưa đăng nhập, đang cô lập, hoặc hub không lên.
pub fn hub_client_for(account: &AccountKey) -> Option<HubClient> {
    if !logged_in_for_account(account) {
        return None;
    }
    hub::account_client_for(account).ok()
}

/// Bảo đảm hub tài khoản của `account` đang chạy (mở nếu chưa có, không đòi phải đăng nhập sẵn — dùng cho luồng
/// đăng nhập OAuth hoặc kiểm tra trạng thái qua RPC).
pub fn ensure_hub_for(account: &AccountKey) -> Result<HubClient, String> {
    if crate::infra::isolation::is_isolated() {
        return Err("Hub agy bị tắt trong chế độ cô lập.".into());
    }
    if let AccountKey::Sandbox(id) = account {
        crate::agy_sandbox::validate_id(id)?;
        if !crate::agy_sandbox::is_supported() {
            return Err(crate::agy_sandbox::LINUX_ONLY_ERR.to_string());
        }
    }
    hub::account_client_for(account)
}

/// Đóng toàn bộ hub (Chat và Account) của một tài khoản cụ thể (`Main` hoặc `Sandbox`).
#[allow(dead_code)]
pub fn shutdown_hub_for(account: &AccountKey) {
    hub::shutdown_for(account);
}

/// Tài khoản `account` có hub nào đang chạy không (không mở hub mới).
#[allow(dead_code)]
pub fn is_hub_running_for(account: &AccountKey) -> bool {
    hub::is_running_for(account)
}

/// Hub lượt chat Main đang chạy (không mở hub mới). Dùng để hủy lượt hoặc câu hỏi đang chờ, khi hub đó còn giữ bước.
pub(crate) fn chat_hub_running() -> Option<HubClient> {
    chat_hub_running_for(&AccountKey::Main)
}

/// Hub lượt chat đang chạy của `account` (không mở hub mới).
#[allow(dead_code)]
pub(crate) fn chat_hub_running_for(account: &AccountKey) -> Option<HubClient> {
    hub::chat_client_running_for(account)
}

/// Hub nào của Main đang chạy (ưu tiên hub lượt chat, rồi hub tài khoản). Không mở hub mới.
pub(crate) fn any_hub_running() -> Option<HubClient> {
    any_hub_running_for(&AccountKey::Main)
}

/// Hub nào của `account` đang chạy (ưu tiên hub lượt chat, rồi hub tài khoản). Không mở hub mới.
pub(crate) fn any_hub_running_for(account: &AccountKey) -> Option<HubClient> {
    hub::chat_client_running_for(account).or_else(|| hub::account_client_running_for(account))
}

/// Hub lượt chat Main (mở nếu chưa có). Chỉ dùng để bắt đầu lượt agy qua RPC Cascade. `None` khi chưa đăng nhập.
pub(crate) fn chat_hub_client() -> Option<HubClient> {
    chat_hub_client_for(&AccountKey::Main)
}

/// Hub lượt chat của `account` (mở nếu chưa có). `None` khi chưa đăng nhập.
#[allow(dead_code)]
pub(crate) fn chat_hub_client_for(account: &AccountKey) -> Option<HubClient> {
    if !logged_in_for_account(account) {
        return None;
    }
    hub::chat_client_for(account).ok()
}

fn logged_in_for_account(account: &AccountKey) -> bool {
    if crate::infra::isolation::is_isolated() {
        return false;
    }
    match account {
        AccountKey::Main => {
            // Hỏi đăng nhập qua ACP (có cache), không đọc trạng thái đã lưu: lúc khởi động trạng thái đó chưa được cập nhật
            matches!(crate::agy_auth::status(), Ok(true))
        }
        AccountKey::Sandbox(id) => {
            if !crate::agy_sandbox::is_supported() {
                return false;
            }
            let Ok(Some(acc)) = store::get_agy_sandbox_account(id) else {
                return false;
            };
            if !acc.enabled {
                return false;
            }
            if !acc.email.trim().is_empty()
                || crate::agy_auth::current_for(account).logged_in
                || snapshot_for(account).is_some_and(|s| !s.email.is_empty())
            {
                return true;
            }
            // Trường hợp vừa đăng nhập xong qua hub đang chạy nhưng DB chưa kịp ghi email
            hub::account_client_running_for(account)
                .and_then(|c| hub_user_status(&c).ok())
                .is_some_and(|s| s.logged_in)
        }
    }
}

/// Client của hub tài khoản Main để đăng nhập qua RPC: không cần đang đăng nhập (hub được mở nếu chưa có)
pub(crate) fn login_hub_client() -> Result<HubClient, String> {
    ensure_hub_for(&AccountKey::Main)
}

/// Client của hub tài khoản của `account` để đăng nhập qua RPC (không đòi đã đăng nhập).
pub(crate) fn login_hub_client_for(account: &AccountKey) -> Result<HubClient, String> {
    ensure_hub_for(account)
}

/// Lấy tài khoản và quota Main ngay (không chờ watcher), ghi DB. Dùng khi client cần quota mà DB chưa có.
#[allow(dead_code)]
pub fn refresh_now() -> Result<(), String> {
    refresh_now_for(&AccountKey::Main)
}

/// Lấy tài khoản và quota của `account` ngay (không chờ watcher), ghi DB.
pub fn refresh_now_for(account: &AccountKey) -> Result<(), String> {
    refresh_for(account)
}

/// Yêu cầu watcher lấy lại thông tin tài khoản Main ở nhịp kế tiếp (khi màn Tài khoản thấy DB chưa có dữ liệu)
pub fn request_refresh() {
    request_refresh_for(&AccountKey::Main);
}

/// Yêu cầu watcher lấy lại thông tin và quota của `account` ở nhịp kế tiếp.
pub fn request_refresh_for(account: &AccountKey) {
    mark_force(account);
}

/// Lấy email, gói và quota rồi ghi DB, đều qua hub (như extension Antigravity):
/// - Main: gói từ ACP `authenticate`, email từ `GetUserStatus`, quota từ `RetrieveUserQuotaSummary`,
///   xác minh từ `GetAuthStatus`;
/// - Sandbox: trạng thái đăng nhập, email và gói trực tiếp từ `GetUserStatus` của hub sandbox (chạy trong bwrap),
///   quota từ `RetrieveUserQuotaSummary`, xác minh từ `GetAuthStatus`; đồng bộ lại `email`/`plan` vào
///   bảng `agy_sandbox_account`.
/// Hub được dựng lại nếu đã sống quá `LIMIT_REFRESH_EVERY`, vì số quota của hub là số lúc nó khởi động ("hub quota cũ").
fn refresh_for(account: &AccountKey) -> Result<(), String> {
    if crate::infra::isolation::is_isolated() {
        return Err("Làm mới quota agy qua hub bị tắt trong chế độ cô lập.".into());
    }
    let (client, email, plan) = match account {
        AccountKey::Main => {
            let state = crate::agy_auth::acp::account_state()?;
            if !state.logged_in {
                return Err("agy chưa đăng nhập".into());
            }
            let client = hub::account_fresh_client_for(account, LIMIT_REFRESH_EVERY)?;
            if let Some(info) = hub_verification(&client)? {
                let msg = info.display_message();
                verification::set_for(account, info);
                if let Some(email) = hub_email(&client) {
                    let _ = save_account_for(account, &email, &state.tier, &[]);
                }
                crate::scanner::clear_antigravity_quota_cache_for(account);
                crate::agy_auth::republish_logged_in();
                crate::agy_auth::push_quotas();
                return Err(msg);
            }
            let email = hub_email(&client).ok_or("Chưa đọc được email tài khoản")?;
            (client, email, state.tier)
        }
        AccountKey::Sandbox(id) => {
            crate::agy_sandbox::validate_id(id)?;
            if !crate::agy_sandbox::is_supported() {
                return Err(crate::agy_sandbox::LINUX_ONLY_ERR.to_string());
            }
            match store::get_agy_sandbox_account(id)? {
                None => return Err("Không tìm thấy tài khoản sandbox".into()),
                Some(acc) if !acc.enabled => return Err("Tài khoản sandbox đang bị tắt".into()),
                Some(_) => {}
            }
            let client = hub::account_fresh_client_for(account, LIMIT_REFRESH_EVERY)?;
            let status = hub_user_status(&client)?;
            if !status.logged_in {
                return Err("Tài khoản sandbox agy chưa đăng nhập".into());
            }
            if let Some(info) = hub_verification(&client)? {
                let msg = info.display_message();
                verification::set_for(account, info);
                if !status.email.is_empty() {
                    let _ = save_account_for(account, &status.email, &status.plan, &[]);
                }
                crate::scanner::clear_antigravity_quota_cache_for(account);
                return Err(msg);
            }
            if status.email.is_empty() {
                return Err("Chưa đọc được email tài khoản sandbox".into());
            }
            (client, status.email, status.plan)
        }
    };

    // Lần đầu (hoặc đổi tài khoản): ghi email và gói trước để màn Tài khoản hiện ngay, quota để trống.
    // Làm mới cùng tài khoản thì giữ quota cũ trong lúc hub khởi động lại, không xóa để tránh báo lỗi nhấp nháy.
    let same_account = snapshot_for(account).is_some_and(|a| a.email == email && a.plan == plan);
    if !same_account {
        save_account_for(account, &email, &plan, &[])?;
    }
    match crate::scanner::call_retrieve_user_quota_summary(&client) {
        Some(quota) => {
            verification::clear_for(account);
            save_account_for(account, &email, &plan, &quota)
        }
        None => {
            // Không dùng số cũ khi lấy được số mới thất bại: xóa quota để báo lỗi thay vì hiện con số sai
            save_account_for(account, &email, &plan, &[])?;
            if let Some(info) =
                verification::find_recent_in_logs_for(account, std::time::SystemTime::now(), None)
            {
                let msg = info.display_message();
                verification::set_for(account, info);
                crate::scanner::clear_antigravity_quota_cache_for(account);
                if account.is_main() {
                    crate::agy_auth::republish_logged_in();
                    crate::agy_auth::push_quotas();
                }
                return Err(msg);
            }
            Err("Hub chưa trả quota".into())
        }
    }
}

struct HubUserStatus {
    logged_in: bool,
    email: String,
    plan: String,
}

/// Đọc trạng thái đăng nhập, email và gói trực tiếp từ RPC `GetUserStatus` của hub.
fn hub_user_status(client: &HubClient) -> Result<HubUserStatus, String> {
    let v = client.call(
        "GetUserStatus",
        &serde_json::json!({}),
        Duration::from_secs(10),
    )?;
    let state = crate::agy_auth::acp::parse_hub_account_state(&v)?;
    let email = v
        .pointer("/userStatus/email")
        .and_then(serde_json::Value::as_str)
        .unwrap_or_default()
        .to_string();
    Ok(HubUserStatus {
        logged_in: state.logged_in,
        email,
        plan: state.tier,
    })
}

/// Email của tài khoản đang đăng nhập, từ `GetUserStatus` của hub
fn hub_email(client: &crate::agy_hub::HubClient) -> Option<String> {
    let v = client
        .call(
            "GetUserStatus",
            &serde_json::json!({}),
            Duration::from_secs(10),
        )
        .ok()?;
    v.pointer("/userStatus/email")
        .and_then(serde_json::Value::as_str)
        .filter(|e| !e.is_empty())
        .map(str::to_string)
}

/// Tài khoản có đang bị Google yêu cầu xác minh không, từ `GetAuthStatus` của hub
fn hub_verification(
    client: &crate::agy_hub::HubClient,
) -> Result<Option<AgyVerificationRequired>, String> {
    let v = client.call(
        "GetAuthStatus",
        &serde_json::json!({}),
        Duration::from_secs(10),
    )?;
    let Some(required) = v
        .pointer("/authResult/verificationRequired")
        .filter(|x| x.is_object())
    else {
        return Ok(None);
    };
    let url = required
        .get("verificationUrl")
        .and_then(serde_json::Value::as_str)
        .unwrap_or_default()
        .to_string();
    let message = v
        .pointer("/authResult/uiMessage")
        .and_then(serde_json::Value::as_str)
        .filter(|m| !m.is_empty())
        .unwrap_or("Tài khoản cần xác minh")
        .to_string();
    Ok(Some(AgyVerificationRequired {
        url,
        message,
        link_text: "Xác minh tài khoản".to_string(),
        detected_at: chrono::Utc::now().to_rfc3339(),
    }))
}

/// Kiểm tra xác minh qua hub (dùng khi không có URL từ lỗi của lượt chat)
fn probe_hub_verification_for(
    account: &AccountKey,
) -> Result<Option<AgyVerificationRequired>, String> {
    let client = login_hub_client_for(account)?;
    hub_verification(&client)
}

fn save_account_for(
    account: &AccountKey,
    email: &str,
    plan: &str,
    quota: &[ModelQuotaGroup],
) -> Result<(), String> {
    let quota_json = serde_json::to_string(quota).unwrap_or_else(|_| "[]".to_string());
    let ok = with_account_db(|conn| save_account_on(conn, account, email, plan, &quota_json).ok())
        .is_some();
    if !ok {
        return Err("Không ghi được thông tin tài khoản vào DB".into());
    }
    if let AccountKey::Sandbox(id) = account {
        let _ = store::update_agy_sandbox_identity(id, email, plan);
    }
    Ok(())
}

/// Đóng toàn bộ hub (Main và mọi tài khoản sandbox) khi server tắt (SIGTERM/Ctrl+C, nút Dừng, tray Thoát),
/// để không để lại tiến trình agy hay bwrap.
/// Chặn luồng tới ~2 giây mỗi hub: gọi từ `spawn_blocking` hoặc ngay trước khi thoát.
pub fn shutdown_hub() {
    hub::shutdown();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn account_key_parses_main_and_validates_sandbox_ids() {
        assert_eq!(AccountKey::from_account_id(None).unwrap(), AccountKey::Main);
        assert_eq!(
            AccountKey::from_account_id(Some("")).unwrap(),
            AccountKey::Main
        );
        assert_eq!(
            AccountKey::from_account_id(Some("  main  ")).unwrap(),
            AccountKey::Main
        );
        assert_eq!(
            AccountKey::from_account_id(Some("sb-work-1")).unwrap(),
            AccountKey::Sandbox("sb-work-1".into())
        );
        assert!(AccountKey::from_account_id(Some("../escape")).is_err());
        assert!(AccountKey::from_account_id(Some("INVALID")).is_err());
    }

    #[test]
    fn agy_account_schema_migration_preserves_main_and_supports_sandboxes() {
        let conn = Connection::open_in_memory().unwrap();
        // Dựng bảng cũ đúng hệt như trong `infra/store.rs`
        conn.execute_batch(
            "CREATE TABLE agy_account (
                 id INTEGER PRIMARY KEY CHECK (id = 1),
                 email TEXT NOT NULL,
                 plan TEXT NOT NULL,
                 quota_json TEXT NOT NULL,
                 updated_at TEXT NOT NULL
             );
             INSERT INTO agy_account (id, email, plan, quota_json, updated_at)
             VALUES (1, 'main@example.com', 'Google AI Pro', '[]', '2026-12-25T00:00:00Z');",
        )
        .unwrap();

        // Chạy migration 2 lần để bảo đảm idempotent
        ensure_agy_account_schema(&conn).unwrap();
        ensure_agy_account_schema(&conn).unwrap();

        // Dòng cũ giữ nguyên là Main
        let main_snap = load_account_on(&conn, &AccountKey::Main).expect("dòng Main còn nguyên");
        assert_eq!(main_snap.email, "main@example.com");
        assert_eq!(main_snap.plan, "Google AI Pro");

        // Ghi hai tài khoản sandbox song song, không đụng Main và không đụng nhau
        let sb1 = AccountKey::Sandbox("sb-1".into());
        let sb2 = AccountKey::Sandbox("sb-2".into());
        let q1 = r#"[{"displayName":"Gemini","description":"","buckets":[]}]"#;
        let q2 = r#"[{"displayName":"Claude","description":"","buckets":[]}]"#;
        save_account_on(&conn, &sb1, "sb1@example.com", "Plus", q1).unwrap();
        save_account_on(&conn, &sb2, "sb2@example.com", "Pro", q2).unwrap();

        let s1 = load_account_on(&conn, &sb1).unwrap();
        let s2 = load_account_on(&conn, &sb2).unwrap();
        assert_eq!(s1.email, "sb1@example.com");
        assert_eq!(s1.quota.len(), 1);
        assert_eq!(s1.quota[0].display_name, "Gemini");
        assert_eq!(s2.email, "sb2@example.com");
        assert_eq!(s2.quota[0].display_name, "Claude");

        // Kiểm tra tương thích ngược hoàn toàn với câu SQL của `infra/store.rs` (`WHERE id = 1` và `INSERT OR REPLACE ... id = 1`)
        let legacy_main: String = conn
            .query_row("SELECT email FROM agy_account WHERE id = 1", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(legacy_main, "main@example.com");
        conn.execute(
            "INSERT OR REPLACE INTO agy_account (id, email, plan, quota_json, updated_at)
             VALUES (1, 'main2@example.com', 'Ultra', '[]', '2026-12-26T00:00:00Z')",
            [],
        )
        .unwrap();
        assert_eq!(
            load_account_on(&conn, &AccountKey::Main).unwrap().email,
            "main2@example.com"
        );
        // Cập nhật Main không đụng tới sandbox
        assert_eq!(
            load_account_on(&conn, &sb1).unwrap().email,
            "sb1@example.com"
        );
        assert_eq!(
            load_account_on(&conn, &sb2).unwrap().email,
            "sb2@example.com"
        );

        // Xóa sb-1 chỉ xóa đúng dòng sb-1
        assert!(clear_account_on(&conn, &sb1));
        assert!(load_account_on(&conn, &sb1).is_none());
        assert!(load_account_on(&conn, &sb2).is_some());
        assert!(load_account_on(&conn, &AccountKey::Main).is_some());
    }

    #[test]
    fn force_refresh_flags_are_isolated_per_account() {
        let a = AccountKey::Sandbox(format!("force-a-{}", std::process::id()));
        let b = AccountKey::Sandbox(format!("force-b-{}", std::process::id()));
        assert!(!take_force(&a));
        assert!(!take_force(&b));
        request_refresh_for(&a);
        assert!(take_force(&a));
        assert!(!take_force(&a));
        assert!(!take_force(&b));
    }

    /// Chạy hub agy thật và đọc email, quota, trạng thái xác minh qua RPC (không ghi DB, không in email).
    /// Chạy: `cargo test live_ -- --ignored`
    #[test]
    #[ignore = "chạy hub agy thật"]
    fn live_hub_serves_email_quota_and_verification() {
        let client = hub::account_fresh_client_for(&AccountKey::Main, Duration::from_secs(300))
            .expect("khởi động hub");
        let email = hub_email(&client).expect("GetUserStatus có email");
        assert!(email.contains('@'));
        let quota = crate::scanner::call_retrieve_user_quota_summary(&client).expect("quota");
        eprintln!(
            "live quota groups: {:?}",
            quota
                .iter()
                .map(|g| g.display_name.clone())
                .collect::<Vec<_>>()
        );
        assert!(!quota.is_empty());
        let verification = hub_verification(&client).expect("GetAuthStatus");
        eprintln!("live verification required: {}", verification.is_some());
        hub::shutdown();
    }
}
