//! Tài khoản Codex (provider `codex:`) theo từng tài khoản: trạng thái, đăng nhập ChatGPT, đăng xuất,
//! và theo dõi nền.
//!
//! - Tài khoản chính (`None` / rỗng / `"main"`): dùng `codex::shared()` như cũ (`accountId` rỗng).
//! - Tài khoản sandbox (`Some(id)`): dùng `codex::client_for(Some(id))`, trạng thái/URL/phase/model/quota
//!   tách biệt hoàn toàn trong map theo `Option<String>`.
//! - Khóa tuần tự đăng nhập OAuth: `account/login/start {type: "chatgpt"}` nghe cổng cố định
//!   `127.0.0.1:1455` (spike S2 §7), hai phiên cùng lúc sẽ cướp cổng và hủy ngầm phiên trước. Chỉ cho
//!   phép một phiên đăng nhập tại một thời điểm giữa Main và mọi tài khoản sandbox; phiên sau nhận lỗi
//!   tiếng Việt `"Đang có phiên đăng nhập khác..."` mà không đụng tới phiên đang chờ.
//! - Trạng thái đăng nhập chỉ dựa vào `account/read` (`account != null`), KHÔNG suy từ `model/list`.
//! - Bộ theo dõi nền nghe `codex::subscribe_all()` (mỗi sự kiện có `account: Option<String>`):
//!   `account/updated`, `account/login/completed`, `account/rateLimits/updated` chỉ cập nhật đúng tài khoản.
//! - Đăng nhập/đăng xuất sandbox không bao giờ ghi đè hay xóa model/quota Codex của Main.
//! - Không bao giờ ghi email người dùng ra log.

pub mod socket;

use crate::cli_sandbox::{self, CliKind};
use crate::codex::{self, CodexAccountEvent, CodexEvent, REQUEST_TIMEOUT};
use crate::infra::store;
use serde::Serialize;
use serde_json::{json, Value};
use socketioxide::SocketIo;
use std::collections::BTreeMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::{Mutex, MutexGuard, OnceLock};
use tokio::runtime::{Handle, RuntimeFlavor};
use tokio::sync::broadcast::error::RecvError;

/// Trạng thái đăng nhập Codex gửi cho client (socket `codex:auth:update`, REST `/api/codex/auth/*`).
/// Lỗi nghiệp vụ nằm trong `phase`/`error`; REST luôn trả HTTP 200.
#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct CodexAuthEvent {
    /// Id tài khoản sandbox (`""` = tài khoản chính Main)
    pub account_id: String,
    pub ok: bool,
    /// idle | logged_out | waiting_login | logged_in | cancelled | failed
    pub phase: String,
    pub logged_in: bool,
    pub email: String,
    pub plan_type: String,
    /// Link đăng nhập ChatGPT đang chờ trình duyệt (rỗng nếu không có)
    pub login_url: String,
    pub error: String,
}

/// Thông tin tài khoản từ `account/read`
#[derive(Debug, Clone, Default, PartialEq)]
pub struct AccountView {
    pub logged_in: bool,
    pub email: String,
    pub plan_type: String,
}

#[derive(Default)]
struct AccountState {
    current: Option<CodexAuthEvent>,
    /// `loginId` của lần đăng nhập đang chờ trình duyệt (rỗng nếu không có)
    login_id: String,
    login_url: String,
    /// Tăng mỗi lần hủy/đăng xuất/quên tài khoản để bỏ phản hồi `account/login/start` trễ
    login_gen: u64,
    /// Bộ nhớ đệm model/quota gần nhất của riêng tài khoản sandbox (không đụng Main)
    last_models: Option<Value>,
    last_rate_limits: Option<Value>,
}

#[derive(Default)]
struct State {
    accounts: BTreeMap<Option<String>, AccountState>,
    /// Tài khoản đang giữ khóa đăng nhập OAuth (`127.0.0.1:1455`):
    /// `None` = rảnh; `Some(None)` = Main; `Some(Some(id))` = sandbox `id`.
    active_login: Option<Option<String>>,
    /// `true` khi `start_login_for` đang chờ RPC (`account/read` hoặc `account/login/start`).
    login_in_flight: bool,
    /// Bộ đếm thế hệ toàn cục cho lần giữ khóa `active_login` hiện tại
    lock_gen: u64,
}

impl State {
    const fn new() -> Self {
        Self {
            accounts: BTreeMap::new(),
            active_login: None,
            login_in_flight: false,
            lock_gen: 0,
        }
    }

    /// Nhả khóa OAuth nếu đang thuộc về `key` (bỏ qua nếu đang do tài khoản khác giữ).
    fn release_login_lock(&mut self, key: &Option<String>, allow_during_in_flight: bool) {
        if self.active_login.as_ref() == Some(key)
            && (allow_during_in_flight || !self.login_in_flight)
        {
            self.active_login = None;
            if allow_during_in_flight {
                self.login_in_flight = false;
            }
            self.lock_gen = self.lock_gen.wrapping_add(1);
        }
    }
}

type BoxFut<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Trừu tượng hóa lệnh RPC, DB và scanner để test cô lập bằng CLI giả mà không chạm daemon/DB thật.
trait AuthBackend: Sync {
    fn account_exists(&self, id: &str) -> Result<bool, String>;
    fn account_label(&self, key: &Option<String>) -> String;
    fn account_read(&self, key: Option<&str>) -> BoxFut<'_, Result<Value, String>>;
    fn request(
        &self,
        key: Option<&str>,
        method: &'static str,
        params: Value,
    ) -> BoxFut<'_, Result<Value, String>>;
    fn model_list(&self, key: Option<&str>) -> BoxFut<'_, Result<Value, String>>;
    fn rate_limits_read(&self, key: Option<&str>) -> BoxFut<'_, Result<Value, String>>;
    fn on_main_login_ok(&self) -> BoxFut<'_, ()>;
    fn on_main_logout(&self);
    fn on_main_rate_limits(&self, params: &Value);
    fn emit_auth(&self, ev: &CodexAuthEvent);
    fn publish_main_quotas(&self) -> BoxFut<'_, ()>;
    fn is_account_running(&self, key: Option<&str>) -> bool;
}

struct RealBackend;

impl AuthBackend for RealBackend {
    fn account_exists(&self, id: &str) -> Result<bool, String> {
        store::get_cli_sandbox_account(CliKind::Codex.provider_key(), id)
            .map(|row| row.is_some())
            .map_err(|e| format!("Không kiểm tra được tài khoản Codex sandbox: {e}"))
    }

    fn account_label(&self, key: &Option<String>) -> String {
        match key {
            None => "tài khoản chính".to_string(),
            Some(id) => store::get_cli_sandbox_account(CliKind::Codex.provider_key(), id)
                .ok()
                .flatten()
                .map(|r| r.label.trim().to_string())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| id.clone()),
        }
    }

    fn account_read(&self, key: Option<&str>) -> BoxFut<'_, Result<Value, String>> {
        let client = codex::client_for(key);
        Box::pin(async move { client.account_read().await })
    }

    fn request(
        &self,
        key: Option<&str>,
        method: &'static str,
        params: Value,
    ) -> BoxFut<'_, Result<Value, String>> {
        let client = codex::client_for(key);
        Box::pin(async move { client.request(method, params, REQUEST_TIMEOUT).await })
    }

    fn model_list(&self, key: Option<&str>) -> BoxFut<'_, Result<Value, String>> {
        let client = codex::client_for(key);
        Box::pin(async move { client.model_list().await })
    }

    fn rate_limits_read(&self, key: Option<&str>) -> BoxFut<'_, Result<Value, String>> {
        let client = codex::client_for(key);
        Box::pin(async move { client.rate_limits_read().await })
    }

    fn on_main_login_ok(&self) -> BoxFut<'_, ()> {
        Box::pin(async {
            crate::scanner::reload_codex_models();
            let _ = crate::scanner::refresh_codex_quota().await;
            self.publish_main_quotas().await;
        })
    }

    fn on_main_logout(&self) {
        crate::scanner::clear_codex_models();
        crate::scanner::clear_codex_quota();
    }

    fn on_main_rate_limits(&self, params: &Value) {
        crate::scanner::set_codex_quota_from_notification(params);
    }

    fn emit_auth(&self, ev: &CodexAuthEvent) {
        if let Some(io) = IO.get() {
            if let Some(ns) = io.of("/") {
                let _ = ns.emit("codex:auth:update", ev);
            }
        }
    }

    fn publish_main_quotas(&self) -> BoxFut<'_, ()> {
        Box::pin(async {
            let payload = tokio::task::spawn_blocking(crate::scanner::quota_payload)
                .await
                .unwrap_or(Value::Null);
            if let Some(io) = IO.get() {
                if let Some(ns) = io.of("/") {
                    let _ = ns.emit("quotas:update", &payload);
                }
            }
        })
    }

    fn is_account_running(&self, key: Option<&str>) -> bool {
        codex::is_account_running(key)
    }
}

static STATE: Mutex<State> = Mutex::new(State::new());
/// Socket.IO để phát `codex:auth:update` và `quotas:update`
static IO: OnceLock<SocketIo> = OnceLock::new();
/// Runtime tokio của server, để gọi codex từ luồng đồng bộ (scanner, catalog)
static RUNTIME: OnceLock<Handle> = OnceLock::new();
static REAL_BACKEND: RealBackend = RealBackend;

fn lock_state(state: &Mutex<State>) -> MutexGuard<'_, State> {
    state.lock().unwrap_or_else(|e| e.into_inner())
}

/// Guard bảo đảm cờ `login_in_flight` và khóa `active_login` luôn được nhả khi thoát sớm hoặc panic.
struct LoginLockGuard<'a> {
    state: &'a Mutex<State>,
    key: Option<String>,
    lock_gen: u64,
    committed: bool,
}

impl Drop for LoginLockGuard<'_> {
    fn drop(&mut self) {
        let mut st = lock_state(self.state);
        if st.lock_gen != self.lock_gen || st.active_login.as_ref() != Some(&self.key) {
            return;
        }
        st.login_in_flight = false;
        if !self.committed {
            st.active_login = None;
            st.lock_gen = st.lock_gen.wrapping_add(1);
        }
    }
}

/// Chuẩn hóa tham số `account`: `None`, chuỗi rỗng hoặc `"main"` (không phân biệt hoa/thường)
/// đều quy về `None` (tài khoản chính Main).
pub fn normalize_account_id(raw: Option<&str>) -> Option<String> {
    codex::normalize_account(raw)
}

fn validate_account_with<B: AuthBackend>(
    backend: &B,
    account: Option<&str>,
) -> Result<Option<String>, String> {
    let Some(id) = normalize_account_id(account) else {
        return Ok(None);
    };
    cli_sandbox::validate_id(&id)?;
    if backend.account_exists(&id)? {
        Ok(Some(id))
    } else {
        Err("Không tìm thấy tài khoản Codex sandbox này.".to_string())
    }
}

/// Xác thực tham số tài khoản: `None`/rỗng/`"main"` hợp lệ (Main); sandbox phải đúng định dạng và tồn tại trong DB.
#[allow(dead_code)]
pub fn validate_account(account: Option<&str>) -> Result<Option<String>, String> {
    validate_account_with(&REAL_BACKEND, account)
}

/// Gắn Socket.IO và bộ theo dõi nền. Gọi một lần khi khởi tạo socket (trong runtime tokio).
pub fn init(io: SocketIo) {
    let _ = IO.set(io);
    if let Ok(handle) = Handle::try_current() {
        let _ = RUNTIME.set(handle.clone());
        spawn_watcher(&handle);
    }
}

/// Chạy một future của codex từ chỗ đồng bộ (scanner, catalog, bot). Dùng `block_in_place` trên luồng
/// worker của runtime đa luồng để không chặn luồng khác; ngoài runtime thì dùng handle đã lưu.
pub fn run_sync<F: Future>(fut: F) -> Result<F::Output, String> {
    if let Ok(handle) = Handle::try_current() {
        if handle.runtime_flavor() != RuntimeFlavor::MultiThread {
            return Err("runtime hiện tại không cho phép chờ đồng bộ".to_string());
        }
        return Ok(tokio::task::block_in_place(|| handle.block_on(fut)));
    }
    match RUNTIME.get() {
        Some(handle) => Ok(handle.block_on(fut)),
        None => Err("chưa có runtime để gọi codex".to_string()),
    }
}

/// Trạng thái gần nhất đã biết của tài khoản chính Main (`idle` nếu chưa có gì xảy ra)
pub fn current() -> CodexAuthEvent {
    current_for(None)
}

/// Trạng thái gần nhất đã biết của tài khoản `account` (`None` = Main).
pub fn current_for(account: Option<&str>) -> CodexAuthEvent {
    let key = normalize_account_id(account);
    let st = lock_state(&STATE);
    st.accounts
        .get(&key)
        .and_then(|entry| entry.current.clone())
        .unwrap_or_else(|| {
            make(
                key.as_deref(),
                "idle",
                false,
                &AccountView::default(),
                "",
                "",
            )
        })
}

/// Trạng thái gần nhất của mọi tài khoản sandbox đã có dữ liệu (đẩy khi socket vừa kết nối).
pub fn sandbox_snapshots() -> Vec<CodexAuthEvent> {
    let st = lock_state(&STATE);
    st.accounts
        .iter()
        .filter_map(|(key, entry)| {
            key.as_ref()?;
            entry.current.clone()
        })
        .collect()
}

/// Sự kiện lỗi gắn đúng `account` (không ghi vào state và không phát socket; dùng khi tham số không hợp lệ).
pub fn error_event(account: Option<&str>, error: &str) -> CodexAuthEvent {
    let key = normalize_account_id(account);
    make(
        key.as_deref(),
        "failed",
        false,
        &AccountView::default(),
        "",
        error,
    )
}

fn make(
    account_id: Option<&str>,
    phase: &str,
    logged_in: bool,
    account: &AccountView,
    login_url: &str,
    error: &str,
) -> CodexAuthEvent {
    CodexAuthEvent {
        account_id: account_id.unwrap_or("").to_string(),
        ok: phase != "failed",
        phase: phase.to_string(),
        logged_in,
        email: if logged_in {
            account.email.clone()
        } else {
            String::new()
        },
        plan_type: if logged_in {
            account.plan_type.clone()
        } else {
            String::new()
        },
        login_url: login_url.to_string(),
        error: error.to_string(),
    }
}

/// Ghi trạng thái của tài khoản `key` và phát `codex:auth:update` (kèm `accountId`) nếu nội dung đổi.
fn publish_with<B: AuthBackend>(
    state: &Mutex<State>,
    backend: &B,
    key: &Option<String>,
    ev: CodexAuthEvent,
) -> CodexAuthEvent {
    let changed = {
        let mut st = lock_state(state);
        let entry = st.accounts.entry(key.clone()).or_default();
        let changed = entry.current.as_ref() != Some(&ev);
        entry.current = Some(ev.clone());
        changed
    };
    if changed {
        backend.emit_auth(&ev);
    }
    ev
}

/// Xóa trạng thái auth/model/quota tạm và nhả khóa đăng nhập của tài khoản sandbox `id` khi xóa tài khoản.
/// Không bao giờ đụng tới tài khoản chính Main hoặc tài khoản sandbox khác.
#[allow(dead_code)]
pub fn forget_account(id: &str) {
    forget_account_in(&STATE, id);
}

fn forget_account_in(state: &Mutex<State>, id: &str) {
    let Some(id) = normalize_account_id(Some(id)) else {
        return;
    };
    let key = Some(id);
    let mut st = lock_state(state);
    st.accounts.remove(&key);
    st.release_login_lock(&key, true);
}

/// Đọc `account/read`: `account` là null khi chưa đăng nhập; có object là đã đăng nhập (ChatGPT hoặc API key)
pub fn parse_account(v: &Value) -> AccountView {
    match v.get("account").filter(|a| a.is_object()) {
        None => AccountView::default(),
        Some(a) => AccountView {
            logged_in: true,
            email: a["email"].as_str().unwrap_or_default().to_string(),
            plan_type: a["planType"].as_str().unwrap_or_default().to_string(),
        },
    }
}

/// Tài khoản Codex chính hiện tại từ app-server (khởi động tiến trình nếu chưa chạy)
pub async fn read_account() -> Result<AccountView, String> {
    read_account_for(None).await
}

/// Tài khoản Codex theo `account` (`None` = Main) từ `codex::client_for(account)`.
pub async fn read_account_for(account: Option<&str>) -> Result<AccountView, String> {
    read_account_with(&REAL_BACKEND, account).await
}

async fn read_account_with<B: AuthBackend>(
    backend: &B,
    account: Option<&str>,
) -> Result<AccountView, String> {
    let key = validate_account_with(backend, account)?;
    let v = backend.account_read(key.as_deref()).await?;
    Ok(parse_account(&v))
}

/// Đối soát trạng thái tài khoản chính từ `account/read` rồi đẩy `codex:auth:update` nếu đổi.
#[allow(dead_code)]
pub async fn refresh() -> CodexAuthEvent {
    refresh_for(None).await
}

/// Đối soát trạng thái theo tài khoản `account` (`None` = Main).
pub async fn refresh_for(account: Option<&str>) -> CodexAuthEvent {
    refresh_with(&STATE, &REAL_BACKEND, account).await
}

async fn refresh_with<B: AuthBackend>(
    state: &Mutex<State>,
    backend: &B,
    account: Option<&str>,
) -> CodexAuthEvent {
    let key = match validate_account_with(backend, account) {
        Ok(k) => k,
        Err(e) => return error_event(account, &e),
    };
    refresh_key_with(state, backend, &key).await
}

async fn refresh_key_with<B: AuthBackend>(
    state: &Mutex<State>,
    backend: &B,
    key: &Option<String>,
) -> CodexAuthEvent {
    let (pending, login_url) = {
        let st = lock_state(state);
        st.accounts
            .get(key)
            .map(|entry| (!entry.login_id.is_empty(), entry.login_url.clone()))
            .unwrap_or((false, String::new()))
    };
    let read_res = backend.account_read(key.as_deref()).await;
    match read_res.map(|v| parse_account(&v)) {
        Ok(acct) if acct.logged_in => {
            {
                let mut st = lock_state(state);
                let entry = st.accounts.entry(key.clone()).or_default();
                entry.login_id.clear();
                entry.login_url.clear();
                st.release_login_lock(key, false);
            }
            publish_with(
                state,
                backend,
                key,
                make(key.as_deref(), "logged_in", true, &acct, "", ""),
            )
        }
        Ok(acct) if pending => publish_with(
            state,
            backend,
            key,
            make(
                key.as_deref(),
                "waiting_login",
                false,
                &acct,
                &login_url,
                "",
            ),
        ),
        Ok(acct) => publish_with(
            state,
            backend,
            key,
            make(key.as_deref(), "logged_out", false, &acct, "", ""),
        ),
        Err(e) => publish_with(
            state,
            backend,
            key,
            make(
                key.as_deref(),
                "failed",
                false,
                &AccountView::default(),
                "",
                &format!("Không đọc được trạng thái Codex: {e}"),
            ),
        ),
    }
}

/// Trạng thái cho client hỏi bằng `codex:auth:status` / `GET /api/codex/auth/status` (Main)
pub async fn status() -> CodexAuthEvent {
    status_for(None).await
}

/// Trạng thái theo tài khoản `account` (`None` = Main).
pub async fn status_for(account: Option<&str>) -> CodexAuthEvent {
    refresh_for(account).await
}

/// Bắt đầu đăng nhập ChatGPT cho tài khoản chính Main.
#[allow(dead_code)]
pub async fn start_login() -> CodexAuthEvent {
    start_login_for(None).await
}

/// Bắt đầu đăng nhập ChatGPT cho tài khoản `account` (`None` = Main).
/// Khóa tuần tự giữa Main và mọi tài khoản sandbox vì cổng callback `127.0.0.1:1455` cố định.
pub async fn start_login_for(account: Option<&str>) -> CodexAuthEvent {
    start_login_with(&STATE, &REAL_BACKEND, account).await
}

async fn start_login_with<B: AuthBackend>(
    state: &Mutex<State>,
    backend: &B,
    account: Option<&str>,
) -> CodexAuthEvent {
    let key = match validate_account_with(backend, account) {
        Ok(k) => k,
        Err(e) => return error_event(account, &e),
    };

    // Giữ khóa cổng OAuth 1455 trước khi gọi RPC để hai yêu cầu đồng thời không đua nhau cướp cổng
    let (my_lock_gen, my_login_gen) = {
        let mut st = lock_state(state);
        if let Some(ref owner) = st.active_login {
            if owner != &key {
                let owner_label = backend.account_label(owner);
                drop(st);
                let msg = format!(
                    "Đang có phiên đăng nhập khác ({owner_label}), hãy hoàn tất hoặc hủy trước."
                );
                return publish_with(
                    state,
                    backend,
                    &key,
                    make(
                        key.as_deref(),
                        "failed",
                        false,
                        &AccountView::default(),
                        "",
                        &msg,
                    ),
                );
            }
            if st.login_in_flight {
                return make(
                    key.as_deref(),
                    "failed",
                    false,
                    &AccountView::default(),
                    "",
                    "Đang bắt đầu đăng nhập Codex, vui lòng chờ.",
                );
            }
            if let Some(entry) = st.accounts.get(&key) {
                if !entry.login_id.is_empty() && !entry.login_url.is_empty() {
                    let url = entry.login_url.clone();
                    drop(st);
                    return publish_with(
                        state,
                        backend,
                        &key,
                        make(
                            key.as_deref(),
                            "waiting_login",
                            false,
                            &AccountView::default(),
                            &url,
                            "",
                        ),
                    );
                }
            }
        }
        st.active_login = Some(key.clone());
        st.login_in_flight = true;
        st.lock_gen = st.lock_gen.wrapping_add(1);
        let lock_gen = st.lock_gen;
        let entry = st.accounts.entry(key.clone()).or_default();
        let login_gen = entry.login_gen;
        (lock_gen, login_gen)
    };

    let mut guard = LoginLockGuard {
        state,
        key: key.clone(),
        lock_gen: my_lock_gen,
        committed: false,
    };

    match backend
        .account_read(key.as_deref())
        .await
        .map(|v| parse_account(&v))
    {
        Ok(acct) if acct.logged_in => {
            {
                let mut st = lock_state(state);
                if let Some(entry) = st.accounts.get_mut(&key) {
                    entry.login_id.clear();
                    entry.login_url.clear();
                }
            }
            drop(guard);
            let mut ev = make(
                key.as_deref(),
                "logged_in",
                true,
                &acct,
                "",
                "Codex đã đăng nhập, không cần đăng nhập lại",
            );
            ev.ok = false;
            return publish_with(state, backend, &key, ev);
        }
        Ok(_) => {}
        Err(e) => {
            drop(guard);
            return publish_with(
                state,
                backend,
                &key,
                make(
                    key.as_deref(),
                    "failed",
                    false,
                    &AccountView::default(),
                    "",
                    &format!("Không bắt đầu được đăng nhập Codex: {e}"),
                ),
            );
        }
    }

    let res = backend
        .request(
            key.as_deref(),
            "account/login/start",
            json!({ "type": "chatgpt" }),
        )
        .await;
    match res {
        Ok(v) => {
            let url = v["authUrl"].as_str().unwrap_or_default().to_string();
            let login_id = v["loginId"].as_str().unwrap_or_default().to_string();
            if url.is_empty() || login_id.is_empty() {
                drop(guard);
                return publish_with(
                    state,
                    backend,
                    &key,
                    make(
                        key.as_deref(),
                        "failed",
                        false,
                        &AccountView::default(),
                        "",
                        "Codex không trả link đăng nhập",
                    ),
                );
            }
            let accepted = {
                let mut st = lock_state(state);
                let still_owns =
                    st.lock_gen == my_lock_gen && st.active_login.as_ref() == Some(&key);
                let same_gen = st
                    .accounts
                    .get(&key)
                    .is_some_and(|e| e.login_gen == my_login_gen);
                if still_owns && same_gen {
                    let entry = st.accounts.entry(key.clone()).or_default();
                    entry.login_id = login_id.clone();
                    entry.login_url = url.clone();
                    true
                } else {
                    false
                }
            };
            if !accepted {
                // Tài khoản đã bị hủy hoặc xóa trong lúc chờ RPC: dọn phiên mồ côi
                drop(guard);
                let _ = backend
                    .request(
                        key.as_deref(),
                        "account/login/cancel",
                        json!({ "loginId": login_id }),
                    )
                    .await;
                return make(
                    key.as_deref(),
                    "cancelled",
                    false,
                    &AccountView::default(),
                    "",
                    "",
                );
            }
            guard.committed = true;
            drop(guard);
            publish_with(
                state,
                backend,
                &key,
                make(
                    key.as_deref(),
                    "waiting_login",
                    false,
                    &AccountView::default(),
                    &url,
                    "",
                ),
            )
        }
        Err(e) => {
            drop(guard);
            publish_with(
                state,
                backend,
                &key,
                make(
                    key.as_deref(),
                    "failed",
                    false,
                    &AccountView::default(),
                    "",
                    &format!("Không bắt đầu được đăng nhập Codex: {e}"),
                ),
            )
        }
    }
}

/// Hủy lần đăng nhập đang chờ của tài khoản chính Main.
#[allow(dead_code)]
pub async fn cancel_login() -> CodexAuthEvent {
    cancel_login_for(None).await
}

/// Hủy lần đăng nhập đang chờ của tài khoản `account` (`None` = Main).
pub async fn cancel_login_for(account: Option<&str>) -> CodexAuthEvent {
    cancel_login_with(&STATE, &REAL_BACKEND, account).await
}

async fn cancel_login_with<B: AuthBackend>(
    state: &Mutex<State>,
    backend: &B,
    account: Option<&str>,
) -> CodexAuthEvent {
    let key = match validate_account_with(backend, account) {
        Ok(k) => k,
        Err(e) => return error_event(account, &e),
    };
    let login_id = {
        let mut st = lock_state(state);
        let id = if let Some(entry) = st.accounts.get_mut(&key) {
            entry.login_url.clear();
            entry.login_gen = entry.login_gen.wrapping_add(1);
            std::mem::take(&mut entry.login_id)
        } else {
            String::new()
        };
        st.release_login_lock(&key, true);
        id
    };
    if login_id.is_empty() {
        return refresh_key_with(state, backend, &key).await;
    }
    // `canceled` hoặc `notFound` đều nghĩa là không còn lần đăng nhập nào đang chờ
    match backend
        .request(
            key.as_deref(),
            "account/login/cancel",
            json!({ "loginId": login_id }),
        )
        .await
    {
        Ok(_) => publish_with(
            state,
            backend,
            &key,
            make(
                key.as_deref(),
                "cancelled",
                false,
                &AccountView::default(),
                "",
                "",
            ),
        ),
        Err(e) => publish_with(
            state,
            backend,
            &key,
            make(
                key.as_deref(),
                "failed",
                false,
                &AccountView::default(),
                "",
                &format!("Không hủy được đăng nhập Codex: {e}"),
            ),
        ),
    }
}

/// Đăng xuất tài khoản chính Main. Xóa danh sách model và quota Codex của Main.
#[allow(dead_code)]
pub async fn logout() -> CodexAuthEvent {
    logout_for(None).await
}

/// Đăng xuất tài khoản `account` (`None` = Main). Đăng xuất sandbox không xóa model/quota của Main.
pub async fn logout_for(account: Option<&str>) -> CodexAuthEvent {
    logout_with(&STATE, &REAL_BACKEND, account).await
}

async fn logout_with<B: AuthBackend>(
    state: &Mutex<State>,
    backend: &B,
    account: Option<&str>,
) -> CodexAuthEvent {
    let key = match validate_account_with(backend, account) {
        Ok(k) => k,
        Err(e) => return error_event(account, &e),
    };
    match backend
        .request(key.as_deref(), "account/logout", Value::Null)
        .await
    {
        Ok(_) => {
            {
                let mut st = lock_state(state);
                let entry = st.accounts.entry(key.clone()).or_default();
                entry.login_id.clear();
                entry.login_url.clear();
                entry.login_gen = entry.login_gen.wrapping_add(1);
                entry.last_models = None;
                entry.last_rate_limits = None;
                st.release_login_lock(&key, true);
            }
            if key.is_none() {
                backend.on_main_logout();
                backend.publish_main_quotas().await;
            }
            publish_with(
                state,
                backend,
                &key,
                make(
                    key.as_deref(),
                    "logged_out",
                    false,
                    &AccountView::default(),
                    "",
                    "",
                ),
            )
        }
        Err(e) => {
            let mut ev = refresh_key_with(state, backend, &key).await;
            ev.ok = false;
            ev.error = format!("Đăng xuất Codex thất bại: {e}");
            publish_with(state, backend, &key, ev)
        }
    }
}

/// Đẩy `quotas:update` với quota của mọi provider (Codex Main lấy từ cache, không gọi mạng)
#[allow(dead_code)]
pub async fn publish_quotas() {
    publish_quotas_for(None).await;
}

/// Đẩy `quotas:update` cho tài khoản `account` (không gọi mạng).
/// Tài khoản sandbox chưa nằm trong `QuotaSnapshot` chung của Main nên không ghi đè/phát nhầm quota Main.
#[allow(dead_code)]
pub async fn publish_quotas_for(account: Option<&str>) {
    if normalize_account_id(account).is_none() {
        REAL_BACKEND.publish_main_quotas().await;
    }
}

/// Theo dõi notification từ mọi app-server (Main lẫn sandbox). Chạy một lần khi khởi tạo.
fn spawn_watcher(handle: &Handle) {
    let mut rx = codex::subscribe_all();
    handle.spawn(async move {
        loop {
            match rx.recv().await {
                Ok(CodexAccountEvent {
                    account,
                    event: CodexEvent::Notification { method, params },
                }) => {
                    let key = normalize_account_id(account.as_deref());
                    on_notification_with(&STATE, &REAL_BACKEND, key, &method, &params).await;
                }
                Ok(CodexAccountEvent {
                    event: CodexEvent::ServerRequest { .. },
                    ..
                }) => {}
                Err(RecvError::Lagged(_)) => {
                    refresh_running_accounts(&STATE, &REAL_BACKEND).await;
                }
                Err(RecvError::Closed) => return,
            }
        }
    });
}

async fn refresh_running_accounts<B: AuthBackend>(state: &Mutex<State>, backend: &B) {
    let mut keys: Vec<Option<String>> = vec![None];
    {
        let st = lock_state(state);
        for key in st.accounts.keys() {
            if let Some(id) = key {
                if backend.is_account_running(Some(id)) {
                    keys.push(key.clone());
                }
            }
        }
    }
    for key in keys {
        refresh_key_with(state, backend, &key).await;
    }
}

async fn on_notification_with<B: AuthBackend>(
    state: &Mutex<State>,
    backend: &B,
    key: Option<String>,
    method: &str,
    params: &Value,
) {
    // Bỏ qua sự kiện của tài khoản sandbox đã bị xóa/không tồn tại để không dựng lại entry rác
    if let Some(id) = key.as_deref() {
        if !backend.account_exists(id).unwrap_or(false) {
            return;
        }
    }
    match method {
        "account/login/completed" => finish_login_with(state, backend, &key, params).await,
        "account/updated" => {
            refresh_key_with(state, backend, &key).await;
        }
        "account/rateLimits/updated" => {
            if key.is_none() {
                backend.on_main_rate_limits(params);
                backend.publish_main_quotas().await;
            } else {
                let mut st = lock_state(state);
                let entry = st.accounts.entry(key).or_default();
                entry.last_rate_limits = Some(params.clone());
            }
        }
        _ => {}
    }
}

/// Kết thúc đăng nhập theo notification của đúng tài khoản `key`.
/// Bỏ qua nếu `loginId` không phải lần đang chờ của tài khoản đó.
async fn finish_login_with<B: AuthBackend>(
    state: &Mutex<State>,
    backend: &B,
    key: &Option<String>,
    params: &Value,
) {
    let event_id = params["loginId"].as_str().unwrap_or_default();
    let accepted = {
        let mut st = lock_state(state);
        let pending_id = st
            .accounts
            .get(key)
            .map(|e| e.login_id.clone())
            .unwrap_or_default();
        if !pending_id.is_empty() && !event_id.is_empty() && event_id != pending_id {
            false
        } else if key.is_some() && pending_id.is_empty() && !st.accounts.contains_key(key) {
            false
        } else {
            if let Some(entry) = st.accounts.get_mut(key) {
                entry.login_id.clear();
                entry.login_url.clear();
            }
            st.release_login_lock(key, false);
            true
        }
    };
    if !accepted {
        return;
    }

    if params["success"].as_bool().unwrap_or(false) {
        let ev = refresh_key_with(state, backend, key).await;
        if ev.logged_in {
            if key.is_none() {
                backend.on_main_login_ok().await;
            } else {
                refresh_sandbox_assets_with(state, backend, key).await;
            }
        }
    } else {
        let reason = params["error"].as_str().filter(|s| !s.is_empty());
        publish_with(
            state,
            backend,
            key,
            make(
                key.as_deref(),
                "failed",
                false,
                &AccountView::default(),
                "",
                &format!(
                    "Đăng nhập Codex thất bại{}",
                    reason.map(|r| format!(": {r}")).unwrap_or_default()
                ),
            ),
        );
    }
}

/// Làm mới model và quota của CHÍNH tài khoản sandbox sau khi đăng nhập xong (không đụng Main).
async fn refresh_sandbox_assets_with<B: AuthBackend>(
    state: &Mutex<State>,
    backend: &B,
    key: &Option<String>,
) {
    let models = backend.model_list(key.as_deref()).await.ok();
    let limits = backend.rate_limits_read(key.as_deref()).await.ok();
    if models.is_none() && limits.is_none() {
        return;
    }
    let mut st = lock_state(state);
    if !st.accounts.contains_key(key) {
        return;
    }
    let entry = st.accounts.entry(key.clone()).or_default();
    if let Some(m) = models {
        entry.last_models = Some(m);
    }
    if let Some(l) = limits {
        entry.last_rate_limits = Some(l);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;
    use std::process::Stdio;
    use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
    use std::sync::Arc;
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    use tokio::process::{Child, ChildStdin, ChildStdout, Command};
    use tokio::sync::Mutex as AsyncMutex;

    /// Script Python giả lập `codex app-server` (JSONL stdio), cấu hình riêng cho từng tài khoản qua env.
    const FAKE_CODEX_PY: &str = r#"
import json, os, sys
acct_name = os.environ.get("FAKE_ACCT", "main")
logged_in = os.environ.get("FAKE_LOGGED_IN", "0") == "1"
email = os.environ.get("FAKE_EMAIL", "")
plan = os.environ.get("FAKE_PLAN", "plus")
counter = 0

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        msg = json.loads(line)
    except Exception:
        continue
    i = msg.get("id")
    m = msg.get("method")
    p = msg.get("params") or {}
    if m == "account/read":
        if logged_in:
            send({"id": i, "result": {"account": {"type": "chatgpt", "email": email, "planType": plan}}})
        else:
            send({"id": i, "result": {"account": None}})
    elif m == "account/login/start":
        counter += 1
        lid = f"login-{acct_name}-{counter}"
        url = f"https://auth.example/{acct_name}/{counter}"
        send({"id": i, "result": {"authUrl": url, "loginId": lid}})
    elif m == "account/login/cancel":
        send({"id": i, "result": {"status": "canceled"}})
    elif m == "account/logout":
        logged_in = False
        send({"id": i, "result": {}})
    elif m == "model/list":
        send({"id": i, "result": {"data": [{"id": f"gpt-{acct_name}"}]}})
    elif m == "account/rateLimits/read":
        send({"id": i, "result": {"rateLimits": {"planType": plan, "owner": acct_name}}})
    elif m == "test/set_logged_in":
        logged_in = bool(p.get("loggedIn", True))
        if "email" in p:
            email = p["email"]
        send({"id": i, "result": {"ok": True}})
    else:
        send({"id": i, "error": {"code": -32601, "message": f"unknown method: {m}"}})
"#;

    struct FakeCli {
        _child: Child,
        stdin: ChildStdin,
        stdout: BufReader<ChildStdout>,
        next_id: u64,
    }

    impl FakeCli {
        fn spawn(name: &str, logged_in: bool, email: &str, plan: &str) -> Self {
            let mut child = Command::new("python3")
                .arg("-u")
                .arg("-c")
                .arg(FAKE_CODEX_PY)
                .env("FAKE_ACCT", name)
                .env("FAKE_LOGGED_IN", if logged_in { "1" } else { "0" })
                .env("FAKE_EMAIL", email)
                .env("FAKE_PLAN", plan)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .kill_on_drop(true)
                .spawn()
                .expect("cần python3 để chạy CLI giả trong test");
            let stdin = child.stdin.take().unwrap();
            let stdout = BufReader::new(child.stdout.take().unwrap());
            Self {
                _child: child,
                stdin,
                stdout,
                next_id: 1,
            }
        }

        async fn call(&mut self, method: &str, params: Value) -> Result<Value, String> {
            let id = self.next_id;
            self.next_id += 1;
            let req = json!({ "id": id, "method": method, "params": params });
            let mut line = req.to_string();
            line.push('\n');
            self.stdin
                .write_all(line.as_bytes())
                .await
                .map_err(|e| e.to_string())?;
            self.stdin.flush().await.map_err(|e| e.to_string())?;

            let mut buf = String::new();
            let n = self
                .stdout
                .read_line(&mut buf)
                .await
                .map_err(|e| e.to_string())?;
            if n == 0 {
                return Err("CLI giả đã đóng".to_string());
            }
            let resp: Value = serde_json::from_str(&buf).map_err(|e| e.to_string())?;
            if let Some(err) = resp.get("error") {
                return Err(err["message"].as_str().unwrap_or("rpc error").to_string());
            }
            Ok(resp.get("result").cloned().unwrap_or(Value::Null))
        }
    }

    struct FakeBackend {
        labels: Mutex<HashMap<String, String>>,
        clients: Mutex<HashMap<Option<String>, Arc<AsyncMutex<FakeCli>>>>,
        emitted: Mutex<Vec<CodexAuthEvent>>,
        calls: Mutex<Vec<(Option<String>, String)>>,
        main_login_ok_count: AtomicUsize,
        main_logout_count: AtomicUsize,
        main_rate_limits: Mutex<Option<Value>>,
        main_quotas_published: AtomicUsize,
        seq: AtomicU64,
    }

    impl FakeBackend {
        fn new() -> Self {
            Self {
                labels: Mutex::new(HashMap::new()),
                clients: Mutex::new(HashMap::new()),
                emitted: Mutex::new(Vec::new()),
                calls: Mutex::new(Vec::new()),
                main_login_ok_count: AtomicUsize::new(0),
                main_logout_count: AtomicUsize::new(0),
                main_rate_limits: Mutex::new(None),
                main_quotas_published: AtomicUsize::new(0),
                seq: AtomicU64::new(0),
            }
        }

        fn add_account(&self, id: Option<&str>, label: &str, logged_in: bool, email: &str) {
            let key = normalize_account_id(id);
            let name = key.clone().unwrap_or_else(|| "main".to_string());
            if let Some(ref sb) = key {
                lock_or_recover(&self.labels).insert(sb.clone(), label.to_string());
            }
            let cli = FakeCli::spawn(&name, logged_in, email, "plus");
            lock_or_recover(&self.clients).insert(key, Arc::new(AsyncMutex::new(cli)));
        }

        fn get_cli(&self, key: Option<&str>) -> Result<Arc<AsyncMutex<FakeCli>>, String> {
            let norm = normalize_account_id(key);
            lock_or_recover(&self.clients)
                .get(&norm)
                .cloned()
                .ok_or_else(|| format!("không có CLI giả cho {norm:?}"))
        }

        async fn set_logged_in(&self, key: Option<&str>, logged_in: bool, email: &str) {
            let cli = self.get_cli(key).unwrap();
            let _ = cli
                .lock()
                .await
                .call(
                    "test/set_logged_in",
                    json!({ "loggedIn": logged_in, "email": email }),
                )
                .await
                .unwrap();
        }
    }

    fn lock_or_recover<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
        m.lock().unwrap_or_else(|e| e.into_inner())
    }

    impl AuthBackend for FakeBackend {
        fn account_exists(&self, id: &str) -> Result<bool, String> {
            Ok(lock_or_recover(&self.labels).contains_key(id))
        }

        fn account_label(&self, key: &Option<String>) -> String {
            match key {
                None => "tài khoản chính".to_string(),
                Some(id) => lock_or_recover(&self.labels)
                    .get(id)
                    .cloned()
                    .unwrap_or_else(|| id.clone()),
            }
        }

        fn account_read(&self, key: Option<&str>) -> BoxFut<'_, Result<Value, String>> {
            let norm = normalize_account_id(key);
            self.seq.fetch_add(1, Ordering::Relaxed);
            lock_or_recover(&self.calls).push((norm.clone(), "account/read".to_string()));
            let cli = self.get_cli(key);
            Box::pin(async move { cli?.lock().await.call("account/read", json!({})).await })
        }

        fn request(
            &self,
            key: Option<&str>,
            method: &'static str,
            params: Value,
        ) -> BoxFut<'_, Result<Value, String>> {
            let norm = normalize_account_id(key);
            lock_or_recover(&self.calls).push((norm, method.to_string()));
            let cli = self.get_cli(key);
            Box::pin(async move { cli?.lock().await.call(method, params).await })
        }

        fn model_list(&self, key: Option<&str>) -> BoxFut<'_, Result<Value, String>> {
            let norm = normalize_account_id(key);
            lock_or_recover(&self.calls).push((norm, "model/list".to_string()));
            let cli = self.get_cli(key);
            Box::pin(async move { cli?.lock().await.call("model/list", json!({})).await })
        }

        fn rate_limits_read(&self, key: Option<&str>) -> BoxFut<'_, Result<Value, String>> {
            let norm = normalize_account_id(key);
            lock_or_recover(&self.calls).push((norm, "account/rateLimits/read".to_string()));
            let cli = self.get_cli(key);
            Box::pin(async move {
                cli?.lock()
                    .await
                    .call("account/rateLimits/read", Value::Null)
                    .await
            })
        }

        fn on_main_login_ok(&self) -> BoxFut<'_, ()> {
            self.main_login_ok_count.fetch_add(1, Ordering::SeqCst);
            Box::pin(async {})
        }

        fn on_main_logout(&self) {
            self.main_logout_count.fetch_add(1, Ordering::SeqCst);
        }

        fn on_main_rate_limits(&self, params: &Value) {
            *lock_or_recover(&self.main_rate_limits) = Some(params.clone());
        }

        fn emit_auth(&self, ev: &CodexAuthEvent) {
            lock_or_recover(&self.emitted).push(ev.clone());
        }

        fn publish_main_quotas(&self) -> BoxFut<'_, ()> {
            self.main_quotas_published.fetch_add(1, Ordering::SeqCst);
            Box::pin(async {})
        }

        fn is_account_running(&self, key: Option<&str>) -> bool {
            let norm = normalize_account_id(key);
            lock_or_recover(&self.clients).contains_key(&norm)
        }
    }

    #[test]
    fn parse_account_reads_chatgpt_account() {
        let v = json!({
            "account": {"type": "chatgpt", "email": "a@b.c", "planType": "plus"},
            "requiresOpenaiAuth": true
        });
        let acct = parse_account(&v);
        assert!(acct.logged_in);
        assert_eq!(acct.email, "a@b.c");
        assert_eq!(acct.plan_type, "plus");
    }

    #[test]
    fn parse_account_null_is_logged_out() {
        let acct = parse_account(&json!({"account": null, "requiresOpenaiAuth": true}));
        assert_eq!(acct, AccountView::default());
        assert!(!parse_account(&json!({})).logged_in);
    }

    #[test]
    fn logged_out_event_hides_account_fields() {
        let acct = AccountView {
            logged_in: false,
            email: "x@y.z".into(),
            plan_type: "plus".into(),
        };
        let ev = make(Some("sb-0123456789ab"), "logged_out", false, &acct, "", "");
        assert_eq!(ev.account_id, "sb-0123456789ab");
        assert!(ev.email.is_empty());
        assert!(ev.plan_type.is_empty());
        assert!(ev.ok);
    }

    #[test]
    fn failed_phase_is_not_ok() {
        let ev = make(None, "failed", false, &AccountView::default(), "", "lỗi");
        assert_eq!(ev.account_id, "");
        assert!(!ev.ok);
        assert_eq!(ev.error, "lỗi");
    }

    #[test]
    fn event_serializes_account_id_in_camel_case() {
        let main_ev = make(
            None,
            "logged_in",
            true,
            &AccountView {
                logged_in: true,
                email: "main@example.com".into(),
                plan_type: "pro".into(),
            },
            "",
            "",
        );
        let main_json = serde_json::to_value(&main_ev).unwrap();
        assert_eq!(main_json["accountId"], "");
        assert_eq!(main_json["phase"], "logged_in");
        assert_eq!(main_json["loggedIn"], true);

        let sb_ev = make(
            Some("sb-abcdef012345"),
            "waiting_login",
            false,
            &AccountView::default(),
            "https://auth.example/sb/1",
            "",
        );
        let sb_json = serde_json::to_value(&sb_ev).unwrap();
        assert_eq!(sb_json["accountId"], "sb-abcdef012345");
        assert_eq!(sb_json["loginUrl"], "https://auth.example/sb/1");
    }

    #[test]
    fn normalize_and_validate_account_id() {
        let backend = FakeBackend::new();
        lock_or_recover(&backend.labels).insert("sb-111111111111".to_string(), "Work".to_string());

        assert_eq!(normalize_account_id(None), None);
        assert_eq!(normalize_account_id(Some("")), None);
        assert_eq!(normalize_account_id(Some("   ")), None);
        assert_eq!(normalize_account_id(Some("main")), None);
        assert_eq!(normalize_account_id(Some("MAIN")), None);
        assert_eq!(
            validate_account_with(&backend, Some("sb-111111111111")).unwrap(),
            Some("sb-111111111111".to_string())
        );
        assert!(validate_account_with(&backend, Some("../bad")).is_err());
        assert!(validate_account_with(&backend, Some("sb-999999999999"))
            .unwrap_err()
            .contains("Không tìm thấy tài khoản Codex sandbox"));
    }

    #[tokio::test]
    async fn concurrent_start_login_allows_only_one_and_does_not_mix_url_or_phase() {
        let state = Mutex::new(State::new());
        let backend = FakeBackend::new();
        let sb_a = "sb-aaaa00001111";
        let sb_b = "sb-bbbb00002222";
        backend.add_account(Some(sb_a), "A", false, "");
        backend.add_account(Some(sb_b), "B", false, "");

        let (ev_a, ev_b) = tokio::join!(
            start_login_with(&state, &backend, Some(sb_a)),
            start_login_with(&state, &backend, Some(sb_b)),
        );
        let (winner, loser) = if ev_a.ok {
            (&ev_a, &ev_b)
        } else {
            (&ev_b, &ev_a)
        };
        assert!(winner.ok);
        assert_eq!(winner.phase, "waiting_login");
        assert!(winner.login_url.contains(&winner.account_id));
        assert!(!loser.ok);
        assert_eq!(loser.phase, "failed");
        assert!(loser.login_url.is_empty());
        assert!(loser.error.contains("Đang có phiên đăng nhập khác"));
        assert_ne!(winner.account_id, loser.account_id);
    }

    #[tokio::test]
    async fn start_login_serializes_port_1455_and_preserves_first_account_state() {
        let state = Mutex::new(State::new());
        let backend = FakeBackend::new();
        let sb_a = "sb-aaaaaaaaaaaa";
        let sb_b = "sb-bbbbbbbbbbbb";
        backend.add_account(None, "Main", false, "");
        backend.add_account(Some(sb_a), "Work A", false, "");
        backend.add_account(Some(sb_b), "Work B", false, "");

        // Tài khoản A bắt đầu đăng nhập -> giữ khóa cổng 1455
        let ev_a = start_login_with(&state, &backend, Some(sb_a)).await;
        assert!(ev_a.ok);
        assert_eq!(ev_a.account_id, sb_a);
        assert_eq!(ev_a.phase, "waiting_login");
        assert!(ev_a.login_url.contains(sb_a));

        // Tài khoản B gọi đăng nhập cùng lúc -> bị từ chối với thông báo tiếng Việt, không gửi RPC login/start cho B
        let ev_b = start_login_with(&state, &backend, Some(sb_b)).await;
        assert!(!ev_b.ok);
        assert_eq!(ev_b.account_id, sb_b);
        assert_eq!(ev_b.phase, "failed");
        assert!(ev_b.login_url.is_empty());
        assert!(ev_b.error.contains("Đang có phiên đăng nhập khác"));
        assert!(ev_b.error.contains("Work A"));
        assert!(
            !lock_or_recover(&backend.calls)
                .iter()
                .any(|(acct, method)| acct.as_deref() == Some(sb_b)
                    && method == "account/login/start")
        );

        // Trạng thái và URL của A hoàn toàn nguyên vẹn
        let cur_a = {
            let st = lock_state(&state);
            st.accounts
                .get(&Some(sb_a.to_string()))
                .and_then(|e| e.current.clone())
                .unwrap()
        };
        assert_eq!(cur_a.phase, "waiting_login");
        assert_eq!(cur_a.login_url, ev_a.login_url);

        // Main gọi đăng nhập cũng bị chặn khi A đang chờ
        let ev_main = start_login_with(&state, &backend, None).await;
        assert!(!ev_main.ok);
        assert_eq!(ev_main.account_id, "");
        assert!(ev_main.error.contains("Đang có phiên đăng nhập khác"));

        // Hủy A -> nhả khóa cổng 1455 -> B đăng nhập được với URL riêng của B
        let cancel_a = cancel_login_with(&state, &backend, Some(sb_a)).await;
        assert_eq!(cancel_a.phase, "cancelled");
        assert_eq!(cancel_a.account_id, sb_a);

        let ev_b2 = start_login_with(&state, &backend, Some(sb_b)).await;
        assert!(ev_b2.ok);
        assert_eq!(ev_b2.account_id, sb_b);
        assert_eq!(ev_b2.phase, "waiting_login");
        assert!(ev_b2.login_url.contains(sb_b));
        assert_ne!(ev_b2.login_url, ev_a.login_url);
    }

    #[tokio::test]
    async fn notifications_and_logout_isolate_sandbox_from_main() {
        let state = Mutex::new(State::new());
        let backend = FakeBackend::new();
        let sb_id = "sb-123456789abc";
        backend.add_account(None, "Main", true, "main@example.com");
        backend.add_account(Some(sb_id), "Sandbox", false, "");

        // Main đã có trạng thái đăng nhập và quota
        let main_ev = refresh_with(&state, &backend, None).await;
        assert!(main_ev.logged_in);
        assert_eq!(main_ev.account_id, "");
        let main_quota = json!({ "rateLimits": { "owner": "main", "planType": "pro" } });
        on_notification_with(
            &state,
            &backend,
            None,
            "account/rateLimits/updated",
            &main_quota,
        )
        .await;

        // Sandbox bắt đầu đăng nhập
        let start_sb = start_login_with(&state, &backend, Some(sb_id)).await;
        assert_eq!(start_sb.phase, "waiting_login");
        assert_eq!(start_sb.account_id, sb_id);

        // Notification loginId sai bị bỏ qua (không đổi state sandbox hay nhả khóa)
        on_notification_with(
            &state,
            &backend,
            Some(sb_id.to_string()),
            "account/login/completed",
            &json!({ "loginId": "wrong-id", "success": true }),
        )
        .await;
        assert_eq!(
            lock_state(&state).active_login,
            Some(Some(sb_id.to_string()))
        );

        // Sandbox đăng nhập xong -> làm mới model/quota CỦA RIÊNG sandbox, KHÔNG đụng Main
        backend
            .set_logged_in(Some(sb_id), true, "sandbox@example.com")
            .await;
        on_notification_with(
            &state,
            &backend,
            Some(sb_id.to_string()),
            "account/login/completed",
            &json!({ "loginId": format!("login-{sb_id}-1"), "success": true }),
        )
        .await;

        assert_eq!(backend.main_login_ok_count.load(Ordering::SeqCst), 0);
        assert_eq!(lock_state(&state).active_login, None);
        {
            let st = lock_state(&state);
            let sb = st.accounts.get(&Some(sb_id.to_string())).unwrap();
            assert_eq!(sb.current.as_ref().unwrap().phase, "logged_in");
            assert_eq!(sb.current.as_ref().unwrap().account_id, sb_id);
            assert_eq!(
                sb.last_models.as_ref().unwrap()["data"][0]["id"],
                format!("gpt-{sb_id}")
            );
            assert_eq!(
                sb.last_rate_limits.as_ref().unwrap()["rateLimits"]["owner"],
                sb_id
            );
        }

        // Notification rateLimits/updated của sandbox KHÔNG ghi đè quota Main
        let sb_quota = json!({ "rateLimits": { "owner": sb_id, "planType": "plus" } });
        on_notification_with(
            &state,
            &backend,
            Some(sb_id.to_string()),
            "account/rateLimits/updated",
            &sb_quota,
        )
        .await;
        assert_eq!(
            *lock_or_recover(&backend.main_rate_limits),
            Some(main_quota.clone())
        );

        // Đăng xuất sandbox KHÔNG xóa model/quota hoặc trạng thái đăng nhập của Main
        let logout_sb = logout_with(&state, &backend, Some(sb_id)).await;
        assert!(logout_sb.ok);
        assert_eq!(logout_sb.phase, "logged_out");
        assert_eq!(logout_sb.account_id, sb_id);
        assert_eq!(backend.main_logout_count.load(Ordering::SeqCst), 0);
        assert_eq!(
            *lock_or_recover(&backend.main_rate_limits),
            Some(main_quota)
        );
        {
            let st = lock_state(&state);
            let main = st.accounts.get(&None).unwrap().current.as_ref().unwrap();
            assert!(main.logged_in);
            assert_eq!(main.email, "main@example.com");
            let sb = st.accounts.get(&Some(sb_id.to_string())).unwrap();
            assert!(sb.last_models.is_none());
            assert!(sb.last_rate_limits.is_none());
        }

        // Mọi event đã phát đều có đúng accountId
        assert!(lock_or_recover(&backend.emitted)
            .iter()
            .any(|e| e.account_id == sb_id && e.phase == "logged_in"));
    }

    #[tokio::test]
    async fn forget_account_removes_state_and_releases_login_lock() {
        let state = Mutex::new(State::new());
        let backend = FakeBackend::new();
        let sb_a = "sb-aaaaaaaa0001";
        let sb_b = "sb-bbbbbbbb0002";
        backend.add_account(None, "Main", true, "main@example.com");
        backend.add_account(Some(sb_a), "A", false, "");
        backend.add_account(Some(sb_b), "B", false, "");

        let _ = refresh_with(&state, &backend, None).await;
        let ev_a = start_login_with(&state, &backend, Some(sb_a)).await;
        assert_eq!(ev_a.phase, "waiting_login");

        // forget_account("main") hoặc "" là no-op
        forget_account_in(&state, "main");
        forget_account_in(&state, "");
        assert!(lock_state(&state).accounts.contains_key(&None));
        assert_eq!(
            lock_state(&state).active_login,
            Some(Some(sb_a.to_string()))
        );

        // Quên A -> xóa A, nhả khóa đăng nhập, không đụng Main
        forget_account_in(&state, sb_a);
        assert!(!lock_state(&state)
            .accounts
            .contains_key(&Some(sb_a.to_string())));
        assert!(lock_state(&state).accounts.contains_key(&None));
        assert_eq!(lock_state(&state).active_login, None);

        // B có thể đăng nhập ngay sau khi A bị xóa
        let ev_b = start_login_with(&state, &backend, Some(sb_b)).await;
        assert!(ev_b.ok);
        assert_eq!(ev_b.phase, "waiting_login");
        assert_eq!(ev_b.account_id, sb_b);
    }

    #[tokio::test]
    async fn deleted_sandbox_notification_does_not_resurrect_state() {
        let state = Mutex::new(State::new());
        let backend = FakeBackend::new();
        let gone = "sb-deadbeef0000";

        on_notification_with(
            &state,
            &backend,
            Some(gone.to_string()),
            "account/rateLimits/updated",
            &json!({ "rateLimits": { "owner": gone } }),
        )
        .await;
        on_notification_with(
            &state,
            &backend,
            Some(gone.to_string()),
            "account/login/completed",
            &json!({ "loginId": "x", "success": true }),
        )
        .await;

        assert!(lock_state(&state).accounts.is_empty());
        assert!(lock_or_recover(&backend.main_rate_limits).is_none());
    }
}
