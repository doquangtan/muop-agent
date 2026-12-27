//! Đăng nhập / đăng xuất tài khoản Antigravity (agy).
//!
//! - Đăng nhập: server mở terminal SSH tới máy này chạy `agy` ([`open_login_terminal`]). Người dùng tự
//!   đăng nhập trong terminal đó (chọn Google OAuth, mở link, dán mã). Server theo dõi: hub báo đã có
//!   token thì thành công; agy thoát mà chưa có token thì thất bại ([`watch_login`]).
//! - Đăng xuất: gửi `logout` qua ACP (`acp::logout`), chờ ACP báo chưa đăng nhập.
//! - Trạng thái giữ trong [`CURRENT`] và đẩy cho client qua Socket.IO `agy:auth:update` mỗi khi đổi
//!   (xem [`socket`]). Client không cần hỏi lại theo chu kỳ.
//!
//! Các hàm trong module này chặn luồng (curl, SSH, chờ): API phải gọi qua `spawn_blocking`.

pub(crate) mod acp;
mod flow;
pub(crate) mod host;
mod rpc;
pub mod socket;
pub(crate) mod tui;

use crate::models::{AccountsStatus, AgyAuthEvent};
use base64::Engine;
use serde::Serialize;
use socketioxide::SocketIo;
use std::collections::BTreeMap;
use std::process::Command;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, MutexGuard, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

/// Độ dài tối đa của mã xác thực (hoặc URL callback) người dùng dán vào
const MAX_CODE_LEN: usize = 4096;
/// Thời gian tối đa cho một lần đăng nhập trong terminal
const LOGIN_TTL: Duration = Duration::from_secs(20 * 60);
/// Khoảng cách kiểm tra trạng thái khi terminal đăng nhập đang chạy
const LOGIN_POLL: Duration = Duration::from_secs(1);
/// Số lần tối đa tự chọn Google OAuth ở menu đăng nhập, và khoảng cách giữa các lần
const PICK_MAX: u32 = 3;
const PICK_GAP: Duration = Duration::from_secs(3);
/// Khoảng cách kiểm tra đăng nhập nền (không cần client hỏi): báo khi đăng nhập đổi.
/// Mỗi lần hỏi ACP (một tiến trình `agy acp`) nên để thưa hơn kiểm tra qua hub.
const STATUS_WATCH_EVERY: Duration = Duration::from_secs(30);

const EXITED_MSG: &str =
    "agy đã thoát trước khi đăng nhập. Chưa đăng nhập: bấm Đăng nhập bằng Google để thử lại.";
const AGY_EXITED_AFTER_TOKEN_MSG: &str = "agy đã thoát sau khi nhận mã mà chưa đăng nhập được.";
const EXPIRED_MSG: &str = "Phiên đăng nhập đã hết hạn. Bấm Đăng nhập bằng Google để thử lại.";

/// Socket.IO để phát `agy:auth:update`. Gắn một lần khi khởi tạo socket.
static IO: OnceLock<SocketIo> = OnceLock::new();

/// Khóa tài khoản agy dùng chung với `agy_account`: tài khoản chính (HOME thật) hoặc một tài khoản chạy trong
/// sandbox bwrap (HOME riêng, xem `agy_sandbox`). Mọi trạng thái đăng nhập giữ theo khóa này.
pub use crate::agy_account::AccountKey;

/// Khóa của tài khoản sandbox `id` (kiểm tra định dạng id, không kiểm tra tài khoản có trong DB).
/// Khác `AccountKey::from_account_id`: `"main"` và chuỗi rỗng bị từ chối thay vì thành `Main`.
pub fn sandbox_key(id: &str) -> Result<AccountKey, String> {
    crate::agy_sandbox::validate_id(id)?;
    if id == AccountKey::MAIN_DB_ID {
        return Err("Mã sandbox không được trùng tài khoản chính".to_string());
    }
    Ok(AccountKey::Sandbox(id.to_string()))
}

/// Trạng thái đăng nhập của MỘT tài khoản. Tài khoản chính nằm trong [`MAIN_SLOTS`], mỗi sandbox một bản
/// (tạo một lần theo id, sống tới hết tiến trình).
pub(crate) struct Slots {
    /// Trạng thái gần nhất, client kết nối sau vẫn nhận được ngay
    current: Mutex<Option<AgyAuthEvent>>,
    /// Nội dung (JSON) của event `agy:auth:update` đã phát gần nhất. Tách khỏi `current` vì `query` cũng ghi
    /// `current` mà không phát, nên so với `current` sẽ bỏ sót thay đổi.
    last_emitted: Mutex<Option<String>>,
    /// Terminal SSH đang chạy `agy` để đăng nhập (hoặc đồng ý điều khoản): (id phiên, id máy đã lưu)
    terminal: Mutex<Option<(String, i64)>>,
    /// URL Google OAuth lấy từ đầu ra của terminal đăng nhập (để client hiện và sao chép đủ link)
    url: Mutex<String>,
    /// Bước hiện tại của luồng đăng nhập (xem `flow.rs`): waiting_link, awaiting_token, verifying, awaiting_terms
    stage: Mutex<String>,
    /// Độ dài chữ terminal lúc gửi mã (None nếu chưa gửi). Chỉ xét chữ mới sau mốc này.
    submitted: Mutex<Option<usize>>,
    /// App vừa đăng xuất agy. Vòng kiểm tra nền không tự đăng nhập lại cho tới khi đăng nhập lại qua terminal.
    signed_out: AtomicBool,
    /// Trạng thái đăng nhập lần gần nhất đã xử lý (`None` = chưa có); chỉ tài khoản chính dùng để dừng hub
    last_login_state: Mutex<Option<bool>>,
}

impl Slots {
    const fn new() -> Self {
        Self {
            current: Mutex::new(None),
            last_emitted: Mutex::new(None),
            terminal: Mutex::new(None),
            url: Mutex::new(String::new()),
            stage: Mutex::new(String::new()),
            submitted: Mutex::new(None),
            signed_out: AtomicBool::new(false),
            last_login_state: Mutex::new(None),
        }
    }

    fn url(&'static self) -> MutexGuard<'static, String> {
        self.url.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn stage(&'static self) -> MutexGuard<'static, String> {
        self.stage.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn submitted(&'static self) -> MutexGuard<'static, Option<usize>> {
        self.submitted.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn terminal(&'static self) -> MutexGuard<'static, Option<(String, i64)>> {
        self.terminal.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Đặt lại mọi trạng thái của một lần đăng nhập
    fn reset_login(&'static self) {
        self.url().clear();
        self.stage().clear();
        *self.submitted() = None;
    }
}

static MAIN_SLOTS: Slots = Slots::new();
/// Trạng thái các tài khoản sandbox theo id
static SANDBOX_SLOTS: Mutex<BTreeMap<String, &'static Slots>> = Mutex::new(BTreeMap::new());

/// Trạng thái của tài khoản `key`. Sandbox lần đầu được tạo rồi giữ lại (rò một struct nhỏ cho mỗi id).
pub(crate) fn slots(key: &AccountKey) -> &'static Slots {
    match key {
        AccountKey::Main => &MAIN_SLOTS,
        AccountKey::Sandbox(id) => {
            let mut map = SANDBOX_SLOTS.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(found) = map.get(id) {
                return found;
            }
            let leaked: &'static Slots = Box::leak(Box::new(Slots::new()));
            map.insert(id.clone(), leaked);
            leaked
        }
    }
}

/// `agy:auth:update` của tài khoản sandbox: cùng JSON như [`AgyAuthEvent`] kèm `accountId`.
/// Event của tài khoản chính KHÔNG có `accountId` (client cũ không có trường này vẫn hiểu là tài khoản chính).
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AgyAccountAuthEvent {
    #[serde(flatten)]
    pub event: AgyAuthEvent,
    pub account_id: String,
}

/// Gắn `accountId` vào event của tài khoản sandbox `id`
pub fn account_event(id: &str, event: AgyAuthEvent) -> AgyAccountAuthEvent {
    AgyAccountAuthEvent {
        event,
        account_id: id.to_string(),
    }
}

/// Event lỗi nghiệp vụ (id sai, tài khoản không tồn tại...) cho route sandbox: HTTP vẫn 200, lỗi nằm trong `error`
pub fn account_error_event(id: &str, error: &str) -> AgyAccountAuthEvent {
    account_event(
        id,
        AgyAuthEvent {
            ok: false,
            phase: "failed".to_string(),
            logged_in: false,
            login_url: String::new(),
            login_stage: String::new(),
            error: error.to_string(),
            ssh_session_id: String::new(),
            ssh_host_id: 0,
            verification_url: String::new(),
            verification_message: String::new(),
        },
    )
}

/// Trạng thái gần nhất của mọi sandbox đã có trạng thái (gửi cho client mới kết nối)
pub fn sandbox_snapshots() -> Vec<AgyAccountAuthEvent> {
    let entries: Vec<(String, &'static Slots)> = SANDBOX_SLOTS
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .iter()
        .map(|(id, s)| (id.clone(), *s))
        .collect();
    entries
        .into_iter()
        .filter_map(|(id, s)| {
            let ev = s.current.lock().ok().and_then(|g| g.clone())?;
            Some(account_event(&id, ev))
        })
        .collect()
}

/// Kết luận của một lần đăng nhập trong terminal
enum Outcome {
    LoggedIn,
    Exited,
    Expired,
    /// agy in lỗi xác thực (nội dung lỗi)
    Failed(String),
}

/// Gắn Socket.IO để phát event. Gọi một lần khi khởi tạo socket.
pub fn init(io: SocketIo) {
    let _ = IO.set(io);
    if crate::infra::isolation::is_isolated() {
        return;
    }
    crate::agy_account::start();
    // TUI của lần chạy trước (server đã thoát) còn sót thì tắt đi
    host::cleanup_stale();
    // Kiểm tra đăng nhập nền: client không cần hỏi mới biết agy đã đăng nhập (màn Tài khoản, wizard)
    thread::spawn(|| loop {
        thread::sleep(STATUS_WATCH_EVERY);
        watch_status();
        watch_sandbox_statuses();
    });
}

/// Trạng thái gần nhất đã biết (idle nếu chưa có gì xảy ra), luôn kèm trạng thái xác minh mới nhất
pub fn current() -> AgyAuthEvent {
    current_for(&AccountKey::Main)
}

/// Như [`current`] cho tài khoản `key`. Thông tin xác minh tài khoản chỉ có ở tài khoản chính.
pub fn current_for(key: &AccountKey) -> AgyAuthEvent {
    let stored = slots(key).current.lock().ok().and_then(|g| g.clone());
    let mut ev = stored.unwrap_or_else(|| make_for(key, "idle", false, ""));
    let (v_url, v_msg) = current_verification_fields_for(key);
    ev.verification_url = v_url;
    ev.verification_message = v_msg;
    ev
}

/// Link và thông báo xác minh của đúng tài khoản `key` (Main hoặc sandbox; trạng thái cô lập theo tài khoản).
fn current_verification_fields_for(key: &AccountKey) -> (String, String) {
    match crate::agy_account::verification_required_for(key) {
        Some(v) => (v.url, v.message),
        None => (String::new(), String::new()),
    }
}

/// Dựng trạng thái tài khoản chính (dùng trong test; code chạy dùng [`make_for`])
#[cfg(test)]
fn make(phase: &str, logged_in: bool, error: &str) -> AgyAuthEvent {
    make_for(&AccountKey::Main, phase, logged_in, error)
}

fn make_for(key: &AccountKey, phase: &str, logged_in: bool, error: &str) -> AgyAuthEvent {
    let s = slots(key);
    let (ssh_session_id, ssh_host_id) = terminal_session_for(key).unwrap_or_default();
    let login_url = s.url().clone();
    let login_stage = s.stage().clone();
    let (verification_url, verification_message) = current_verification_fields_for(key);
    AgyAuthEvent {
        ok: !matches!(phase, "failed" | "expired"),
        phase: phase.to_string(),
        logged_in,
        login_url,
        login_stage,
        error: error.to_string(),
        ssh_session_id,
        ssh_host_id,
        verification_url,
        verification_message,
    }
}

// Truy cập trạng thái của tài khoản chính cho `rpc.rs` (đăng nhập qua hub chỉ có ở tài khoản chính)
fn login_url_slot() -> MutexGuard<'static, String> {
    MAIN_SLOTS.url()
}

fn login_stage_slot() -> MutexGuard<'static, String> {
    MAIN_SLOTS.stage()
}

/// Đặt lại mọi trạng thái của một lần đăng nhập (tài khoản chính)
fn reset_login_state() {
    MAIN_SLOTS.reset_login();
}

/// Đầu ra thô của terminal đăng nhập (kể cả phần đã in từ trước), None nếu phiên đã đóng
fn terminal_output(sid: &str) -> Option<Vec<u8>> {
    crate::ssh::terminal::attach(sid)
        .ok()
        .map(|info| info.buffer)
}

/// Phiên terminal đăng nhập đang được server giữ (có thể đã thoát, xem [`login_active_for`])
fn terminal_session_for(key: &AccountKey) -> Option<(String, i64)> {
    slots(key).terminal().clone()
}

/// Terminal SSH còn sống (agy chưa thoát)
fn terminal_alive(sid: &str) -> bool {
    crate::ssh::terminal::list()
        .iter()
        .any(|s| s.session_id == sid)
}

/// Tài khoản `key` đang có terminal đăng nhập còn sống. Trong lúc đó host không được mở thêm agy:
/// hub do `discover_hub` chọn là một hub bất kỳ, nên hai agy cùng chạy sẽ cho trạng thái sai.
pub(crate) fn login_active_for(key: &AccountKey) -> bool {
    terminal_session_for(key).is_some_and(|(sid, _)| terminal_alive(&sid))
}

/// Mở terminal chạy `agy` để người dùng tự đăng nhập (hoặc đồng ý điều khoản), rồi theo dõi tới khi đăng nhập
/// xong hoặc agy thoát. Đã có terminal còn sống thì dùng lại. Sandbox chạy `agy` bọc bwrap (HOME riêng của tài khoản).
fn open_login_terminal_for(key: &AccountKey) -> Result<(String, i64), String> {
    if let Some((sid, host_id)) = terminal_session_for(key) {
        if terminal_alive(&sid) {
            return Ok((sid, host_id));
        }
    }
    let (sid, host_id) = match key {
        AccountKey::Main => crate::setup::ssh::open_agy_terminal()?,
        AccountKey::Sandbox(id) => open_sandbox_agy_terminal(id)?,
    };
    let s = slots(key);
    *s.terminal() = Some((sid.clone(), host_id));
    s.reset_login();
    *s.stage() = "waiting_link".to_string();
    publish_for(key, "login_terminal", false, "");
    let started = Instant::now();
    let watch_sid = sid.clone();
    let watch_key = key.clone();
    thread::spawn(move || watch_login(&watch_key, &watch_sid, started));
    Ok((sid, host_id))
}

// ---------------------------------------------------------------------------------------------
// Sandbox: lệnh agy bọc bwrap
// ---------------------------------------------------------------------------------------------

/// Lệnh `agy <args>` chạy trong sandbox của tài khoản `id` (qua `agy_sandbox::wrap_command`, HOME riêng,
/// project vẫn đọc-ghi chung). Tạo thư mục profile nếu chưa có. Chưa đặt stdio.
/// Mọi lệnh agy của sandbox phải truyền `crate::chat::AGY_APP_DATA_ARG` trong `args`.
pub(crate) fn sandbox_agy_command(
    id: &str,
    args: &[&str],
    extra_env: &[(&str, &str)],
) -> Result<Command, String> {
    if !crate::agy_sandbox::is_supported() {
        return Err(crate::agy_sandbox::LINUX_ONLY_ERR.to_string());
    }
    let profile = crate::agy_sandbox::SandboxProfile::new(id)?;
    profile.ensure_dirs()?;
    let agy = crate::chat::agy_bin()?;
    crate::agy_sandbox::wrap_command(
        &profile,
        agy,
        args.iter().copied(),
        profile.host_home(),
        extra_env.iter().copied(),
    )
}

/// Chuyển một [`Command`] (đã `env_clear` + `envs`) thành (chương trình, đối số) để chạy trong PTY qua
/// `env -i K=V... <chương trình> <đối số>`. `ssh::terminal::open_local` tự dựng `Command` và kế thừa env của
/// server nên không giữ được môi trường sạch của bwrap; `env -i` dựng lại đúng môi trường đó trước khi `exec`.
fn pty_command(cmd: &Command) -> Result<(std::path::PathBuf, Vec<String>), String> {
    let env_bin = crate::infra::tools::resolve("env")
        .ok_or_else(|| crate::infra::tools::missing_message("env"))?;
    let mut vars: Vec<String> = cmd
        .get_envs()
        .filter_map(|(k, v)| v.map(|v| format!("{}={}", k.to_string_lossy(), v.to_string_lossy())))
        .collect();
    vars.sort();
    let mut args = vec!["-i".to_string()];
    args.extend(vars);
    args.push(cmd.get_program().to_string_lossy().into_owned());
    args.extend(cmd.get_args().map(|a| a.to_string_lossy().into_owned()));
    Ok((env_bin, args))
}

/// Mở terminal chạy `agy` trong sandbox của tài khoản `id` (cùng kiểu "SSH ảo" như tài khoản chính)
fn open_sandbox_agy_terminal(id: &str) -> Result<(String, i64), String> {
    let cmd = sandbox_agy_command(
        id,
        &[crate::chat::AGY_APP_DATA_ARG],
        &[("TERM", "xterm-256color")],
    )?;
    let (program, args) = pty_command(&cmd)?;
    let io = crate::setup::io().ok_or("server chưa sẵn sàng")?;
    let sid = crate::ssh::terminal::new_session_id();
    let arg_refs: Vec<&str> = args.iter().map(String::as_str).collect();
    crate::ssh::terminal::open_local(
        io,
        &sid,
        &program,
        &arg_refs,
        &[],
        crate::setup::ssh::LOGIN_TERMINAL_COLS,
        40,
        0,
        &format!("Agy sandbox ({id})"),
        None,
    )?;
    Ok((sid, 0))
}

/// Theo dõi terminal đăng nhập: hub báo đã có token thì thành công; agy thoát thì kiểm tra token rồi kết luận.
/// Tài khoản sandbox xác nhận bằng ACP trong cùng sandbox (không dùng hub).
fn watch_login(key: &AccountKey, sid: &str, started: Instant) {
    let s = slots(key);
    let mut picks: u32 = 0;
    let mut last_pick: Option<Instant> = None;
    let mut last_native: Option<Instant> = None;
    loop {
        thread::sleep(LOGIN_POLL);
        if !is_login_session_for(key, sid) {
            // Đã hủy, hoặc đã được thay bằng phiên khác
            return;
        }
        // Đọc đầu ra trước khi kiểm tra phiên: khi agy thoát, phiên bị gỡ và đầu ra không còn đọc được
        let Some(raw) = terminal_output(sid) else {
            // Phiên đã đóng (agy đã thoát). agy có thể thoát ngay sau khi đã xác thực, trước khi vẽ màn chat
            // (đã gặp: crash trong initAuth sau "Auth succeeded"). Token đã có trong nguồn lưu, nên hỏi
            // ACP (cùng nguồn mà terminal dùng) trước khi kết luận thất bại.
            if matches!(signed_in_for(key), Ok(true)) {
                return end_login(key, sid, Outcome::LoggedIn);
            }
            let outcome = if s.submitted().is_some() {
                Outcome::Failed(AGY_EXITED_AFTER_TOKEN_MSG.to_string())
            } else {
                Outcome::Exited
            };
            return end_login(key, sid, outcome);
        };
        let text = tui::strip_ansi(&raw);
        // Link chỉ có khi đang hiện trên màn hình: màn khác thay link thì xóa (client ẩn nút mở link và ô mã)
        let screen_url = tui::link_on_screen(&raw).unwrap_or_default();
        if set_login_url_for(key, &screen_url) && is_login_session_for(key, sid) {
            publish_for(key, "login_terminal", false, "");
        }
        let submitted = *s.submitted();
        // Đang ở menu đăng nhập, chưa có link: chọn Google OAuth (Enter, mục đang trỏ là mục đầu) thay người dùng.
        // Tối đa PICK_MAX lần, mỗi lần cách PICK_GAP, để không nhấn lặp khi menu vẫn còn sau một lần nhấn.
        if screen_url.is_empty()
            && submitted.is_none()
            && tui::google_menu_on_screen(&text)
            && picks < PICK_MAX
            && last_pick.is_none_or(|t| t.elapsed() >= PICK_GAP)
        {
            pick_google_oauth(sid);
            picks += 1;
            last_pick = Some(Instant::now());
        }
        // Tính trước: guard của `*_slot()` trong scrutinee của `match` sống tới hết `match`,
        // mà nhánh `Failed`/`Done` gọi `end_login` → `reset_login` lock lại cùng mutex → treo vĩnh viễn.
        let has_url = !s.url().is_empty();
        match flow::assess(&text, has_url, submitted) {
            flow::Stage::Failed(message) => {
                return end_login(key, sid, Outcome::Failed(message));
            }
            flow::Stage::Done => {
                // Cho agy ghi token vào keyring trước khi đóng terminal
                thread::sleep(Duration::from_secs(1));
                return end_login(key, sid, Outcome::LoggedIn);
            }
            stage => {
                // Đã gửi mã mà màn hình không khớp dấu hiệu nào (agy đã đăng nhập nhưng vẽ màn khác): hỏi ACP
                // native thay vì đoán chữ trên màn hình. Chưa đăng nhập thì ACP báo `Authentication required`.
                if submitted.is_some()
                    && last_native.is_none_or(|t| t.elapsed() >= NATIVE_CHECK_EVERY)
                {
                    last_native = Some(Instant::now());
                    if matches!(acp::account_state_for(key), Ok(st) if st.logged_in) {
                        thread::sleep(Duration::from_secs(1));
                        return end_login(key, sid, Outcome::LoggedIn);
                    }
                }
                set_stage_for(key, stage.name());
            }
        }
        if started.elapsed() >= LOGIN_TTL {
            return end_login(key, sid, Outcome::Expired);
        }
    }
}

/// Khoảng cách tối thiểu giữa hai lần hỏi ACP khi đang chờ xác thực (mỗi lần chạy một tiến trình `agy acp`)
const NATIVE_CHECK_EVERY: Duration = Duration::from_secs(3);

/// Nhấn Enter để chọn Google OAuth ở menu đăng nhập. Lỗi ghi thì để vòng sau thử lại.
fn pick_google_oauth(sid: &str) {
    let data = base64::engine::general_purpose::STANDARD.encode("\r");
    let _ = crate::ssh::terminal::write_input(sid, &data);
}

/// Đặt link đang hiện trên màn hình (tài khoản chính). Trả về true nếu đổi.
fn set_login_url(url: &str) -> bool {
    set_login_url_for(&AccountKey::Main, url)
}

fn set_login_url_for(key: &AccountKey, url: &str) -> bool {
    let mut slot = slots(key).url();
    if slot.as_str() == url {
        false
    } else {
        *slot = url.to_string();
        true
    }
}

/// Đổi bước đăng nhập và phát `login_terminal` (chỉ khi có thay đổi)
fn set_stage_for(key: &AccountKey, stage: &str) {
    let changed = {
        let mut slot = slots(key).stage();
        if slot.as_str() == stage {
            false
        } else {
            *slot = stage.to_string();
            true
        }
    };
    if changed && terminal_session_for(key).is_some() {
        publish_for(key, "login_terminal", false, "");
    }
}

pub(crate) fn is_login_session(sid: &str) -> bool {
    is_login_session_for(&AccountKey::Main, sid)
}

fn is_login_session_for(key: &AccountKey, sid: &str) -> bool {
    slots(key)
        .terminal()
        .as_ref()
        .is_some_and(|(cur, _)| cur == sid)
}

/// Bỏ phiên đăng nhập nếu vẫn là phiên `sid`. Trả về false nếu phiên đã bị thay hoặc hủy.
fn take_login(key: &AccountKey, sid: &str) -> bool {
    let s = slots(key);
    let mut slot = s.terminal();
    if slot.as_ref().is_some_and(|(cur, _)| cur == sid) {
        *slot = None;
        // Không gọi `reset_login` khi còn giữ `terminal` là an toàn: nó chỉ khóa url/stage/submitted
        s.reset_login();
        true
    } else {
        false
    }
}

/// Kết thúc một lần đăng nhập: đóng terminal (nếu còn) và phát kết quả
fn end_login(key: &AccountKey, sid: &str, outcome: Outcome) {
    if !take_login(key, sid) {
        return;
    }
    crate::ssh::terminal::close(sid);
    match outcome {
        Outcome::LoggedIn => {
            slots(key).signed_out.store(false, Ordering::SeqCst);
            match key {
                AccountKey::Main => {
                    // Watcher của tài khoản lấy email, gói và quota ngay sau khi đăng nhập xong
                    crate::agy_account::on_login_changed(true);
                    publish("logged_in", true, "");
                    sync_quotas();
                }
                AccountKey::Sandbox(_) => {
                    // Hub của tài khoản có thể đã chạy từ trước khi đăng nhập (chưa có token): dừng để dựng lại
                    // với token mới. Đây là đăng nhập do người dùng làm, nên không cần so với trạng thái trước.
                    crate::agy_account::on_login_changed_for(key, true);
                    // Ghi email/gói vào DB trước khi báo, để client tải lại danh sách thấy ngay
                    record_sandbox_identity(key);
                    publish_for(key, "logged_in", true, "");
                }
            }
        }
        Outcome::Exited => publish_for(key, "failed", false, EXITED_MSG),
        Outcome::Expired => publish_for(key, "expired", false, EXPIRED_MSG),
        Outcome::Failed(message) => publish_for(
            key,
            "failed",
            false,
            &format!("Xác thực thất bại: {message}. Bấm Đăng nhập bằng Google để thử lại."),
        ),
    }
}

/// Gửi mã xác thực (hoặc URL callback) người dùng dán vào app vào terminal đăng nhập đang chạy agy.
/// Trả về trạng thái hiện tại. Lỗi nhập (mã trống, có khoảng trắng, không có terminal...) nằm trong
/// `error` với `ok = false` và không đổi phase: terminal vẫn sống để nhập lại. Kết quả xác thực đến qua watcher.
pub fn submit_code(raw: &str) -> AgyAuthEvent {
    submit_code_for(&AccountKey::Main, raw)
}

pub fn submit_code_for(key: &AccountKey, raw: &str) -> AgyAuthEvent {
    let res = if key.is_main() && rpc::active() {
        rpc::submit(raw)
    } else {
        submit_inner(key, raw)
    };
    match res {
        Ok(()) => current_for(key),
        Err(e) => {
            let mut ev = current_for(key);
            ev.ok = false;
            ev.error = e;
            ev
        }
    }
}

fn submit_inner(key: &AccountKey, raw: &str) -> Result<(), String> {
    let code = raw.trim();
    if code.is_empty() {
        return Err("Thiếu mã xác thực.".into());
    }
    if code.len() > MAX_CODE_LEN {
        return Err("Mã xác thực quá dài.".into());
    }
    if code.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return Err("Mã xác thực không được chứa khoảng trắng hoặc ký tự điều khiển.".into());
    }
    let s = slots(key);
    let (sid, _) = terminal_session_for(key)
        .filter(|(sid, _)| terminal_alive(sid))
        .ok_or("Chưa có terminal đăng nhập đang mở. Bấm Đăng nhập bằng Google trước.")?;
    let stage_ok = s.stage().as_str() == "awaiting_token";
    if !stage_ok {
        return Err("Chưa đến bước nhập mã: hãy đợi agy hiển thị link đăng nhập.".into());
    }
    // Mốc: chữ đã có trước khi gửi, để sau này chỉ xét chữ agy in ra sau mã
    let mark = terminal_output(&sid)
        .map(|raw| tui::strip_ansi(&raw).len())
        .unwrap_or(0);
    // agy đọc dòng từ PTY: mã kèm "\r" là một lần Enter
    let data = base64::engine::general_purpose::STANDARD.encode(format!("{code}\r"));
    crate::ssh::terminal::write_input(&sid, &data)?;
    *s.submitted() = Some(mark);
    set_stage_for(key, "verifying");
    Ok(())
}

/// Hủy đăng nhập đang chờ: đóng terminal (agy thoát). Không có thì không làm gì.
pub fn cancel_login() {
    cancel_login_for(&AccountKey::Main);
}

pub fn cancel_login_for(key: &AccountKey) {
    if key.is_main() && rpc::active() {
        rpc::cancel();
        return;
    }
    let s = slots(key);
    let taken = s.terminal().take();
    s.reset_login();
    if let Some((sid, _)) = taken {
        crate::ssh::terminal::close(&sid);
        publish_for(key, "cancelled", false, "");
    }
}

/// Ghi trạng thái gần nhất mà không phát event
fn store_for(key: &AccountKey, ev: &AgyAuthEvent) {
    if let Ok(mut cur) = slots(key).current.lock() {
        *cur = Some(ev.clone());
    }
}

#[cfg(test)]
fn store(ev: &AgyAuthEvent) {
    store_for(&AccountKey::Main, ev);
}

/// Đổi trạng thái và phát `agy:auth:update` cho mọi client đang kết nối (luôn phát).
/// Các thay đổi trong luồng đăng nhập (link hiện/ẩn, bước, kết quả) dùng hàm này.
pub(crate) fn publish(phase: &str, logged_in: bool, error: &str) {
    publish_for(&AccountKey::Main, phase, logged_in, error);
}

fn publish_for(key: &AccountKey, phase: &str, logged_in: bool, error: &str) {
    emit(key, &make_for(key, phase, logged_in, error));
}

/// Như [`publish_for`] nhưng chỉ phát khi nội dung khác event đã phát gần nhất. Trả về true nếu đã phát.
/// Dùng cho kiểm tra định kỳ (`agy:auth:check`, vòng nền) để không gửi lặp cùng một trạng thái.
fn publish_if_changed_for(key: &AccountKey, phase: &str, logged_in: bool, error: &str) -> bool {
    let ev = make_for(key, phase, logged_in, error);
    let json = serde_json::to_string(&ev).unwrap_or_default();
    let changed = slots(key)
        .last_emitted
        .lock()
        .map(|last| last.as_deref() != Some(json.as_str()))
        .unwrap_or(true);
    if changed {
        emit(key, &ev);
    } else {
        store_for(key, &ev);
    }
    changed
}

#[cfg(test)]
fn publish_if_changed(phase: &str, logged_in: bool, error: &str) -> bool {
    publish_if_changed_for(&AccountKey::Main, phase, logged_in, error)
}

/// Trạng thái đăng nhập vừa đổi so với lần trước không. Lần đầu sau khi khởi động chỉ ghi nhận, không tính là đổi
/// (để hub được nhận lại từ lần chạy trước không bị dừng ngay). Chỉ tài khoản chính (dừng hub).
fn login_state_changed(logged_in: bool) -> bool {
    let mut last = MAIN_SLOTS
        .last_login_state
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let changed = matches!(*last, Some(prev) if prev != logged_in);
    *last = Some(logged_in);
    changed
}

/// Ghi trạng thái, nhớ nội dung đã phát và gửi cho mọi client
fn emit(key: &AccountKey, ev: &AgyAuthEvent) {
    emit_quiet(key, ev);
    if ev.phase == "logged_in" || ev.phase == "logged_out" {
        // Trạng thái đã đổi: bỏ cache hỏi tài khoản để lần hỏi sau đọc lại từ agy
        acp::invalidate_account_cache_for(key);
        // Hub, quota và danh sách model chỉ gắn với tài khoản chính; sandbox không đụng tới chúng
        if key.is_main() {
            // Chỉ khi tài khoản thật sự đổi: `on_login_changed` dừng hub, không được làm khi chỉ một trường khác đổi
            // (ví dụ lúc khởi động, hoặc đổi nội dung terminal), vì hub đang chạy lượt chat sẽ bị hủy.
            if login_state_changed(ev.logged_in) {
                crate::agy_account::on_login_changed(ev.logged_in);
            }
            push_models_after_account_change();
        } else if let AccountKey::Sandbox(id) = key {
            // Làm mới model của tài khoản rồi đẩy meta để menu cập nhật
            let id = id.clone();
            thread::spawn(move || {
                crate::scanner::reload_sandbox_agy_models(&id);
                push_meta_update();
            });
        }
    }
}

/// Phát `agy:auth:update` không kéo theo việc đổi tài khoản (dùng khi chỉ thông tin tài khoản đổi).
/// Tài khoản sandbox phát kèm `accountId`; tài khoản chính phát như cũ.
fn emit_quiet(key: &AccountKey, ev: &AgyAuthEvent) {
    store_for(key, ev);
    if let Ok(mut last) = slots(key).last_emitted.lock() {
        *last = serde_json::to_string(ev).ok();
    }
    let Some(io) = IO.get() else { return };
    let Some(ns) = io.of("/") else { return };
    match key {
        AccountKey::Main => {
            let _ = ns.emit("agy:auth:update", ev);
        }
        AccountKey::Sandbox(id) => {
            let _ = ns.emit("agy:auth:update", &account_event(id, ev.clone()));
        }
    }
}

/// Phát lại trạng thái đã đăng nhập để client tải lại thông tin tài khoản (email, gói, cần xác minh)
pub(crate) fn republish_logged_in() {
    let ev = current();
    if ev.logged_in {
        emit_quiet(&AccountKey::Main, &ev);
    }
}

/// Đẩy quota agy hiện tại cho mọi client (`quotas:update`), không mở host
pub(crate) fn push_quotas() {
    let Some(io) = IO.get() else { return };
    let snapshot = crate::scanner::quota_snapshot(false);
    if let (Ok(val), Some(ns)) = (serde_json::to_value(&snapshot), io.of("/")) {
        let _ = ns.emit("quotas:update", &val);
    }
}

/// Sau khi đăng nhập hoặc đăng xuất agy, tài khoản (và danh sách model) có thể đã đổi. Lấy lại danh sách model (ACP)
/// rồi phát `meta:update` cho mọi client. Nếu không, app chỉ nhận meta lúc kết nối và phải thoát mở lại mới thấy model mới.
fn push_models_after_account_change() {
    thread::spawn(|| {
        crate::scanner::reload_agy_models();
        push_meta_update();
    });
}

/// Phát `meta:update` (danh sách model, project...) cho mọi client. Chặn luồng khi quét phiên: gọi trong luồng nền.
pub fn push_meta_update() {
    let sessions = crate::scanner::scan_all_sessions(&std::collections::HashMap::new(), None, 500);
    let meta = crate::scanner::build_meta(&sessions);
    let Ok(val) = serde_json::to_value(&meta) else {
        return;
    };
    if let Some(io) = IO.get() {
        if let Some(ns) = io.of("/") {
            let _ = ns.emit("meta:update", &val);
        }
    }
}

/// Kiểm tra đăng nhập nền (vòng lặp trong [`init`]): phát `agy:auth:update` khi ACP cho thấy đã
/// đăng nhập mà server còn ghi là chưa (đăng nhập ở agy khác). Chỉ nâng lên `logged_in`, không hạ xuống:
/// watcher của terminal đăng nhập quản lý việc đăng xuất. Bỏ qua khi có terminal đăng nhập, khi đã đăng nhập,
/// hoặc khi app vừa đăng xuất (tránh tự đăng nhập lại).
fn watch_status() {
    watch_status_for(&AccountKey::Main);
}

/// Như [`watch_status`] cho từng tài khoản sandbox đã lưu trong DB (chỉ Linux có bwrap)
fn watch_sandbox_statuses() {
    if !crate::agy_sandbox::is_supported() || crate::agy_sandbox::bwrap_bin().is_err() {
        return;
    }
    let Ok(rows) = crate::infra::store::list_agy_sandbox_accounts() else {
        return;
    };
    for row in rows.into_iter().filter(|r| r.enabled) {
        if let Ok(key) = sandbox_key(&row.id) {
            watch_status_for(&key);
        }
    }
}

fn watch_status_for(key: &AccountKey) {
    if login_active_for(key)
        || current_for(key).logged_in
        || slots(key).signed_out.load(Ordering::SeqCst)
    {
        return;
    }
    // Chưa đăng nhập: làm mới danh sách model theo chu kỳ (lệnh này không cần đăng nhập vẫn in model)
    if key.is_main() {
        crate::scanner::reload_agy_models();
    }
    if !matches!(signed_in_for(key), Ok(true)) {
        return;
    }
    if !key.is_main() {
        record_sandbox_identity(key);
    }
    if publish_if_changed_for(key, "logged_in", true, "") && key.is_main() {
        // Vừa đăng nhập: tải lại quota của tài khoản mới
        sync_quotas();
    }
}

/// Đã đăng nhập agy hay chưa, hỏi qua ACP (cùng thư mục dữ liệu với chat).
/// Không hỏi hub: hub có thể giữ trạng thái cũ (đã gặp: `authResult: {}` khi tài khoản vẫn đăng nhập).
pub fn status() -> Result<bool, String> {
    signed_in_for(&AccountKey::Main)
}

/// Đã đăng nhập agy hay chưa, hỏi qua ACP (`session/list`, xem `acp.rs`). Không đọc log, không mở luồng OAuth.
fn signed_in_for(key: &AccountKey) -> Result<bool, String> {
    Ok(acp::account_state_for(key)?.logged_in)
}

/// Trạng thái đăng nhập: terminal đăng nhập đang chạy thì lấy từ terminal; không thì hỏi ACP (`agy acp`).
/// Không phát event: dùng cho client hỏi bằng `agy:auth:status`.
pub fn query() -> AgyAuthEvent {
    query_for(&AccountKey::Main)
}

pub fn query_for(key: &AccountKey) -> AgyAuthEvent {
    // Đăng nhập qua hub (RPC): trạng thái đã phát gần nhất, không hỏi lại
    if key.is_main() && rpc::active() {
        return current();
    }
    // Đang đăng nhập trong terminal: trạng thái lấy từ terminal (watcher). Không hỏi hub:
    // hub của agy đang đăng nhập có thể đang bận (OAuth) và làm lời gọi treo.
    if login_active_for(key) {
        let ev = make_for(key, "login_terminal", false, "");
        store_for(key, &ev);
        return ev;
    }
    let ev = match signed_in_for(key) {
        Ok(true) => make_for(key, "logged_in", true, ""),
        Ok(false) => make_for(key, "logged_out", false, ""),
        Err(e) => make_for(key, "failed", false, &e),
    };
    store_for(key, &ev);
    ev
}

/// Kiểm tra trạng thái đăng nhập agy (socket `agy:auth:check`, REST `POST /api/agy/auth/check`).
/// Khi terminal đăng nhập đang chạy và đã vào màn chat thì kết thúc luồng đăng nhập (như watcher).
/// Không thì trả trạng thái như `agy:auth:status` (`query`). Phát `agy:auth:update` khi trạng thái đổi.
pub fn check() -> AgyAuthEvent {
    check_for(&AccountKey::Main)
}

pub fn check_for(key: &AccountKey) -> AgyAuthEvent {
    if let Some((sid, _)) = terminal_session_for(key).filter(|(sid, _)| terminal_alive(sid)) {
        let in_chat =
            terminal_output(&sid).is_some_and(|raw| tui::chat_ready(&tui::strip_ansi(&raw)));
        if in_chat {
            // Cho agy ghi token vào keyring trước khi đóng terminal (như watcher)
            thread::sleep(Duration::from_secs(1));
            end_login(key, &sid, Outcome::LoggedIn);
            return current_for(key);
        }
    }
    let ev = query_for(key);
    // Client hỏi mỗi vài giây khi khung đăng nhập hiện: chỉ phát khi trạng thái đổi
    publish_if_changed_for(key, &ev.phase, ev.logged_in, &ev.error);
    current_for(key)
}

/// Đăng xuất agy qua ACP (`logout`).
/// Hủy terminal đăng nhập đang mở (nếu có). Chặn luồng: gọi qua `spawn_blocking`.
pub fn logout() -> Result<(), String> {
    logout_for(&AccountKey::Main)
}

pub fn logout_for(key: &AccountKey) -> Result<(), String> {
    cancel_login_for(key);
    let res = logout_inner(key);
    match &res {
        Ok(()) => {
            slots(key).signed_out.store(true, Ordering::SeqCst);
            match key {
                AccountKey::Main => {
                    crate::agy_account::clear_on_logout();
                    publish("logged_out", false, "");
                    sync_quotas();
                }
                AccountKey::Sandbox(id) => {
                    let _ = crate::infra::store::update_agy_sandbox_identity(id, "", "");
                    // Model của tài khoản đã đăng xuất không còn dùng được: bỏ khỏi menu
                    crate::scanner::forget_sandbox_agy_models(id);
                    publish_for(key, "logged_out", false, "");
                    thread::spawn(push_meta_update);
                }
            }
        }
        Err(e) => publish_for(key, "failed", matches!(signed_in_for(key), Ok(true)), e),
    }
    res
}

/// Thời gian tối đa chờ agy xóa token sau `logout` (ACP), và khoảng cách giữa hai lần kiểm tra
const LOGOUT_WAIT: Duration = Duration::from_secs(60);
const LOGOUT_CHECK_EVERY: Duration = Duration::from_secs(2);

/// Gọi `logout` qua ACP rồi chờ ACP báo chưa đăng nhập
fn logout_inner(key: &AccountKey) -> Result<(), String> {
    if matches!(signed_in_for(key), Ok(false)) {
        return Ok(());
    }
    acp::logout(key)?;
    let deadline = Instant::now() + LOGOUT_WAIT;
    loop {
        if matches!(signed_in_for(key), Ok(false)) {
            return Ok(());
        }
        if Instant::now() >= deadline {
            return Err("agy vẫn báo đã đăng nhập sau khi đăng xuất".into());
        }
        thread::sleep(LOGOUT_CHECK_EVERY);
    }
}

/// Bắt đầu đăng nhập: mở terminal SSH chạy `agy` để người dùng tự đăng nhập trong đó.
/// Kết quả đến qua `agy:auth:update` (xem [`watch_login`]).
pub fn begin_login() -> Result<(), String> {
    begin_login_for(&AccountKey::Main)
}

pub fn begin_login_for(key: &AccountKey) -> Result<(), String> {
    let res = begin_login_inner(key);
    if let Err(e) = &res {
        publish_for(key, "failed", matches!(signed_in_for(key), Ok(true)), e);
    }
    res
}

fn begin_login_inner(key: &AccountKey) -> Result<(), String> {
    if let AccountKey::Sandbox(id) = key {
        if !crate::agy_sandbox::is_supported() {
            return Err(crate::agy_sandbox::LINUX_ONLY_ERR.to_string());
        }
        match crate::infra::store::get_agy_sandbox_account(id) {
            Ok(Some(_)) => {}
            Ok(None) => return Err("Không tìm thấy tài khoản sandbox.".to_string()),
            Err(e) => return Err(e),
        }
    }
    if matches!(signed_in_for(key), Ok(true)) {
        return Err("Agy đang đăng nhập. Hãy đăng xuất trước khi đăng nhập lại.".to_string());
    }
    // Ưu tiên đăng nhập qua hub (không cần terminal), chỉ cho tài khoản chính. Lỗi thì rơi về terminal cũ.
    if key.is_main() {
        match rpc::start() {
            Ok(_) => return Ok(()),
            Err(e) => eprintln!("[AGY_AUTH] đăng nhập qua hub lỗi, dùng terminal: {e}"),
        }
    }
    open_login_terminal_for(key).map(|_| ())
}

/// Quên trạng thái của tài khoản sandbox khi xóa tài khoản: hủy đăng nhập đang chờ và bỏ cache ACP.
/// Không phát event. Gọi trước khi xóa thư mục profile.
#[allow(dead_code)]
pub fn forget_sandbox(id: &str) {
    let Ok(key) = sandbox_key(id) else {
        return;
    };
    let s = slots(&key);
    let taken = s.terminal().take();
    s.reset_login();
    if let Some((sid, _)) = taken {
        crate::ssh::terminal::close(&sid);
    }
    *s.current.lock().unwrap_or_else(|e| e.into_inner()) = None;
    *s.last_emitted.lock().unwrap_or_else(|e| e.into_inner()) = None;
    s.signed_out.store(false, Ordering::SeqCst);
    acp::invalidate_account_cache_for(&key);
}

// ---------------------------------------------------------------------------------------------
// Sandbox: email/gói của tài khoản sau khi đăng nhập
// ---------------------------------------------------------------------------------------------

/// Ghi email và gói của tài khoản sandbox vào bảng `agy_sandbox_account`. Gói lấy từ ACP trong sandbox
/// (`authenticate`); email đọc từ file token trong HOME riêng (best-effort). Không có email mới thì giữ email cũ.
fn record_sandbox_identity(key: &AccountKey) {
    let AccountKey::Sandbox(id) = key else { return };
    acp::invalidate_account_cache_for(key);
    let tier = acp::account_state_for(key)
        .map(|s| s.tier)
        .unwrap_or_default();
    let email = crate::agy_sandbox::SandboxProfile::new(id.clone())
        .map(|p| sandbox_email(&p.home_dir()))
        .unwrap_or_default();
    let prev = crate::infra::store::get_agy_sandbox_account(id)
        .ok()
        .flatten();
    let email = if email.is_empty() {
        prev.as_ref().map(|r| r.email.clone()).unwrap_or_default()
    } else {
        email
    };
    let tier = if tier.is_empty() {
        prev.as_ref().map(|r| r.plan.clone()).unwrap_or_default()
    } else {
        tier
    };
    let _ = crate::infra::store::update_agy_sandbox_identity(id, &email, &tier);
}

/// Email của tài khoản từ các file token trong HOME riêng (`.gemini`, `.config/antigravity`). Vị trí và định dạng
/// file token trong sandbox CHƯA kiểm chứng bằng đăng nhập thật: quét JSON có `id_token_email` hoặc `id_token` (JWT).
fn sandbox_email(home: &std::path::Path) -> String {
    for rel in [".gemini", ".config/antigravity"] {
        let mut found = Vec::new();
        collect_token_files(&home.join(rel), 4, &mut found);
        for path in found {
            let Ok(text) = std::fs::read_to_string(&path) else {
                continue;
            };
            if let Ok(v) = serde_json::from_str::<serde_json::Value>(&text) {
                if let Some(email) = email_from_value(&v) {
                    return email;
                }
            }
        }
    }
    String::new()
}

/// File nghi là token (tên có `oauth-token` hoặc `plugin-secrets`, nhỏ hơn 64 KiB), tối đa `depth` cấp thư mục
fn collect_token_files(dir: &std::path::Path, depth: u32, out: &mut Vec<std::path::PathBuf>) {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(meta) = entry.metadata() else { continue };
        if meta.is_dir() {
            if depth > 0 {
                collect_token_files(&path, depth - 1, out);
            }
        } else if meta.len() < 64 * 1024 {
            let name = entry.file_name().to_string_lossy().to_lowercase();
            if name.contains("oauth-token") || name.contains("plugin-secrets") {
                out.push(path);
            }
        }
    }
}

/// Tìm email trong JSON token: khóa `id_token_email`, hoặc payload của `id_token` (JWT). Duyệt đệ quy.
fn email_from_value(v: &serde_json::Value) -> Option<String> {
    match v {
        serde_json::Value::Object(map) => {
            if let Some(e) = map.get("id_token_email").and_then(|e| e.as_str()) {
                if e.contains('@') {
                    return Some(e.to_string());
                }
            }
            if let Some(e) = map
                .get("id_token")
                .and_then(|t| t.as_str())
                .and_then(jwt_email)
            {
                return Some(e);
            }
            map.values().find_map(email_from_value)
        }
        serde_json::Value::Array(items) => items.iter().find_map(email_from_value),
        _ => None,
    }
}

/// Email trong payload của một JWT (`header.payload.signature`, payload là base64url JSON có `email`)
fn jwt_email(jwt: &str) -> Option<String> {
    let payload = jwt.split('.').nth(1)?;
    let bytes = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(payload.trim_end_matches('='))
        .ok()?;
    let v: serde_json::Value = serde_json::from_slice(&bytes).ok()?;
    let email = v.get("email")?.as_str()?;
    email.contains('@').then(|| email.to_string())
}

/// Xóa quota cũ của Antigravity rồi đẩy quota hiện tại (`quotas:update`) cho mọi client.
/// Gọi sau khi đăng xuất (quota về rỗng) và sau khi đăng nhập xong (quota của tài khoản mới).
pub(crate) fn sync_quotas() {
    crate::scanner::clear_antigravity_quota_cache();
    push_quotas();
}

/// Trạng thái hai tài khoản (agy và Claude Code CLI) cho màn hình Tài khoản.
/// Gọi trong blocking thread (có curl tới hub).
pub fn accounts_status() -> AccountsStatus {
    // Trạng thái đã biết (watcher và sự kiện đăng nhập giữ nó luôn mới); chỉ hỏi agy khi chưa biết
    // Đã biết là đăng nhập thì tin trạng thái đã lưu; chưa biết hoặc đang báo chưa đăng nhập thì hỏi lại agy
    // (lúc khởi động trạng thái mặc định là chưa đăng nhập, không được hiện nhầm là đăng xuất)
    let agy_logged_in = current().logged_in || matches!(status(), Ok(true));
    // Email và gói lấy từ DB; DB chưa có thì yêu cầu watcher lấy ngay (không chờ nhịp kế tiếp)
    let (agy_email, agy_plan) = match (agy_logged_in, crate::agy_account::snapshot()) {
        (true, Some(snap)) => (snap.email, snap.plan),
        (true, None) => {
            crate::agy_account::request_refresh();
            (String::new(), String::new())
        }
        _ => (String::new(), String::new()),
    };
    let (claude_logged_in, claude_plan) = crate::claude::code::claude_account();
    AccountsStatus {
        agy_logged_in,
        agy_email,
        agy_plan,
        claude_logged_in,
        claude_plan,
    }
}

/// Test chạm vào trạng thái tài khoản chính (biến toàn cục) phải giữ khóa này để không giẫm lên nhau
#[cfg(test)]
static MAIN_TEST_LOCK: Mutex<()> = Mutex::new(());

#[cfg(test)]
mod publish_tests {
    use super::*;

    // Lần đầu chỉ ghi nhận; chỉ đổi đăng nhập mới báo "đổi" (không dừng hub khi chỉ nội dung khác đổi)
    #[test]
    fn login_state_change_ignores_first_observation_and_repeats() {
        *MAIN_SLOTS.last_login_state.lock().unwrap() = None;
        assert!(!login_state_changed(true));
        assert!(!login_state_changed(true));
        assert!(login_state_changed(false));
        assert!(!login_state_changed(false));
        assert!(login_state_changed(true));
    }

    // Một test duy nhất: `last_emitted` của tài khoản chính là biến toàn cục, test song song sẽ giẫm lên nhau
    #[test]
    fn publish_if_changed_skips_repeated_state_only() {
        let _g = MAIN_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        assert!(publish_if_changed("logged_out", false, ""));
        assert!(!publish_if_changed("logged_out", false, ""));
        // `query` ghi CURRENT mà không phát: lần kiểm tra sau vẫn phải phát vì khác event đã phát (logged_out)
        store(&make("logged_in", true, ""));
        assert!(publish_if_changed("logged_in", true, ""));
        assert!(!publish_if_changed("logged_in", true, ""));
    }
}

#[cfg(test)]
mod account_key_tests {
    use super::*;

    fn key(id: &str) -> AccountKey {
        sandbox_key(id).unwrap()
    }

    #[test]
    fn sandbox_key_validates_id() {
        assert!(sandbox_key("work-1").is_ok());
        assert!(sandbox_key("").is_err());
        assert!(sandbox_key("Work").is_err());
        assert!(sandbox_key("-a").is_err());
        assert_eq!(key("a1").sandbox_id(), Some("a1"));
        assert_eq!(AccountKey::Main.sandbox_id(), None);
        assert!(AccountKey::Main.is_main());
    }

    // Mỗi khóa một bộ trạng thái riêng, cùng khóa luôn trả cùng bộ
    #[test]
    fn slots_are_per_key_and_stable() {
        let (a, b) = (key("t4-slots-a"), key("t4-slots-b"));
        assert!(std::ptr::eq(slots(&a), slots(&a)));
        assert!(!std::ptr::eq(slots(&a), slots(&b)));
        assert!(!std::ptr::eq(slots(&a), slots(&AccountKey::Main)));
        assert!(std::ptr::eq(slots(&AccountKey::Main), &MAIN_SLOTS));
    }

    // Đăng nhập tài khoản A không đổi trạng thái của B hay của tài khoản chính
    #[test]
    fn login_state_of_one_account_does_not_leak_to_others() {
        let _g = MAIN_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let (a, b) = (key("t4-iso-a"), key("t4-iso-b"));
        let main_before = (
            MAIN_SLOTS.url().clone(),
            MAIN_SLOTS.stage().clone(),
            *MAIN_SLOTS.submitted(),
        );

        assert!(set_login_url_for(&a, "https://accounts.google.com/a"));
        *slots(&a).stage() = "awaiting_token".to_string();
        *slots(&a).submitted() = Some(7);
        slots(&a).signed_out.store(true, Ordering::SeqCst);
        *slots(&a).terminal() = Some(("sid-a".to_string(), 0));
        publish_for(&a, "login_terminal", false, "");

        assert_eq!(current_for(&a).phase, "login_terminal");
        assert_eq!(current_for(&a).login_url, "https://accounts.google.com/a");
        assert_eq!(current_for(&a).login_stage, "awaiting_token");
        assert_eq!(current_for(&a).ssh_session_id, "sid-a");
        // B không bị đổi
        assert_eq!(current_for(&b).phase, "idle");
        assert!(current_for(&b).login_url.is_empty());
        assert!(current_for(&b).ssh_session_id.is_empty());
        assert!(slots(&b).url().is_empty());
        assert!(slots(&b).submitted().is_none());
        assert!(!slots(&b).signed_out.load(Ordering::SeqCst));
        assert!(terminal_session_for(&b).is_none());
        assert!(!is_login_session_for(&b, "sid-a"));
        assert!(is_login_session_for(&a, "sid-a"));
        // Tài khoản chính không bị đổi
        assert_eq!(
            main_before,
            (
                MAIN_SLOTS.url().clone(),
                MAIN_SLOTS.stage().clone(),
                *MAIN_SLOTS.submitted()
            )
        );
        assert!(terminal_session_for(&AccountKey::Main).is_none_or(|(sid, _)| sid != "sid-a"));

        // Kết thúc phiên của A chỉ xóa trạng thái của A
        assert!(take_login(&a, "sid-a"));
        assert!(slots(&a).url().is_empty());
        assert!(!take_login(&b, "sid-a"));
    }

    // `publish_if_changed` theo từng khóa: lặp lại trên A không tính là "đổi", B vẫn phát lần đầu
    #[test]
    fn publish_if_changed_is_tracked_per_account() {
        let (a, b) = (key("t4-pub-a"), key("t4-pub-b"));
        assert!(publish_if_changed_for(&a, "logged_out", false, ""));
        assert!(!publish_if_changed_for(&a, "logged_out", false, ""));
        assert!(publish_if_changed_for(&b, "logged_out", false, ""));
        assert!(publish_if_changed_for(&a, "logged_in", true, ""));
        assert!(current_for(&a).logged_in);
        assert!(!current_for(&b).logged_in);
    }

    // Sandbox không có thông tin xác minh của tài khoản chính trong event
    #[test]
    fn sandbox_event_has_no_main_verification_fields() {
        let a = key("t4-verif-a");
        let ev = make_for(&a, "logged_out", false, "");
        assert!(ev.verification_url.is_empty());
        assert!(ev.verification_message.is_empty());
    }

    // Link xác minh của tài khoản sandbox hiện ở event của chính nó, không rò sang tài khoản khác
    #[test]
    fn sandbox_event_carries_its_own_verification_fields() {
        let a = key("t4-verif-own-a");
        let b = key("t4-verif-own-b");
        crate::agy_account::verification::set_for(
            &a,
            crate::agy_account::AgyVerificationRequired {
                url: "https://example.test/verify-a".into(),
                message: "cần xác minh A".into(),
                link_text: String::new(),
                detected_at: String::new(),
            },
        );
        let ev_a = make_for(&a, "logged_in", true, "");
        let ev_b = make_for(&b, "logged_in", true, "");
        assert_eq!(ev_a.verification_url, "https://example.test/verify-a");
        assert_eq!(ev_a.verification_message, "cần xác minh A");
        assert!(ev_b.verification_url.is_empty());
        assert!(make_for(&AccountKey::Main, "logged_in", true, "")
            .verification_url
            .is_empty());
        let _ = crate::agy_account::verification::clear_for(&a);
    }

    // Event sandbox có `accountId`; event tài khoản chính không có (client cũ vẫn hiểu là tài khoản chính)
    #[test]
    fn account_id_only_on_sandbox_events() {
        let main_json = serde_json::to_value(make("logged_out", false, "")).unwrap();
        assert!(main_json.get("accountId").is_none());
        assert_eq!(main_json["phase"], "logged_out");
        assert_eq!(main_json["loggedIn"], false);

        let sb = account_event("acc-1", make_for(&key("t4-json-a"), "logged_in", true, ""));
        let json = serde_json::to_value(&sb).unwrap();
        assert_eq!(json["accountId"], "acc-1");
        assert_eq!(json["phase"], "logged_in");
        assert_eq!(json["loggedIn"], true);
        assert!(json.get("sshSessionId").is_some());

        let err = serde_json::to_value(account_error_event("acc-2", "lỗi")).unwrap();
        assert_eq!(err["accountId"], "acc-2");
        assert_eq!(err["ok"], false);
        assert_eq!(err["error"], "lỗi");
    }

    // Tài khoản chính: `current()` và `current_for(Main)` là một
    #[test]
    fn main_wrappers_use_main_slots() {
        let _g = MAIN_TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        *MAIN_SLOTS.url() = "https://example.test/main".to_string();
        assert_eq!(login_url_slot().as_str(), "https://example.test/main");
        assert_eq!(
            current_for(&AccountKey::Main).login_url,
            current().login_url
        );
        reset_login_state();
        assert!(MAIN_SLOTS.url().is_empty());
        assert!(set_login_url("x"));
        assert!(!set_login_url("x"));
        assert!(set_login_url(""));
    }

    // Snapshot cho client mới kết nối chỉ có sandbox đã có trạng thái, kèm accountId
    #[test]
    fn snapshots_list_sandboxes_with_state() {
        let a = key("t4-snap-a");
        publish_for(&a, "logged_out", false, "");
        let found = sandbox_snapshots()
            .into_iter()
            .find(|e| e.account_id == "t4-snap-a")
            .expect("có snapshot");
        assert_eq!(found.event.phase, "logged_out");
        assert!(sandbox_snapshots()
            .iter()
            .all(|e| e.account_id != "t4-snap-never-used"));
    }

    #[test]
    fn pty_command_rebuilds_clean_env_with_env_i() {
        if crate::infra::tools::resolve("env").is_none() {
            return;
        }
        let mut cmd = Command::new("/opt/bin/bwrap");
        cmd.env_clear()
            .env("HOME", "/home/u")
            .env("AGY_X", "1")
            .args([
                "--die-with-parent",
                "--",
                "/opt/bin/agy",
                "--app_data_dir=antigravity",
            ]);
        let (_, args) = pty_command(&cmd).unwrap();
        assert_eq!(
            args,
            [
                "-i",
                "AGY_X=1",
                "HOME=/home/u",
                "/opt/bin/bwrap",
                "--die-with-parent",
                "--",
                "/opt/bin/agy",
                "--app_data_dir=antigravity"
            ]
        );
    }

    #[test]
    fn email_is_read_from_token_json() {
        // JWT payload {"email":"a@b.c"}
        let payload =
            base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(r#"{"email":"a@b.c"}"#);
        let jwt = format!("h.{payload}.s");
        assert_eq!(jwt_email(&jwt).as_deref(), Some("a@b.c"));
        assert_eq!(jwt_email("not-a-jwt"), None);
        let v = serde_json::json!({"token": {"id_token": jwt}});
        assert_eq!(email_from_value(&v).as_deref(), Some("a@b.c"));
        let v = serde_json::json!({"id_token_email": "x@y.z"});
        assert_eq!(email_from_value(&v).as_deref(), Some("x@y.z"));
        assert_eq!(email_from_value(&serde_json::json!({"a": 1})), None);
    }
}
