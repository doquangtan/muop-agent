//! Phiên đăng nhập Claude Code CLI (`claude auth login`) theo từng tài khoản.
//!
//! Luồng:
//! 1. Chạy `claude auth login` trong PTY (với `BROWSER=echo`). Tài khoản sandbox bọc qua `bwrap`
//!    (`cli_sandbox::wrap_cli_command`) với HOME riêng.
//! 2. Đọc URL đăng nhập từ output (`https://claude.com/cai/oauth/authorize?...`).
//! 3. Người dùng mở link, đăng nhập tài khoản Anthropic, sao chép mã (hoặc URL trang callback).
//! 4. [`submit_for`] gửi mã vào PTY của đúng tài khoản qua stdin, theo dõi kết quả tới khi hoàn tất.
//!
//! Mỗi tài khoản (`None` = Main, `Some(id)` = sandbox) có phiên PTY, khóa thao tác và cache trạng thái
//! độc lập; nhiều tài khoản có thể đăng nhập song song không lẫn phiên/URL/mã.
//! Phiên không được hoàn tất trong [`SESSION_TTL`] sẽ bị hủy.

use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::{Read, Write};
use std::os::fd::{FromRawFd, OwnedFd};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread;
use std::time::{Duration, Instant};

use super::publish_for;
use crate::cli_sandbox::{self, CliKind};
use serde::{Deserialize, Serialize};
use serde_json::Value;

const COLS: u16 = 120;
const ROWS: u16 = 45;
/// Thời gian chờ link OAuth sau khi khởi chạy
const URL_WAIT: Duration = Duration::from_secs(30);
/// Thời gian chờ kết quả sau khi gửi mã
const RESULT_WAIT: Duration = Duration::from_secs(90);
/// Khoảng cách kiểm tra trạng thái CLI
const STATUS_CHECK: Duration = Duration::from_secs(1);
/// Phiên không hoàn tất trong khoảng này thì bị hủy
const SESSION_TTL: Duration = Duration::from_secs(20 * 60);
const POLL: Duration = Duration::from_millis(150);
/// Số byte output giữ lại để tìm link và thông báo
const OUTPUT_KEEP: usize = 512 * 1024;
const MAX_CODE_LEN: usize = 4096;

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ClaudeAuthInfo {
    pub logged_in: bool,
    pub email: String,
    pub subscription_type: String,
}

#[derive(Default)]
struct Output {
    buf: Vec<u8>,
    total: usize,
    closed: bool,
}

impl Output {
    fn since(&self, abs: usize) -> &[u8] {
        let start = self.total - self.buf.len();
        let from = abs.saturating_sub(start).min(self.buf.len());
        &self.buf[from..]
    }
}

struct Session {
    id: u64,
    child: Child,
    writer: File,
    out: Arc<Mutex<Output>>,
    login_url: String,
    /// Thư mục tạm cho tài khoản Main (`None` với sandbox vì `bwrap` dùng `--chdir $HOME`)
    dir: Option<PathBuf>,
}

impl Session {
    fn close(mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        if let Some(dir) = &self.dir {
            let _ = fs::remove_dir_all(dir);
        }
    }

    fn write(&mut self, s: &str) -> Result<(), String> {
        self.writer
            .write_all(s.as_bytes())
            .map_err(|e| format!("Không ghi được vào Claude CLI: {e}"))?;
        let _ = self.writer.flush();
        Ok(())
    }
}

static NEXT_ID: AtomicU64 = AtomicU64::new(1);
static SESSIONS: Mutex<BTreeMap<Option<String>, Session>> = Mutex::new(BTreeMap::new());
static OP_LOCKS: Mutex<BTreeMap<Option<String>, Arc<Mutex<()>>>> = Mutex::new(BTreeMap::new());

fn lock_sessions() -> MutexGuard<'static, BTreeMap<Option<String>, Session>> {
    SESSIONS.lock().unwrap_or_else(|e| e.into_inner())
}

fn op_lock_for(account: &Option<String>) -> Arc<Mutex<()>> {
    let mut map = OP_LOCKS.lock().unwrap_or_else(|e| e.into_inner());
    Arc::clone(
        map.entry(account.clone())
            .or_insert_with(|| Arc::new(Mutex::new(()))),
    )
}

fn account_key(account: Option<&str>) -> Option<String> {
    super::normalize_account_id(account)
}

fn is_closed(out: &Arc<Mutex<Output>>) -> bool {
    out.lock().map(|o| o.closed).unwrap_or(true)
}

fn total(out: &Arc<Mutex<Output>>) -> usize {
    out.lock().map(|o| o.total).unwrap_or(0)
}

fn snapshot_text(out: &Arc<Mutex<Output>>, from: usize) -> (String, bool) {
    match out.lock() {
        Ok(o) => (strip_ansi(o.since(from)), o.closed),
        Err(_) => (String::new(), true),
    }
}

/// Link đăng nhập đang chờ mã của tài khoản chính Main (nếu có phiên còn sống)
#[allow(dead_code)]
pub fn pending_url() -> Option<String> {
    pending_url_for(None)
}

/// Link đăng nhập đang chờ mã của tài khoản `account` (`None` = Main)
pub fn pending_url_for(account: Option<&str>) -> Option<String> {
    let key = account_key(account);
    let guard = lock_sessions();
    let session = guard.get(&key)?;
    if is_closed(&session.out) {
        return None;
    }
    Some(session.login_url.clone())
}

/// Khóa lưu trạng thái đăng nhập trong DB (`app_settings`) cho tài khoản chính Main.
/// Tài khoản sandbox dùng `claude_auth_status@<id>`.
const CLI_STATUS_KEY: &str = "claude_auth_status";
/// Sau thời gian này, watcher nền đọc lại từ CLI. Thay đổi đăng nhập bên ngoài app có độ trễ tối đa ~TTL.
const CLI_STATUS_TTL_MS: i64 = 30_000;

#[derive(Debug, Clone, Serialize, Deserialize)]
struct StoredAuth {
    checked_at_ms: i64,
    logged_in: bool,
    email: String,
    subscription_type: String,
}

static CLI_STATUS: Mutex<BTreeMap<Option<String>, StoredAuth>> = Mutex::new(BTreeMap::new());

fn status_key_for(account: Option<&str>) -> String {
    match account {
        Some(id) => format!("{CLI_STATUS_KEY}@{id}"),
        None => CLI_STATUS_KEY.to_string(),
    }
}

fn now_ms() -> i64 {
    chrono::Utc::now().timestamp_millis()
}

/// Trạng thái đã lưu của `account`: RAM trước, rồi DB (sau restart RAM trống).
fn stored_auth_for(account: &Option<String>) -> Option<StoredAuth> {
    if let Ok(guard) = CLI_STATUS.lock() {
        if let Some(s) = guard.get(account) {
            return Some(s.clone());
        }
    }
    let db_key = status_key_for(account.as_deref());
    let loaded: StoredAuth = crate::infra::store::get_app_setting(&db_key)
        .and_then(|raw| serde_json::from_str(&raw).ok())?;
    if let Ok(mut guard) = CLI_STATUS.lock() {
        guard.insert(account.clone(), loaded.clone());
    }
    Some(loaded)
}

/// Trạng thái đăng nhập của Claude CLI (tài khoản chính Main) từ dữ liệu đã lưu (không spawn CLI).
/// Chỉ spawn CLI khi chưa từng có dữ liệu nào.
pub fn cli_auth_status() -> Result<ClaudeAuthInfo, String> {
    cli_auth_status_for(None)
}

/// Trạng thái đăng nhập của Claude CLI theo tài khoản `account` (`None` = Main) từ cache RAM/DB.
pub fn cli_auth_status_for(account: Option<&str>) -> Result<ClaudeAuthInfo, String> {
    let key = account_key(account);
    match stored_auth_for(&key) {
        Some(s) => Ok(ClaudeAuthInfo {
            logged_in: s.logged_in,
            email: s.email,
            subscription_type: s.subscription_type,
        }),
        None => cli_auth_status_fresh_for(key.as_deref()),
    }
}

/// Đọc lại từ CLI (tài khoản chính Main) rồi lưu RAM và DB.
#[allow(dead_code)]
pub fn cli_auth_status_fresh() -> Result<ClaudeAuthInfo, String> {
    cli_auth_status_fresh_for(None)
}

/// Đọc lại từ CLI theo tài khoản `account` (`None` = Main) rồi lưu RAM và DB.
/// Lỗi không được lưu, để giữ dữ liệu cũ đúng nhất.
pub fn cli_auth_status_fresh_for(account: Option<&str>) -> Result<ClaudeAuthInfo, String> {
    let key = account_key(account);
    let info = cli_auth_status_uncached_for(key.as_deref())?;
    let stored = StoredAuth {
        checked_at_ms: now_ms(),
        logged_in: info.logged_in,
        email: info.email.clone(),
        subscription_type: info.subscription_type.clone(),
    };
    let db_key = status_key_for(key.as_deref());
    if let Ok(raw) = serde_json::to_string(&stored) {
        crate::infra::store::set_app_setting(&db_key, &raw);
    }
    if let Ok(mut guard) = CLI_STATUS.lock() {
        guard.insert(key, stored);
    }
    Ok(info)
}

/// Watcher nền (tài khoản chính Main): đọc lại từ CLI khi dữ liệu đã lưu quá `CLI_STATUS_TTL_MS`.
pub fn refresh_cli_auth_status_if_stale() {
    refresh_cli_auth_status_if_stale_for(None);
}

/// Watcher nền theo tài khoản: đọc lại từ CLI khi dữ liệu đã lưu quá `CLI_STATUS_TTL_MS` (hoặc chưa có).
pub fn refresh_cli_auth_status_if_stale_for(account: Option<&str>) {
    let key = account_key(account);
    let stale =
        stored_auth_for(&key).is_none_or(|s| now_ms() - s.checked_at_ms >= CLI_STATUS_TTL_MS);
    if stale {
        let _ = cli_auth_status_fresh_for(key.as_deref());
    }
}

/// Phân tích stdout của `claude auth status --json` (luôn parse bất kể exit code, vì khi chưa đăng nhập
/// CLI thoát mã 1 nhưng vẫn in JSON hợp lệ — spike S1 §1).
pub(crate) fn parse_cli_auth_status_json(stdout: &str) -> Option<ClaudeAuthInfo> {
    let (start, end) = (stdout.find('{')?, stdout.rfind('}')?);
    if end < start {
        return None;
    }
    let v = serde_json::from_str::<Value>(&stdout[start..=end]).ok()?;
    let logged_in = v.get("loggedIn").and_then(Value::as_bool).unwrap_or(false);
    let email = v
        .get("email")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let sub = v
        .get("subscriptionType")
        .or_else(|| v.get("planTier"))
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    Some(ClaudeAuthInfo {
        logged_in,
        email,
        subscription_type: sub,
    })
}

/// Dự phòng đọc credentials từ `<home>/.claude/.credentials.json` và `<home>/.claude.json`.
/// Với tài khoản sandbox, `home` PHẢI là HOME riêng của profile (tuyệt đối không dùng `$HOME` của server).
pub(crate) fn read_credentials_fallback_in(home: &Path) -> ClaudeAuthInfo {
    let cred_path = home.join(".claude/.credentials.json");
    if let Ok(raw) = fs::read_to_string(&cred_path) {
        if let Ok(v) = serde_json::from_str::<Value>(&raw) {
            if let Some(oauth) = v.get("claudeAiOauth") {
                if let Some(token) = oauth.get("accessToken").and_then(Value::as_str) {
                    if !token.is_empty() {
                        let sub = oauth
                            .get("subscriptionType")
                            .and_then(Value::as_str)
                            .unwrap_or("")
                            .to_string();
                        let mut email = String::new();
                        let claude_json_path = home.join(".claude.json");
                        if let Ok(c_raw) = fs::read_to_string(&claude_json_path) {
                            if let Ok(cv) = serde_json::from_str::<Value>(&c_raw) {
                                if let Some(e) = cv
                                    .pointer("/oauthAccount/emailAddress")
                                    .and_then(Value::as_str)
                                {
                                    email = e.to_string();
                                }
                            }
                        }
                        return ClaudeAuthInfo {
                            logged_in: true,
                            email,
                            subscription_type: sub,
                        };
                    }
                }
            }
        }
    }
    ClaudeAuthInfo::default()
}

/// Kiểm tra trạng thái xác thực hiện tại của Claude Code CLI (spawn CLI, không cache).
/// Với tài khoản sandbox, chạy qua `cli_sandbox::wrap_cli_command` và dự phòng đọc HOME riêng của profile.
fn cli_auth_status_uncached_for(account: Option<&str>) -> Result<ClaudeAuthInfo, String> {
    let bin = crate::claude::code::claude_bin()?;
    let (mut cmd, fallback_home) = match account {
        None => {
            let mut cmd = Command::new(&bin);
            cmd.args(["auth", "status", "--json"]);
            let home = std::env::var("HOME").ok().map(PathBuf::from);
            (cmd, home)
        }
        Some(id) => {
            let profile = cli_sandbox::profile_for(CliKind::Claude, id)?;
            let spec = cli_sandbox::spec_for_short_query(CliKind::Claude, &profile);
            let cmd = cli_sandbox::wrap_cli_command(
                CliKind::Claude,
                id,
                &bin,
                ["auth", "status", "--json"],
                &spec,
            )?;
            (cmd, Some(profile.home_dir().to_path_buf()))
        }
    };

    if let Ok(output) = cmd.output() {
        let stdout = String::from_utf8_lossy(&output.stdout);
        if let Some(info) = parse_cli_auth_status_json(&stdout) {
            return Ok(info);
        }
    }

    // Dự phòng: đọc credentials từ HOME tương ứng (Main: $HOME; Sandbox: HOME riêng của profile)
    match fallback_home {
        Some(home) => Ok(read_credentials_fallback_in(&home)),
        None => Ok(ClaudeAuthInfo::default()),
    }
}

/// Đăng xuất khỏi Claude CLI cho tài khoản `account` (`None` = Main)
pub fn cli_logout_for(account: Option<&str>) -> Result<(), String> {
    let bin = crate::claude::code::claude_bin()?;
    let mut cmd = match account {
        None => {
            let mut cmd = Command::new(&bin);
            cmd.args(["auth", "logout"]);
            cmd
        }
        Some(id) => {
            let profile = cli_sandbox::profile_for(CliKind::Claude, id)?;
            let spec = cli_sandbox::spec_for_short_query(CliKind::Claude, &profile);
            cli_sandbox::wrap_cli_command(CliKind::Claude, id, &bin, ["auth", "logout"], &spec)?
        }
    };

    let output = cmd
        .output()
        .map_err(|e| format!("Không chạy được lệnh đăng xuất claude: {e}"))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!("Lỗi khi đăng xuất claude: {stderr}"));
    }
    Ok(())
}

/// Bắt đầu đăng nhập và trả về link OAuth cho tài khoản `account` (`None` = Main)
pub fn start_for(account: Option<&str>) -> Result<String, String> {
    let key = account_key(account);
    let op_mutex = op_lock_for(&key);
    let _op = op_mutex.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(url) = pending_url_for(key.as_deref()) {
        return Ok(url);
    }
    let stale = {
        let mut guard = lock_sessions();
        if guard.get(&key).is_some_and(|s| is_closed(&s.out)) {
            guard.remove(&key)
        } else {
            None
        }
    };
    if let Some(stale) = stale {
        stale.close();
    }

    let mut session = spawn_tui_for(key.as_deref())?;
    if let Err(e) = prepare_url(&mut session) {
        session.close();
        return Err(e);
    }
    let url = session.login_url.clone();
    let id = session.id;
    let prev = lock_sessions().insert(key.clone(), session);
    if let Some(prev) = prev {
        prev.close();
    }
    schedule_expiry(key, id);
    Ok(url)
}

/// Gửi mã xác thực vào phiên PTY đang chờ của đúng tài khoản `account` (`None` = Main)
pub fn submit_for(account: Option<&str>, raw_code: &str) -> Result<(), String> {
    let key = account_key(account);
    let op_mutex = op_lock_for(&key);
    let _op = op_mutex.lock().unwrap_or_else(|e| e.into_inner());
    let code = validate_code(raw_code)?;
    let Some(mut session) = lock_sessions().remove(&key) else {
        return Err("Chưa có phiên đăng nhập đang chờ. Hãy bấm đăng nhập để lấy link mới.".into());
    };
    if is_closed(&session.out) {
        session.close();
        return Err("Phiên đăng nhập đã kết thúc. Hãy bấm đăng nhập để lấy link mới.".into());
    }
    let from = total(&session.out);
    if let Err(e) = session.write(&format!("{code}\r\n")) {
        session.close();
        return Err(e);
    }
    publish_for(
        key.as_deref(),
        "verifying",
        false,
        "",
        "",
        &session.login_url,
        "",
    );
    thread::spawn(move || finish_login(key, session, from));
    Ok(())
}

fn finish_login(account: Option<String>, mut session: Session, from: usize) {
    let outcome = wait_result(account.as_deref(), &mut session, from);
    session.close();
    match outcome {
        Ok(info) => {
            // Chỉ tài khoản chính mới cập nhật danh sách model Main trong DB
            if account.is_none() {
                crate::claude::code::save_claude_model_ids_from_api();
            }
            publish_for(
                account.as_deref(),
                "logged_in",
                true,
                &info.email,
                &info.subscription_type,
                "",
                "",
            )
        }
        Err(e) => publish_for(
            account.as_deref(),
            "failed",
            false,
            "",
            "",
            "",
            &format!("{e} Hãy bấm đăng nhập để lấy link mới."),
        ),
    }
}

/// Hủy phiên đăng nhập PTY đang chờ của tài khoản `account` (`None` = Main)
pub fn cancel_for(account: Option<&str>) {
    let key = account_key(account);
    let op_mutex = op_lock_for(&key);
    let _op = op_mutex.lock().unwrap_or_else(|e| e.into_inner());
    let taken = lock_sessions().remove(&key);
    if let Some(session) = taken {
        session.close();
        publish_for(key.as_deref(), "cancelled", false, "", "", "", "");
    }
}

/// Quên tài khoản sandbox khi xóa: hủy phiên PTY đang chờ (không phát event) và xóa cache RAM/DB.
pub fn forget_account(id: &str) {
    let Some(id) = super::normalize_account_id(Some(id)) else {
        return;
    };
    let key = Some(id.clone());
    let op_mutex = op_lock_for(&key);
    let _op = op_mutex.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(session) = lock_sessions().remove(&key) {
        session.close();
    }
    if let Ok(mut guard) = CLI_STATUS.lock() {
        guard.remove(&key);
    }
    let db_key = status_key_for(Some(&id));
    if crate::infra::store::get_app_setting(&db_key).is_some() {
        crate::infra::store::set_app_setting(&db_key, "");
    }
}

pub fn validate_code(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("Thiếu mã xác thực.".into());
    }
    if trimmed.len() > MAX_CODE_LEN {
        return Err("Mã xác thực quá dài.".into());
    }
    let mut code = trimmed;
    // Nếu người dùng dán URL callback: https://platform.claude.com/oauth/code/callback?code=XXXX&state=YYYY
    if let Some(pos) = code.find("code=") {
        let after = &code[pos + 5..];
        let end = after
            .find('&')
            .or_else(|| after.find('#'))
            .unwrap_or(after.len());
        let extracted = &after[..end];
        if !extracted.is_empty() {
            code = extracted;
        }
    }
    if code.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return Err("Mã xác thực không được chứa khoảng trắng hoặc ký tự điều khiển.".into());
    }
    Ok(code.to_string())
}

fn schedule_expiry(account: Option<String>, id: u64) {
    thread::spawn(move || {
        thread::sleep(SESSION_TTL);
        let op_mutex = op_lock_for(&account);
        let _op = op_mutex.lock().unwrap_or_else(|e| e.into_inner());
        let expired = {
            let mut guard = lock_sessions();
            if guard.get(&account).is_some_and(|s| s.id == id) {
                guard.remove(&account)
            } else {
                None
            }
        };
        if let Some(session) = expired {
            session.close();
            publish_for(
                account.as_deref(),
                "expired",
                false,
                "",
                "",
                "",
                "Phiên đăng nhập đã hết hạn. Bấm đăng nhập để lấy link mới.",
            );
        }
    });
}

fn prepare_url(session: &mut Session) -> Result<(), String> {
    session.login_url = wait_login_url(&session.out)?;
    Ok(())
}

fn wait_login_url(out: &Arc<Mutex<Output>>) -> Result<String, String> {
    let deadline = Instant::now() + URL_WAIT;
    loop {
        let (raw, closed) = match out.lock() {
            Ok(o) => (o.since(0).to_vec(), o.closed),
            Err(_) => (Vec::new(), true),
        };
        if let Some(url) = find_login_url(&raw) {
            return Ok(url);
        }
        if closed {
            return Err("Claude CLI đã thoát trước khi tạo link đăng nhập.".into());
        }
        if Instant::now() >= deadline {
            return Err("Hết thời gian chờ link đăng nhập của Claude CLI.".into());
        }
        thread::sleep(POLL);
    }
}

fn wait_result(
    account: Option<&str>,
    session: &mut Session,
    from: usize,
) -> Result<ClaudeAuthInfo, String> {
    let deadline = Instant::now() + RESULT_WAIT;
    let mut next_check = Instant::now() + STATUS_CHECK;
    loop {
        let (text, closed) = snapshot_text(&session.out, from);
        if text.contains("Login successful")
            || text.contains("Logged in as")
            || text.contains("Authentication successful")
        {
            thread::sleep(Duration::from_millis(800));
            if let Ok(info) = cli_auth_status_fresh_for(account) {
                if info.logged_in {
                    return Ok(info);
                }
            }
            return Ok(ClaudeAuthInfo {
                logged_in: true,
                email: String::new(),
                subscription_type: String::new(),
            });
        }
        let now = Instant::now();
        if now >= next_check {
            next_check = now + STATUS_CHECK;
            if let Ok(info) = cli_auth_status_fresh_for(account) {
                if info.logged_in {
                    return Ok(info);
                }
            }
        }
        if closed {
            if let Ok(info) = cli_auth_status_fresh_for(account) {
                if info.logged_in {
                    return Ok(info);
                }
            }
            return Err("Claude CLI đã thoát khi đang xác thực.".into());
        }
        if now >= deadline {
            return Err("Hết thời gian chờ kết quả xác thực Claude.".into());
        }
        thread::sleep(POLL);
    }
}

pub fn find_login_url(raw: &[u8]) -> Option<String> {
    // 1. Kiểm tra OSC 8 hyperlink: ESC ] 8 ; params ; URL (ESC \ | BEL)
    const OSC8: &[u8] = b"\x1b]8;";
    let mut from = 0;
    while let Some(rel) = find_bytes(&raw[from..], OSC8) {
        let params_start = from + rel + OSC8.len();
        if let Some(semi) = raw[params_start..].iter().position(|&b| b == b';') {
            let url_start = params_start + semi + 1;
            let url_end = raw[url_start..]
                .iter()
                .position(|&b| b == 0x1b || b == 0x07)
                .map_or(raw.len(), |p| url_start + p);
            let url = String::from_utf8_lossy(&raw[url_start..url_end]);
            if url.starts_with("https://")
                && (url.contains("claude.com") || url.contains("anthropic.com"))
            {
                return Some(url.into_owned());
            }
            from = url_end;
        } else {
            break;
        }
    }

    // 2. Tìm kiếm trong văn bản thuần đã gỡ escape code
    let text = strip_ansi(raw);
    for word in text.split_whitespace() {
        if word.starts_with("https://")
            && (word.contains("cai/oauth/authorize")
                || word.contains("oauth/authorize")
                || (word.contains("claude.com") && word.contains("response_type=code")))
        {
            let clean = word.trim_matches(|c: char| {
                c == '\'' || c == '"' || c == '>' || c == '<' || c == '(' || c == ')' || c == ','
            });
            return Some(clean.to_string());
        }
    }
    None
}

fn find_bytes(hay: &[u8], needle: &[u8]) -> Option<usize> {
    hay.windows(needle.len()).position(|w| w == needle)
}

fn strip_ansi(raw: &[u8]) -> String {
    let mut out: Vec<u8> = Vec::with_capacity(raw.len());
    let mut i = 0;
    while i < raw.len() {
        if raw[i] == 0x1b {
            match raw.get(i + 1) {
                Some(b'[') => {
                    let mut j = i + 2;
                    while j < raw.len() && !(0x40..=0x7e).contains(&raw[j]) {
                        j += 1;
                    }
                    match raw.get(j) {
                        Some(b'C') => out.push(b' '),
                        Some(b'H') | Some(b'f') => out.push(b'\n'),
                        _ => {}
                    }
                    i = j + 1;
                }
                Some(b']') => {
                    let mut j = i + 2;
                    while j < raw.len()
                        && raw[j] != 0x07
                        && !(raw[j] == 0x1b && raw.get(j + 1) == Some(&b'\\'))
                    {
                        j += 1;
                    }
                    i = if raw.get(j) == Some(&0x1b) {
                        j + 2
                    } else {
                        j + 1
                    };
                }
                _ => i += 2,
            }
        } else {
            if raw[i] != b'\r' {
                out.push(raw[i]);
            }
            i += 1;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// Dựng lại `Command` giữ nguyên program, env sạch (`env_clear` + `envs`) và args từ `wrap_cli_command`,
/// nhưng bỏ `process_group(0)` để `pre_exec` gọi `setsid()` + `TIOCSCTTY` cho PTY không bị `EPERM`
/// (`setsid()` tự tạo session mới và process group mới với `pgid == pid`).
fn clone_without_pgroup(src: &Command) -> Command {
    let mut dst = Command::new(src.get_program());
    dst.env_clear();
    for (k, v) in src.get_envs() {
        if let Some(val) = v {
            dst.env(k, val);
        }
    }
    dst.args(src.get_args());
    dst
}

fn spawn_tui_for(account: Option<&str>) -> Result<Session, String> {
    let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
    let bin = crate::claude::code::claude_bin()?;

    let (mut cmd, dir) = match account {
        None => {
            let dir =
                std::env::temp_dir().join(format!("muop-claude-login-{}-{id}", std::process::id()));
            fs::create_dir_all(&dir)
                .map_err(|_| "Không tạo được thư mục tạm cho Claude".to_string())?;
            let _ = fs::set_permissions(&dir, fs::Permissions::from_mode(0o700));
            let mut cmd = Command::new(bin);
            cmd.args(["auth", "login"])
                .current_dir(&dir)
                .env("TERM", "xterm-256color")
                .env("BROWSER", "echo");
            (cmd, Some(dir))
        }
        Some(acc_id) => {
            let profile = cli_sandbox::profile_for(CliKind::Claude, acc_id)?;
            let spec = cli_sandbox::spec_for_claude_login(&profile);
            let wrapped = cli_sandbox::wrap_cli_command(
                CliKind::Claude,
                acc_id,
                &bin,
                ["auth", "login"],
                &spec,
            )?;
            (clone_without_pgroup(&wrapped), None)
        }
    };

    let cleanup_dir = |dir: &Option<PathBuf>| {
        if let Some(d) = dir {
            let _ = fs::remove_dir_all(d);
        }
    };

    let mut ws = libc::winsize {
        ws_row: ROWS,
        ws_col: COLS,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    let mut master_fd: libc::c_int = -1;
    let mut slave_fd: libc::c_int = -1;
    let rc = unsafe {
        libc::openpty(
            &mut master_fd,
            &mut slave_fd,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            &mut ws,
        )
    };
    if rc != 0 {
        cleanup_dir(&dir);
        return Err("Không mở được PTY".into());
    }
    crate::infra::platform::set_cloexec(master_fd);
    crate::infra::platform::set_cloexec(slave_fd);
    let master = unsafe { OwnedFd::from_raw_fd(master_fd) };
    let slave = unsafe { OwnedFd::from_raw_fd(slave_fd) };
    let (slave_out, slave_err) = match (slave.try_clone(), slave.try_clone()) {
        (Ok(a), Ok(b)) => (a, b),
        _ => {
            cleanup_dir(&dir);
            return Err("Không nhân được PTY".into());
        }
    };

    cmd.stdin(Stdio::from(slave))
        .stdout(Stdio::from(slave_out))
        .stderr(Stdio::from(slave_err));

    unsafe {
        cmd.pre_exec(|| {
            if libc::setsid() < 0 {
                return Err(std::io::Error::last_os_error());
            }
            if libc::ioctl(0, libc::TIOCSCTTY as _, 0) < 0 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }

    let child = match cmd.spawn() {
        Ok(child) => child,
        Err(e) => {
            cleanup_dir(&dir);
            return Err(format!("Không chạy được Claude CLI: {e}"));
        }
    };
    let master = File::from(master);
    let reader = match master.try_clone() {
        Ok(reader) => reader,
        Err(_) => {
            let mut child = child;
            let _ = child.kill();
            let _ = child.wait();
            cleanup_dir(&dir);
            return Err("Không đọc được PTY của Claude CLI".into());
        }
    };
    let out = Arc::new(Mutex::new(Output::default()));
    spawn_reader(reader, Arc::clone(&out));

    Ok(Session {
        id,
        child,
        writer: master,
        out,
        login_url: String::new(),
        dir,
    })
}

fn spawn_reader(mut reader: File, out: Arc<Mutex<Output>>) {
    thread::spawn(move || {
        let mut chunk = [0u8; 8192];
        loop {
            match reader.read(&mut chunk) {
                Ok(0) => break,
                Ok(n) => {
                    if let Ok(mut o) = out.lock() {
                        o.buf.extend_from_slice(&chunk[..n]);
                        o.total += n;
                        if o.buf.len() > OUTPUT_KEEP {
                            let drop_len = o.buf.len() - OUTPUT_KEEP;
                            o.buf.drain(..drop_len);
                        }
                    }
                }
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(_) => break,
            }
        }
        if let Ok(mut o) = out.lock() {
            o.closed = true;
        }
    });
}

#[cfg(test)]
pub(crate) mod test_helpers {
    use super::*;

    /// Gieo cache RAM trực tiếp (không ghi DB thật) để test cách ly giữa các tài khoản.
    pub fn seed_ram_cache(account: Option<&str>, info: ClaudeAuthInfo) {
        let key = account_key(account);
        let stored = StoredAuth {
            checked_at_ms: now_ms(),
            logged_in: info.logged_in,
            email: info.email,
            subscription_type: info.subscription_type,
        };
        if let Ok(mut guard) = CLI_STATUS.lock() {
            guard.insert(key, stored);
        }
    }

    /// Đọc cache RAM trực tiếp (không chạm DB/CLI) để kiểm chứng tách cache và `forget_account`.
    pub fn read_ram_cache(account: Option<&str>) -> Option<ClaudeAuthInfo> {
        let key = account_key(account);
        CLI_STATUS.lock().ok()?.get(&key).map(|s| ClaudeAuthInfo {
            logged_in: s.logged_in,
            email: s.email.clone(),
            subscription_type: s.subscription_type.clone(),
        })
    }

    /// Gỡ mục RAM cache sau test.
    pub fn clear_ram_cache(account: Option<&str>) {
        let key = account_key(account);
        if let Ok(mut guard) = CLI_STATUS.lock() {
            guard.remove(&key);
        }
    }

    /// Gắn một phiên PTY giả (chạy `cat` đọc từ pipe/PTY và ghi lại vào file đầu ra) cho `account`
    /// để kiểm chứng `pending_url_for`, `submit_for`, song song 2 tài khoản và `forget_account`.
    pub fn insert_dummy_session(
        account: Option<&str>,
        login_url: &str,
        sink_file: &Path,
    ) -> Result<u32, String> {
        let key = account_key(account);
        let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
        let out_file = File::create(sink_file).map_err(|e| e.to_string())?;
        let mut child = Command::new("/bin/cat")
            .stdin(Stdio::piped())
            .stdout(Stdio::from(out_file))
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| format!("Không spawn được /bin/cat: {e}"))?;
        let pid = child.id();
        let stdin = child.stdin.take().ok_or("Thiếu stdin của /bin/cat")?;
        // Chuyển ChildStdin sang File qua raw fd
        use std::os::fd::IntoRawFd;
        let writer = unsafe { File::from_raw_fd(stdin.into_raw_fd()) };
        let out = Arc::new(Mutex::new(Output::default()));
        let session = Session {
            id,
            child,
            writer,
            out,
            login_url: login_url.to_string(),
            dir: None,
        };
        let prev = lock_sessions().insert(key, session);
        if let Some(prev) = prev {
            prev.close();
        }
        Ok(pid)
    }

    pub fn has_session(account: Option<&str>) -> bool {
        let key = account_key(account);
        lock_sessions().contains_key(&key)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extracts_claude_login_url_from_text() {
        let output = b"Opening browser to sign in\xe2\x80\xa6\n\
If the browser didn't open, visit: https://claude.com/cai/oauth/authorize?code=true&client_id=9d1c250a-e61b-44d9-88ed-5944d1962f5e&response_type=code&redirect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback&scope=org%3Acreate_api_key\n\
Paste code here if prompted > ";
        let url = find_login_url(output);
        assert!(url.is_some());
        assert!(url
            .unwrap()
            .starts_with("https://claude.com/cai/oauth/authorize?code=true"));
    }

    #[test]
    fn extracts_code_from_callback_url() {
        let raw = "https://platform.claude.com/oauth/code/callback?code=auth_code_12345&state=xyz";
        let code = validate_code(raw).unwrap();
        assert_eq!(code, "auth_code_12345");
    }

    #[test]
    fn validates_plain_code() {
        let raw = "auth_code_plain_123";
        let code = validate_code(raw).unwrap();
        assert_eq!(code, "auth_code_plain_123");
    }

    #[test]
    fn parses_cli_auth_status_json_logged_in_and_logged_out() {
        let logged_out_json = r#"{
            "loggedIn": false,
            "authMethod": "none",
            "apiProvider": "firstParty"
        }"#;
        let out = parse_cli_auth_status_json(logged_out_json).unwrap();
        assert!(!out.logged_in);
        assert_eq!(out.email, "");
        assert_eq!(out.subscription_type, "");

        let logged_in_json =
            r#"{"loggedIn":true,"email":"alice@example.com","subscriptionType":"max"}"#;
        let info = parse_cli_auth_status_json(logged_in_json).unwrap();
        assert!(info.logged_in);
        assert_eq!(info.email, "alice@example.com");
        assert_eq!(info.subscription_type, "max");

        let plan_tier_json =
            r#"noise {"loggedIn":true,"email":"bob@example.com","planTier":"pro"} tail"#;
        let info2 = parse_cli_auth_status_json(plan_tier_json).unwrap();
        assert!(info2.logged_in);
        assert_eq!(info2.email, "bob@example.com");
        assert_eq!(info2.subscription_type, "pro");
    }

    #[test]
    fn credentials_fallback_reads_account_home_not_server_home() {
        let base = std::env::temp_dir().join(format!(
            "muop-claude-cred-test-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        let home_a = base.join("sb-a/home");
        let home_b = base.join("sb-b/home");
        fs::create_dir_all(home_a.join(".claude")).unwrap();
        fs::create_dir_all(home_b.join(".claude")).unwrap();

        fs::write(
            home_a.join(".claude/.credentials.json"),
            r#"{"claudeAiOauth":{"accessToken":"tok-a","subscriptionType":"pro"}}"#,
        )
        .unwrap();
        fs::write(
            home_a.join(".claude.json"),
            r#"{"oauthAccount":{"emailAddress":"work@example.com"}}"#,
        )
        .unwrap();

        let info_a = read_credentials_fallback_in(&home_a);
        assert!(info_a.logged_in);
        assert_eq!(info_a.email, "work@example.com");
        assert_eq!(info_a.subscription_type, "pro");

        // HOME b rỗng không bao giờ đọc nhầm từ HOME a hay $HOME của server
        let info_b = read_credentials_fallback_in(&home_b);
        assert!(!info_b.logged_in);
        assert_eq!(info_b.email, "");
        assert_eq!(info_b.subscription_type, "");

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn status_keys_and_ram_cache_are_isolated_per_account() {
        assert_eq!(status_key_for(None), "claude_auth_status");
        assert_eq!(
            status_key_for(Some("sb-000000000001")),
            "claude_auth_status@sb-000000000001"
        );

        let a = "sb-cache-iso-a1";
        let b = "sb-cache-iso-b2";
        test_helpers::seed_ram_cache(
            Some(a),
            ClaudeAuthInfo {
                logged_in: true,
                email: "a@example.com".into(),
                subscription_type: "pro".into(),
            },
        );
        test_helpers::seed_ram_cache(
            Some(b),
            ClaudeAuthInfo {
                logged_in: false,
                email: String::new(),
                subscription_type: String::new(),
            },
        );

        let got_a = cli_auth_status_for(Some(a)).unwrap();
        let got_b = cli_auth_status_for(Some(b)).unwrap();
        assert!(got_a.logged_in);
        assert_eq!(got_a.email, "a@example.com");
        assert_eq!(got_a.subscription_type, "pro");
        assert!(!got_b.logged_in);
        assert_eq!(got_b.email, "");

        test_helpers::clear_ram_cache(Some(a));
        test_helpers::clear_ram_cache(Some(b));
    }

    #[test]
    fn clone_without_pgroup_preserves_env_and_allows_setsid() {
        let mut src = Command::new("/bin/true");
        src.env_clear();
        src.env("TERM", "xterm-256color");
        src.env("BROWSER", "echo");
        src.args(["--flag", "val"]);
        src.process_group(0);

        let mut cloned = clone_without_pgroup(&src);
        assert_eq!(cloned.get_program(), src.get_program());
        let args: Vec<_> = cloned.get_args().collect();
        assert_eq!(args, vec!["--flag", "val"]);
        let envs: Vec<(String, Option<String>)> = cloned
            .get_envs()
            .map(|(k, v)| {
                (
                    k.to_string_lossy().into_owned(),
                    v.map(|s| s.to_string_lossy().into_owned()),
                )
            })
            .collect();
        assert!(envs.contains(&("TERM".into(), Some("xterm-256color".into()))));
        assert!(envs.contains(&("BROWSER".into(), Some("echo".into()))));

        unsafe {
            cloned.pre_exec(|| {
                if libc::setsid() < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }
        let status = cloned.status().expect("spawn với setsid phải thành công");
        assert!(status.success());
    }

    #[test]
    fn parallel_sessions_and_submit_route_to_exact_account() {
        let base = std::env::temp_dir().join(format!(
            "muop-claude-parallel-test-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        fs::create_dir_all(&base).unwrap();
        let sink_a = base.join("a.out");
        let sink_b = base.join("b.out");
        let acc_a = "sb-par-login-01";
        let acc_b = "sb-par-login-02";

        test_helpers::insert_dummy_session(Some(acc_a), "https://claude.com/oauth?a=1", &sink_a)
            .unwrap();
        test_helpers::insert_dummy_session(Some(acc_b), "https://claude.com/oauth?b=2", &sink_b)
            .unwrap();

        assert_eq!(
            pending_url_for(Some(acc_a)).as_deref(),
            Some("https://claude.com/oauth?a=1")
        );
        assert_eq!(
            pending_url_for(Some(acc_b)).as_deref(),
            Some("https://claude.com/oauth?b=2")
        );

        // Gửi mã cho tài khoản thứ ba chưa mở phiên phải báo lỗi tiếng Việt và không chạm acc_a/acc_b
        let err_other = submit_for(Some("sb-par-login-99"), "code_wrong_acc").unwrap_err();
        assert!(
            err_other.contains("Chưa có phiên đăng nhập đang chờ"),
            "phải báo lỗi tiếng Việt khi tài khoản chưa có phiên: {err_other}"
        );
        assert!(test_helpers::has_session(Some(acc_a)));
        assert!(test_helpers::has_session(Some(acc_b)));

        // Gửi mã cho acc_a KHÔNG làm mất phiên của acc_b và ghi đúng mã vào sink_a
        submit_for(Some(acc_a), "code_for_account_a").unwrap();
        assert!(!test_helpers::has_session(Some(acc_a)));
        assert!(test_helpers::has_session(Some(acc_b)));
        assert_eq!(
            pending_url_for(Some(acc_b)).as_deref(),
            Some("https://claude.com/oauth?b=2")
        );

        // Chờ ngắn để /bin/cat flush sang sink_a
        let mut received_a = String::new();
        for _ in 0..20 {
            received_a = fs::read_to_string(&sink_a).unwrap_or_default();
            if received_a.contains("code_for_account_a") {
                break;
            }
            thread::sleep(Duration::from_millis(25));
        }
        assert!(
            received_a.contains("code_for_account_a"),
            "sink_a phải nhận mã của acc_a, nhận được: {received_a:?}"
        );
        let received_b_before = fs::read_to_string(&sink_b).unwrap_or_default();
        assert!(
            received_b_before.is_empty(),
            "sink_b không được nhận mã của acc_a"
        );

        // Hủy acc_b dọn phiên còn lại
        cancel_for(Some(acc_b));
        assert!(!test_helpers::has_session(Some(acc_b)));

        let _ = fs::remove_dir_all(&base);
    }
}
