//! Tiến trình Claude Code CLI sống qua nhiều lượt chat, giống SDK mà extension Claude Code dùng.
//!
//! Mỗi cuộc hội thoại giữ MỘT tiến trình `claude --input-format stream-json` (không `-p`). Lượt mới ghi thêm một
//! dòng `user` vào stdin, không spawn lại. Luồng đọc stdout gắn từng sự kiện vào lượt đang chạy; `result` kết thúc
//! lượt, tiến trình vẫn sống. Tiến trình thoát khi không dùng quá [`IDLE_TIMEOUT`] (đóng stdin). Đổi model, mức suy
//! nghĩ, chế độ hoặc thư mục thì đóng tiến trình cũ và dựng lại bằng `--resume`.
//!
//! Tác vụ nền (lệnh `run_in_background`, lệnh foreground bị CLI chuyển nền sau 120 giây): khi lượt đã `result`
//! mà còn tác vụ, stream giữ trạng thái `background_wait` (đang chạy). Tác vụ xong thì CLI tự đánh thức model và
//! sinh một lượt không có tin nhắn người dùng ("lượt tự sinh"): lượt đó được dựng lại từ ngữ cảnh của lượt gần
//! nhất (`TurnCtx::for_autonomous`) nên có stream, trạng thái đang chạy và `finish_turn` như lượt thường.
//!
//! Hẹn đánh thức (`ScheduleWakeup`, tool_use trong tin `assistant`): CLI không có tác vụ nền nên không báo qua
//! `system/*`, phải tự theo dõi. Lần hẹn chưa tới giờ được tính như tác vụ chờ (dòng `wakeup:` trong danh sách,
//! stream giữ `background_wait`, tiến trình không bị đóng khi rảnh). Tới giờ, sự kiện đầu tiên của CLI mở lượt tự sinh.

use super::claude_channel::{self, SharedStdin};
use super::events::handle_claude_event;
use super::finish::finish_turn;
use super::provider::Provider;
use super::start::handle_claude_control;
use super::state::AppState;
use super::turn::{TurnCtx, TurnState};
use crate::cli_sandbox::{self, CliKind};
use crate::models::BackgroundTask;
use serde_json::json;
use serde_json::Value;
use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, Once, OnceLock};
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::{Child, ChildStderr, ChildStdin, ChildStdout, Command};

/// Không dùng quá khoảng này (không có lượt nào chạy) thì đóng stdin để tiến trình thoát
const IDLE_TIMEOUT: Duration = Duration::from_secs(10 * 60);
const REAP_EVERY: Duration = Duration::from_secs(60);
/// Số dòng stderr cuối giữ lại để báo lỗi khi tiến trình thoát
const STDERR_KEEP: usize = 20;
/// Thời gian chờ CLI kết thúc lượt sau `interrupt`. Quá thời gian này thì dừng cả nhóm tiến trình (dự phòng).
const INTERRUPT_WAIT: Duration = Duration::from_secs(10);
/// Sau khi tác vụ nền hết mà không có lượt tự sinh nào bắt đầu trong khoảng này (ví dụ tác vụ bị dừng, CLI không
/// đánh thức model) thì thoát trạng thái `background_wait`.
const WAIT_EXIT_GRACE: Duration = Duration::from_secs(4);
/// Tác vụ nền cũ hơn mức này không còn giữ tiến trình sống (tác vụ đã mồ côi, không có thông báo kết thúc).
const BG_TASK_MAX_AGE_SECS: i64 = 2 * 60 * 60;
/// Giới hạn số giây của một lần `ScheduleWakeup` (cùng giới hạn của công cụ)
const WAKEUP_MIN_SECS: i64 = 60;
const WAKEUP_MAX_SECS: i64 = 60 * 60;
/// Sau giờ đánh thức mà CLI chưa mở lượt tự sinh trong khoảng này thì thôi chờ
const WAKEUP_GRACE: Duration = Duration::from_secs(5 * 60);
/// Tiền tố id của dòng hiển thị cho lần đánh thức đang chờ. Không phải tác vụ nền thật nên không gửi `stop_task`.
const WAKEUP_ID_PREFIX: &str = "wakeup:";

/// Lần đánh thức đã đặt bằng `ScheduleWakeup`, chưa tới giờ. CLI tự đánh thức model lúc `due`.
#[derive(Clone, Debug)]
struct PendingWakeup {
    due: chrono::DateTime<chrono::Utc>,
    reason: String,
    set_at: chrono::DateTime<chrono::Utc>,
}

/// Một lệnh `ScheduleWakeup` trong tin `assistant`
#[derive(Debug, PartialEq)]
pub(crate) enum WakeupCall {
    Schedule { delay_secs: i64, reason: String },
    Stop,
}

/// Các lệnh `ScheduleWakeup` trong một tin `assistant` (hàm thuần, có test)
pub(crate) fn wakeup_calls_in(map: &Value) -> Vec<WakeupCall> {
    map.pointer("/message/content")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(|b| {
            b.get("type").and_then(Value::as_str) == Some("tool_use")
                && b.get("name").and_then(Value::as_str) == Some("ScheduleWakeup")
        })
        .map(|b| {
            let input = b.get("input").cloned().unwrap_or(Value::Null);
            if input.get("stop").and_then(Value::as_bool) == Some(true) {
                return WakeupCall::Stop;
            }
            let delay = input
                .get("delaySeconds")
                .and_then(|v| v.as_i64().or_else(|| v.as_f64().map(|f| f as i64)))
                .unwrap_or(WAKEUP_MIN_SECS);
            WakeupCall::Schedule {
                delay_secs: delay.clamp(WAKEUP_MIN_SECS, WAKEUP_MAX_SECS),
                reason: input
                    .get("reason")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .trim()
                    .to_string(),
            }
        })
        .collect()
}

/// Dòng hiển thị cho lần đánh thức đang chờ: nằm trong danh sách tác vụ của `background_wait`
fn wakeup_task(w: &PendingWakeup) -> BackgroundTask {
    let at = w.due.with_timezone(&chrono::Local).format("%H:%M");
    let description = if w.reason.is_empty() {
        format!("Đánh thức lúc {at}")
    } else {
        format!("Đánh thức lúc {at}: {}", w.reason)
    };
    BackgroundTask {
        id: format!("{WAKEUP_ID_PREFIX}{}", w.due.to_rfc3339()),
        description,
        started_at: w.set_at.to_rfc3339(),
    }
}

/// Tác vụ nền còn "sống" (bắt đầu trong vòng [`BG_TASK_MAX_AGE_SECS`] tính đến `now`)
fn task_is_live(started_at: &str, now: chrono::DateTime<chrono::Utc>) -> bool {
    match chrono::DateTime::parse_from_rfc3339(started_at) {
        Ok(start) => {
            now.signed_duration_since(start.with_timezone(&chrono::Utc))
                < chrono::Duration::seconds(BG_TASK_MAX_AGE_SECS)
        }
        // Không đọc được thời điểm bắt đầu thì giữ tiến trình như trước (không đoán là mồ côi)
        Err(_) => true,
    }
}

/// Kết quả tra cứu tiến trình của cuộc hội thoại cho một lượt mới
pub(crate) enum Lookup {
    /// Có tiến trình đúng cấu hình và đang rảnh: dùng lại
    Reuse(Arc<ClaudeSession>),
    /// Chưa có, hoặc cấu hình đã đổi (tiến trình cũ đã được đóng): spawn mới bằng `--resume`
    Spawn,
    /// Đang có lượt chạy trên tiến trình này: tin nhắn mới được xếp hàng vào chính tiến trình đó
    Busy(Arc<ClaudeSession>),
}

/// Lượt đang chạy trên một tiến trình
struct ActiveTurn {
    ctx: TurnCtx,
    st: TurnState,
}

/// Một tiến trình Claude Code CLI đang phục vụ một cuộc hội thoại
pub(crate) struct ClaudeSession {
    state: AppState,
    /// Conversation id (rỗng cho đến khi CLI báo `system/init` với cuộc hội thoại mới)
    cid: Mutex<String>,
    /// Tham số khởi động (không gồm `--resume`, đã gắn tài khoản khi qua [`spec_of_for`]) để biết có dùng lại được không
    spec: Vec<String>,
    /// Tài khoản sandbox (`None` = Main, `Some(id)` = sandbox `bwrap`).
    account: Option<String>,
    cwd: String,
    stdin: SharedStdin,
    pid: u32,
    turn: Mutex<Option<ActiveTurn>>,
    /// Số thứ tự lượt hiện tại (tăng mỗi khi có lượt mới). Dùng để biết lượt đã dừng hay đã chuyển sang lượt khác.
    turn_seq: AtomicU64,
    stderr_tail: Mutex<VecDeque<String>>,
    last_used: Mutex<Instant>,
    /// Bản sao ngữ cảnh của lượt gần nhất, dùng dựng lượt tự sinh
    template: Mutex<Option<TurnCtx>>,
    /// Tác vụ nền đang chạy (theo `background_tasks_changed`)
    bg_tasks: Mutex<Vec<BackgroundTask>>,
    /// Lần đánh thức `ScheduleWakeup` đang chờ (tối đa một): CLI tự sinh lượt khi tới giờ
    wakeup: Mutex<Option<PendingWakeup>>,
    /// Tăng mỗi khi có lượt bắt đầu hoặc bộ hẹn giờ thoát chờ bị thay: hẹn giờ cũ tự bỏ
    wait_epoch: AtomicU64,
}

/// Khóa định danh tiến trình trong registry: `(conversation_id, account)`.
/// Tách theo tài khoản để hai tài khoản dù trùng `conversation_id` cũng không bao giờ dùng lẫn tiến trình.
type SessionKey = (String, Option<String>);
type Registry = Mutex<HashMap<SessionKey, Arc<ClaudeSession>>>;

fn registry() -> &'static Registry {
    static REGISTRY: OnceLock<Registry> = OnceLock::new();
    REGISTRY.get_or_init(|| Mutex::new(HashMap::new()))
}

static REAPER: Once = Once::new();

/// Chuẩn hóa mã tài khoản cho phiên Claude: `None`, chuỗi rỗng hoặc `"main"` = tài khoản chính (`None`).
pub(crate) fn normalize_account(account: Option<&str>) -> Option<String> {
    account
        .map(str::trim)
        .filter(|a| !a.is_empty() && *a != "main")
        .map(str::to_string)
}

/// Tham số khởi động để so sánh: bỏ cặp `--resume <id>` (id thay đổi theo cuộc hội thoại, không đổi cấu hình)
pub(crate) fn spec_of(args: &[String]) -> Vec<String> {
    let mut out = Vec::with_capacity(args.len());
    let mut skip_value = false;
    for arg in args {
        if skip_value {
            skip_value = false;
            continue;
        }
        if arg == "--resume" || arg == "--session-id" {
            skip_value = true;
            continue;
        }
        out.push(arg.clone());
    }
    out
}

/// Tham số khởi động kèm tài khoản để so sánh cấu hình phiên: đổi tài khoản luôn cho `spec` khác
/// để đóng tiến trình cũ và spawn lại. `None` / `"main"` trả đúng [`spec_of`] (tương thích ngược).
#[allow(dead_code)]
pub(crate) fn spec_of_for(args: &[String], account: Option<&str>) -> Vec<String> {
    let mut out = spec_of(args);
    if let Some(id) = normalize_account(account) {
        out.push(format!("--muop-account={id}"));
    }
    out
}

/// Dựng [`cli_sandbox::BindSpec`] cho tiến trình Claude chat trong sandbox của `profile`:
/// gắn đọc-ghi `workspace_root` (nếu có) và `cwd` của project, không `--die-with-parent` để sống qua restart.
fn claude_chat_sandbox_spec(
    profile: &cli_sandbox::SandboxProfile,
    cwd: &str,
) -> cli_sandbox::BindSpec {
    let mut project_dirs: Vec<PathBuf> = Vec::new();
    if let Some(ws) = crate::setup::workspace_root() {
        project_dirs.push(ws);
    }
    let cwd_path = Path::new(cwd);
    if !cwd.is_empty()
        && cwd_path.is_absolute()
        && !project_dirs.iter().any(|p| cwd_path.starts_with(p))
    {
        project_dirs.push(cwd_path.to_path_buf());
    }
    cli_sandbox::spec_for_claude_chat(profile, project_dirs, (!cwd.is_empty()).then_some(cwd_path))
}

/// Dựng lệnh khởi chạy Claude Code CLI cho tài khoản chính (`None`) hoặc sandbox `bwrap` (`Some(id)`).
///
/// - `None` (Main): giữ y nguyên đường cũ (`systemd-run --user --scope --quiet` nếu có, hoặc chạy
///   trực tiếp `bin`), đặt env `CLAUDE_CODE_ENABLE_TODO_TOOLS`, `BASH_*_TIMEOUT_MS`, marker
///   `MUOP_CLI_HOST=1` (để `recovery` nhận lại phiên sống), `current_dir(cwd)` và `process_group(0)`.
/// - `Some(id)` (Sandbox): bọc qua [`cli_sandbox::wrap_cli_command`] (`CliKind::Claude`, `cwd` bind rw,
///   `die_with_parent = false`, `process_group(0)` để `killpg` dọn sạch nhóm `bwrap`).
#[allow(dead_code)]
pub(crate) fn build_command(
    bin: &str,
    args: &[String],
    cwd: &str,
    account: Option<&str>,
) -> Result<Command, String> {
    let mut cmd = match normalize_account(account) {
        None => {
            let mut c = match crate::infra::tools::resolve("systemd-run") {
                Some(systemd_run) => {
                    let mut c = Command::new(systemd_run);
                    c.arg("--user")
                        .arg("--scope")
                        .arg("--quiet")
                        .arg(bin)
                        .args(args);
                    c
                }
                None => {
                    let mut c = Command::new(bin);
                    c.args(args);
                    c
                }
            };
            c.env("CLAUDE_CODE_ENABLE_TODO_TOOLS", "1");
            let bash_ms = super::claude_bash_timeout_ms().to_string();
            c.env("BASH_DEFAULT_TIMEOUT_MS", &bash_ms);
            c.env("BASH_MAX_TIMEOUT_MS", &bash_ms);
            c.env(cli_sandbox::CLI_MARK_ENV, "1");
            c.env(
                cli_sandbox::CLI_PROVIDER_ENV,
                CliKind::Claude.provider_key(),
            );
            if !cwd.is_empty() {
                c.current_dir(cwd);
            }
            c.process_group(0);
            c
        }
        Some(id) => {
            if !cli_sandbox::is_supported() {
                return Err(cli_sandbox::LINUX_ONLY_ERR.to_string());
            }
            let profile = cli_sandbox::profile_for(CliKind::Claude, &id)?;
            let spec = claude_chat_sandbox_spec(&profile, cwd);
            let std_cmd = cli_sandbox::wrap_cli_command(CliKind::Claude, &id, bin, args, &spec)?;
            let mut c = Command::from(std_cmd);
            // Đặt cwd trên bwrap ngoài để /proc/<outer_pid>/cwd khớp thư mục project khi recovery quét
            let cwd_path = Path::new(cwd);
            if !cwd.is_empty() && cwd_path.is_dir() {
                c.current_dir(cwd_path);
            }
            c
        }
    };
    cmd.stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    Ok(cmd)
}

/// Khởi chạy tiến trình Claude Code CLI sống nhiều lượt cho tài khoản chính (`None`) hoặc sandbox (`Some(id)`).
#[allow(dead_code)]
pub(crate) fn spawn(
    bin: &str,
    args: &[String],
    cwd: &str,
    account: Option<String>,
) -> Result<Spawned, String> {
    let mut cmd = build_command(bin, args, cwd, account.as_deref())?;
    let mut child = cmd
        .spawn()
        .map_err(|e| format!("Không thể khởi chạy Claude Code CLI ({bin}): {e}"))?;
    let Some(stdin) = child.stdin.take() else {
        let _ = child.start_kill();
        return Err("Không mở được kênh ghi stdin tới Claude".to_string());
    };
    let Some(stdout) = child.stdout.take() else {
        let _ = child.start_kill();
        return Err("Không mở được kênh đọc stdout tới Claude".to_string());
    };
    let stderr = child.stderr.take();
    Ok(Spawned {
        child,
        stdin,
        stdout,
        stderr,
    })
}

/// Trạng thái đọc mới cho một lượt
pub(crate) fn fresh_state(
    tracked_id: String,
    init_tx: Option<tokio::sync::oneshot::Sender<String>>,
) -> TurnState {
    TurnState {
        tracked_id,
        committed: String::new(),
        live: String::new(),
        thinking_text: String::new(),
        current_block_type: String::new(),
        result_error: None,
        rate_limited: false,
        init_tx,
        text_step: None,
        thoughts: Vec::new(),
        asked_question: false,
        result_seen: false,
        background_tasks: Vec::new(),
    }
}

/// Tiến trình vừa spawn: các pipe và child để đọc
pub(crate) struct Spawned {
    pub child: Child,
    pub stdin: ChildStdin,
    pub stdout: ChildStdout,
    pub stderr: Option<ChildStderr>,
}

/// Tra cứu tiến trình của cuộc hội thoại cho lượt mới trên tài khoản chính (`None`).
/// Giữ chữ ký cũ cho `chat/start.rs`.
pub(crate) async fn lookup(cid: &str, spec: &[String], cwd: &str) -> Lookup {
    lookup_for(cid, spec, cwd, None).await
}

/// Tra cứu tiến trình của cuộc hội thoại cho một tài khoản cụ thể (`None` = Main, `Some(id)` = sandbox).
///
/// - Nếu đúng `(cid, account)` đang bận → [`Lookup::Busy`] (steer vào đúng tiến trình của tài khoản đó).
/// - Nếu đúng `(cid, account)` rảnh nhưng khác `spec`/`cwd` → đóng tiến trình cũ và [`Lookup::Spawn`].
/// - Nếu khác tài khoản: không bao giờ dùng lại hay chèn vào tiến trình của tài khoản khác; đóng các
///   tiến trình rảnh của tài khoản cũ trên cùng `cid` rồi [`Lookup::Spawn`].
pub(crate) async fn lookup_for(
    cid: &str,
    spec: &[String],
    cwd: &str,
    account: Option<&str>,
) -> Lookup {
    let target_account = normalize_account(account);
    let key = (cid.to_string(), target_account.clone());
    let existing = registry().lock().ok().and_then(|m| m.get(&key).cloned());
    if let Some(session) = existing {
        if session.is_busy() {
            return Lookup::Busy(session);
        }
        if session.spec != spec || session.cwd != cwd || session.account != target_account {
            eprintln!(
                "[CLAUDE_SESSION] conv='{cid}' đổi cấu hình, đóng tiến trình cũ (pid {})",
                session.pid
            );
            forget(cid, &session);
            close_stdin(&session.stdin).await;
            return Lookup::Spawn;
        }
        eprintln!(
            "[CLAUDE_SESSION] conv='{cid}' dùng lại tiến trình (pid {})",
            session.pid
        );
        return Lookup::Reuse(session);
    }
    // Đổi tài khoản cho cùng conversation: đóng các tiến trình rảnh của tài khoản khác trên cùng cid,
    // nhưng tuyệt đối không dùng lại hay steer sang tiến trình đang bận của tài khoản khác.
    let stale_other_accounts: Vec<Arc<ClaudeSession>> = registry()
        .lock()
        .map(|m| {
            m.iter()
                .filter(|((k_cid, k_acc), s)| {
                    k_cid == cid && *k_acc != target_account && !s.is_busy()
                })
                .map(|(_, s)| Arc::clone(s))
                .collect()
        })
        .unwrap_or_default();
    for old in stale_other_accounts {
        eprintln!(
            "[CLAUDE_SESSION] conv='{cid}' đổi tài khoản ({:?} -> {:?}), đóng tiến trình cũ (pid {})",
            old.account, target_account, old.pid
        );
        forget(cid, &old);
        close_stdin(&old.stdin).await;
    }
    eprintln!(
        "[CLAUDE_SESSION] conv='{cid}' account={target_account:?} chưa có tiến trình sống, spawn mới"
    );
    Lookup::Spawn
}

/// Đăng ký tiến trình của một cuộc hội thoại (tài khoản chính) và bắt đầu đọc. Giữ chữ ký cũ cho `chat/start.rs`.
pub(crate) async fn adopt(
    ctx: TurnCtx,
    st: TurnState,
    spawned: Spawned,
    spec: Vec<String>,
    cwd: String,
    payload: &str,
) {
    adopt_for(ctx, st, spawned, spec, cwd, None, payload).await;
}

/// Đăng ký tiến trình của một cuộc hội thoại (kèm `account`: `None` = Main, `Some(id)` = sandbox)
/// và bắt đầu đọc. Lượt đầu nằm trong `ctx`/`st`, ghi `payload` vào stdin.
pub(crate) async fn adopt_for(
    ctx: TurnCtx,
    st: TurnState,
    spawned: Spawned,
    spec: Vec<String>,
    cwd: String,
    account: Option<String>,
    payload: &str,
) {
    let Spawned {
        child,
        stdin,
        stdout,
        stderr,
    } = spawned;
    let state = ctx.state.clone();
    let known = if is_placeholder(&st.tracked_id) {
        String::new()
    } else {
        st.tracked_id.clone()
    };
    let pid = child.id().unwrap_or(0);
    let template = ctx.for_autonomous();
    let normalized_account = normalize_account(account.as_deref());
    let session = Arc::new(ClaudeSession {
        state: state.clone(),
        cid: Mutex::new(known.clone()),
        spec,
        account: normalized_account,
        cwd,
        stdin: Arc::new(tokio::sync::Mutex::new(Some(stdin))),
        pid,
        turn: Mutex::new(Some(ActiveTurn { ctx, st })),
        turn_seq: AtomicU64::new(1),
        stderr_tail: Mutex::new(VecDeque::new()),
        last_used: Mutex::new(Instant::now()),
        template: Mutex::new(Some(template)),
        bg_tasks: Mutex::new(Vec::new()),
        wakeup: Mutex::new(None),
        wait_epoch: AtomicU64::new(0),
    });
    if !known.is_empty() {
        claude_channel::register(&state, &known, &session.stdin);
        register(&known, &session);
    }
    REAPER.call_once(|| {
        tokio::spawn(reap_loop());
    });
    if let Some(err) = stderr {
        let s = Arc::clone(&session);
        tokio::spawn(async move { drain_stderr(s, err).await });
    }
    let reader = Arc::clone(&session);
    let watched = tokio::spawn(async move { read_loop(reader, stdout, child).await });
    // Nếu vòng đọc panic thì không ai kết thúc lượt: chốt stream và gỡ lượt đang chạy, để stream không kẹt
    let crashed = Arc::clone(&session);
    tokio::spawn(async move {
        if watched.await.is_err() {
            eprintln!("[CLAUDE_SESSION] vòng đọc stdout bị panic, chốt stream");
            if let Ok(mut t) = crashed.turn.lock() {
                t.take();
            }
            let cid = crashed.cid();
            if !cid.is_empty() {
                super::finish::mark_stream_crashed(&crashed.state, &cid);
            }
        }
    });
    session.send_payload(payload).await;
}

impl ClaudeSession {
    pub(crate) fn pid(&self) -> u32 {
        self.pid
    }

    #[allow(dead_code)]
    pub(crate) fn account(&self) -> Option<&str> {
        self.account.as_deref()
    }

    fn is_busy(&self) -> bool {
        self.turn.lock().map(|t| t.is_some()).unwrap_or(true)
    }

    fn touch(&self) {
        if let Ok(mut t) = self.last_used.lock() {
            *t = Instant::now();
        }
    }

    fn cid(&self) -> String {
        let cid = self.cid.lock().map(|c| c.clone()).unwrap_or_default();
        if is_placeholder(&cid) {
            String::new()
        } else {
            cid
        }
    }

    fn stderr_text(&self) -> String {
        self.stderr_tail
            .lock()
            .map(|t| t.iter().cloned().collect::<Vec<_>>().join("\n"))
            .unwrap_or_default()
    }

    /// Đặt lượt mới cho tiến trình đang rảnh và ghi nội dung vào stdin
    pub(crate) async fn start_turn(
        self: &Arc<Self>,
        ctx: TurnCtx,
        st: TurnState,
        payload: &str,
    ) -> Result<(), String> {
        let template = ctx.for_autonomous();
        {
            let mut turn = self
                .turn
                .lock()
                .map_err(|_| "không khóa được lượt Claude".to_string())?;
            if turn.is_some() {
                return Err(
                    "Lượt trước vẫn đang chạy. Đợi lượt đó xong hoặc dừng rồi gửi lại.".to_string(),
                );
            }
            *turn = Some(ActiveTurn { ctx, st });
            self.turn_seq.fetch_add(1, Ordering::SeqCst);
            self.wait_epoch.fetch_add(1, Ordering::SeqCst);
        }
        if let Ok(mut t) = self.template.lock() {
            *t = Some(template);
        }
        self.touch();
        self.send_payload(payload).await;
        Ok(())
    }

    /// Xếp hàng tin nhắn khi lượt đang chạy: ghi vào stdin mà không đổi lượt hiện tại. CLI gộp tin này vào lượt đang
    /// chạy ở bước kế tiếp (đã kiểm chứng: một `result` cho cả hai tin), giống extension Claude Code.
    pub(crate) async fn queue_payload(&self, payload: &str) -> Result<(), String> {
        self.touch();
        claude_channel::write_line(&self.stdin, payload).await
    }

    /// Ghi nội dung lượt vào stdin. Lỗi ghi thì kết thúc lượt ngay với lỗi đó.
    async fn send_payload(&self, payload: &str) {
        if let Err(e) = claude_channel::write_line(&self.stdin, payload).await {
            self.finish_active(e);
        }
    }

    /// Kết thúc lượt đang chạy (nếu có) với lỗi
    fn finish_active(&self, error: String) {
        let active = self.turn.lock().ok().and_then(|mut t| t.take());
        if let Some(mut active) = active {
            if active.st.result_error.is_none() {
                active.st.result_error = Some(error);
            }
            finish_turn(
                &active.ctx,
                active.st,
                false,
                self.stderr_text(),
                Provider::ClaudeCli,
            );
        }
    }

    /// Gắn sự kiện của CLI vào lượt đang chạy. Kết quả (`result`) kết thúc lượt.
    /// Sự kiện đến khi chưa có lượt: `system/init` mở lượt tự sinh (CLI đánh thức model sau khi tác vụ nền xong),
    /// các sự kiện khác bị bỏ qua.
    fn on_event(self: &Arc<Self>, map: &Value, kind: &str) {
        // Mọi sự kiện (kể cả ngoài lượt) chứng tỏ tiến trình còn dùng: không để bị dọn khi rảnh
        self.touch();
        let subtype = map.get("subtype").and_then(Value::as_str).unwrap_or("");
        if kind == "control_response" {
            return;
        }
        if kind == "system" {
            self.track_background(subtype, map);
        }
        let finished = {
            let Ok(mut turn) = self.turn.lock() else {
                return;
            };
            // Lượt tự sinh: `system/init`, hoặc tin đầu tiên sau khi tới giờ `ScheduleWakeup` (lần hẹn đó được xóa)
            let woke = turn.is_none() && self.take_due_wakeup(kind, subtype);
            if turn.is_none() && (woke || (kind == "system" && subtype == "init")) {
                *turn = self.begin_autonomous_turn();
            }
            match turn.as_mut() {
                None => {
                    // Không có lượt và cũng không phải mở lượt mới: thông báo tác vụ nền, tiến độ... không cần xử lý
                    if !matches!(kind, "system" | "rate_limit_event" | "tool_progress") {
                        eprintln!("[CLAUDE_SESSION] sự kiện ngoài lượt bị bỏ qua: {kind}");
                    }
                    return;
                }
                Some(active) => {
                    if kind == "assistant" {
                        self.track_wakeup(map);
                    }
                    handle_claude_event(&active.ctx, &mut active.st, map);
                    if kind == "system" && subtype == "init" {
                        let tid = active.st.tracked_id.clone();
                        self.adopt_cid(&tid);
                    }
                    if kind == "result" {
                        active.st.result_seen = true;
                    }
                }
            }
            if kind == "result" {
                turn.take()
            } else {
                None
            }
        };
        if let Some(mut active) = finished {
            let ok = active.st.result_error.is_none();
            // Còn tác vụ nền: stream giữ `background_wait` (đang chạy) thay vì `done`
            active.st.background_tasks = self.bg_snapshot();
            finish_turn(
                &active.ctx,
                active.st,
                ok,
                self.stderr_text(),
                Provider::ClaudeCli,
            );
        }
    }

    /// Kế hoạch (`ExitPlanMode`) đã trình: lượt dừng ở trạng thái xong như agy, nhưng yêu cầu duyệt vẫn được giữ trên
    /// luồng stream và trong kênh của tiến trình (CLI đang chờ trả lời). Duyệt/góp ý sau đó mở lại lượt.
    fn end_turn_for_plan(&self) {
        let cid = self.cid();
        let active = self.turn.lock().ok().and_then(|mut t| t.take());
        let Some(active) = active else {
            return;
        };
        finish_turn(
            &active.ctx,
            active.st,
            true,
            self.stderr_text(),
            Provider::ClaudeCli,
        );
        if !cid.is_empty() {
            claude_channel::restore_plan_card(&self.state, &cid);
        }
    }

    /// Dựng lượt tự sinh từ ngữ cảnh của lượt gần nhất (không có ngữ cảnh thì bỏ qua sự kiện)
    fn begin_autonomous_turn(&self) -> Option<ActiveTurn> {
        let ctx = self.template.lock().ok()?.as_ref()?.for_autonomous();
        let cid = self.cid();
        if cid.is_empty() {
            return None;
        }
        self.turn_seq.fetch_add(1, Ordering::SeqCst);
        self.wait_epoch.fetch_add(1, Ordering::SeqCst);
        eprintln!("[CLAUDE_SESSION] conv='{cid}' CLI tự sinh lượt mới (tác vụ nền xong), theo dõi như lượt thường");
        Some(ActiveTurn {
            ctx,
            st: fresh_state(cid, None),
        })
    }

    /// Danh sách hiển thị của `background_wait`: tác vụ nền thật, cộng dòng lần đánh thức đang chờ (nếu có)
    fn bg_snapshot(&self) -> Vec<BackgroundTask> {
        let mut tasks = self.bg_tasks.lock().map(|t| t.clone()).unwrap_or_default();
        if let Some(w) = self.wakeup.lock().ok().and_then(|w| w.clone()) {
            tasks.push(wakeup_task(&w));
        }
        tasks
    }

    /// Còn việc chờ (tác vụ nền hoặc lần đánh thức): lượt xong vẫn giữ trạng thái đang chạy
    fn has_background_tasks(&self) -> bool {
        let has_tasks = self.bg_tasks.lock().map(|t| !t.is_empty()).unwrap_or(false);
        has_tasks || self.wakeup.lock().map(|w| w.is_some()).unwrap_or(false)
    }

    /// Chỉ loại tác vụ mồ côi và lịch đã quá hạn. Dùng chung vòng dọn phiên,
    /// không đặt hẹn giờ chốt stream theo thời điểm model trả `result`.
    fn expire_background(self: &Arc<Self>, now: chrono::DateTime<chrono::Utc>) {
        let mut changed = false;
        if let Ok(mut tasks) = self.bg_tasks.lock() {
            let before = tasks.len();
            tasks.retain(|task| task_is_live(&task.started_at, now));
            changed = before != tasks.len();
        }
        if let Ok(mut wakeup) = self.wakeup.lock() {
            if wakeup.as_ref().is_some_and(|w| {
                now >= w.due + chrono::Duration::seconds(WAKEUP_GRACE.as_secs() as i64)
            }) {
                *wakeup = None;
                changed = true;
            }
        }
        if changed {
            self.on_background_changed();
        }
    }

    /// Hẹn đánh thức từ tin `assistant`: `ScheduleWakeup` thay lần hẹn đang chờ, `stop: true` hủy
    fn track_wakeup(&self, map: &Value) {
        let calls = wakeup_calls_in(map);
        if calls.is_empty() {
            return;
        }
        let Ok(mut wakeup) = self.wakeup.lock() else {
            return;
        };
        for call in calls {
            *wakeup = match call {
                WakeupCall::Stop => None,
                WakeupCall::Schedule { delay_secs, reason } => {
                    let now = chrono::Utc::now();
                    Some(PendingWakeup {
                        due: now + chrono::Duration::seconds(delay_secs),
                        reason,
                        set_at: now,
                    })
                }
            };
        }
    }

    /// Tới giờ đánh thức thì xóa lần hẹn và báo `true`: CLI sinh lượt tự động từ sự kiện này. Chỉ các sự kiện có
    /// thể mở lượt tự sinh được tính (`system/init`, tin `assistant`, `user`, `stream_event`).
    fn take_due_wakeup(&self, kind: &str, subtype: &str) -> bool {
        let trigger = (kind == "system" && subtype == "init")
            || matches!(kind, "assistant" | "user" | "stream_event");
        if !trigger {
            return false;
        }
        let Ok(mut wakeup) = self.wakeup.lock() else {
            return false;
        };
        // Sai số vài giây: CLI có thể đánh thức sớm hơn giờ ghi nhận một chút
        let due = wakeup
            .as_ref()
            .is_some_and(|p| p.due <= chrono::Utc::now() + chrono::Duration::seconds(5));
        if due {
            *wakeup = None;
        }
        due
    }

    /// Cập nhật danh sách tác vụ nền từ sự kiện `system/*` của CLI
    fn track_background(self: &Arc<Self>, subtype: &str, map: &Value) {
        let changed = {
            let Ok(mut tasks) = self.bg_tasks.lock() else {
                return;
            };
            let before = tasks.clone();
            apply_background_event(&mut tasks, subtype, map);
            *tasks != before
        };
        if changed {
            self.on_background_changed();
        }
    }

    /// Danh sách tác vụ nền đổi: cập nhật stream đang ở trạng thái chờ, hoặc hẹn thoát chờ khi đã hết tác vụ
    fn on_background_changed(self: &Arc<Self>) {
        let cid = self.cid();
        if cid.is_empty() || self.is_busy() {
            return;
        }
        let tasks = self.bg_snapshot();
        let mut updated = None;
        if let Ok(mut streams) = self.state.active_streams.lock() {
            if let Some(s) = streams.get_mut(&cid) {
                if s.active_step_type == "background_wait" {
                    s.background_tasks = tasks.clone();
                    updated = Some(s.clone());
                }
            }
        }
        if let Some(st) = updated {
            self.state.broadcast_stream_state(&st);
        }
        if tasks.is_empty() {
            self.schedule_wait_exit();
        }
    }

    /// Hết tác vụ nền mà CLI không đánh thức model (tác vụ bị dừng...): sau [`WAIT_EXIT_GRACE`] nếu vẫn không có
    /// lượt nào thì chốt stream `background_wait` thành `done`.
    fn schedule_wait_exit(self: &Arc<Self>) {
        let epoch = self.wait_epoch.fetch_add(1, Ordering::SeqCst) + 1;
        let me = Arc::clone(self);
        tokio::spawn(async move {
            tokio::time::sleep(WAIT_EXIT_GRACE).await;
            if me.wait_epoch.load(Ordering::SeqCst) != epoch
                || me.is_busy()
                || me.has_background_tasks()
            {
                return;
            }
            me.finish_wait();
        });
    }

    /// Chốt stream đang `background_wait` thành `done` (không còn tác vụ nền, không có lượt tự sinh)
    fn finish_wait(&self) {
        let cid = self.cid();
        if cid.is_empty() {
            return;
        }
        // Lượt Zalo đang chờ tác vụ nền: tác vụ đã hết (hoặc bị dừng) mà không có lượt tự sinh nào nữa,
        // gửi kết quả đang giữ của lượt rồi mở khóa nhóm. Không có lượt Zalo thì không làm gì.
        let held = self
            .state
            .active_streams
            .lock()
            .ok()
            .and_then(|streams| streams.get(&cid).cloned());
        if let Some(s) = held.as_ref() {
            if s.active_step_type == "background_wait" || s.active_step_type == "stopped" {
                let stopped = s.active_step_type == "stopped";
                let (text, error) = (s.streaming_text.clone(), s.error.clone());
                let cid_zalo = cid.clone();
                let (text_tg, error_tg) = (text.clone(), error.clone());
                tokio::task::spawn_blocking(move || {
                    crate::zalobot::reply::on_background_settled(&cid_zalo, stopped, &text, &error);
                    crate::telegram::reply::on_background_settled(
                        &cid_zalo, stopped, &text_tg, &error_tg,
                    );
                });
            }
        }
        let mut updated = None;
        if let Ok(mut streams) = self.state.active_streams.lock() {
            if let Some(s) = streams.get_mut(&cid) {
                if s.active_step_type == "background_wait" {
                    s.is_running = false;
                    s.active_step_type = "done".to_string();
                    s.background_tasks.clear();
                    updated = Some(s.clone());
                }
            }
        }
        if let Some(st) = updated {
            self.state.broadcast_stream_state(&st);
            self.state.broadcast_session_update(&cid);
            let state = self.state.clone();
            tokio::spawn(async move {
                tokio::time::sleep(Duration::from_secs(6)).await;
                let mut removed = false;
                if let Ok(mut streams) = state.active_streams.lock() {
                    if streams.get(&cid).is_some_and(|s| !s.is_running) {
                        streams.remove(&cid);
                        removed = true;
                    }
                }
                if removed {
                    state.broadcast_session_update(&cid);
                }
            });
        }
    }

    /// Dừng mọi tác vụ nền bằng `control_request stop_task` (như SDK). Trả `true` nếu có tác vụ để dừng.
    pub(crate) fn stop_background_tasks(self: &Arc<Self>) -> bool {
        // Lần đánh thức không có lệnh hủy trong giao thức stream-json: dừng cả tiến trình để CLI không tự sinh lượt
        // sau khi người dùng đã dừng. Tác vụ nền cũng mất theo tiến trình.
        let had_wakeup = self
            .wakeup
            .lock()
            .map(|mut w| w.take().is_some())
            .unwrap_or(false);
        if had_wakeup {
            super::finish::terminate_turn_process(self.pid);
            return true;
        }
        let tasks = self.bg_snapshot();
        if tasks.is_empty() {
            return false;
        }
        let me = Arc::clone(self);
        tokio::spawn(async move {
            for t in tasks {
                let line = stop_task_line(&t.id);
                if let Err(e) = claude_channel::write_line(&me.stdin, &line).await {
                    eprintln!(
                        "[CLAUDE_SESSION] conv='{}' không gửi được stop_task {}: {e}",
                        me.cid(),
                        t.id
                    );
                }
            }
        });
        true
    }

    /// Cuộc hội thoại mới: CLI vừa báo id, đăng ký tiến trình dưới id đó để các lượt sau tìm được
    fn adopt_cid(self: &Arc<Self>, tid: &str) {
        if is_placeholder(tid) {
            return;
        }
        let Ok(mut cid) = self.cid.lock() else {
            return;
        };
        if !is_placeholder(&cid) {
            return;
        }
        *cid = tid.to_string();
        claude_channel::register(&self.state, tid, &self.stdin);
        register(tid, self);
        eprintln!(
            "[CLAUDE_SESSION] conv='{tid}' đăng ký tiến trình (pid {})",
            self.pid
        );
    }

    /// Dấu câu hỏi (AskUserQuestion) của lượt đang chạy: xóa phần văn bản đã nói trước câu hỏi
    fn mark_asked(&self) {
        let Ok(mut turn) = self.turn.lock() else {
            return;
        };
        if let Some(active) = turn.as_mut() {
            active.st.committed.clear();
            active.st.live.clear();
            active.st.thinking_text.clear();
            active.st.asked_question = true;
            let tid = active.st.tracked_id.clone();
            if !tid.is_empty() {
                active
                    .ctx
                    .emit(&tid, String::new(), "tool_use", String::new());
            }
        }
    }
}

/// Chưa có id thật của cuộc hội thoại: rỗng, `new` (cuộc hội thoại mới) hoặc `sim-…` (mô phỏng)
/// Dòng `control_request` dừng một tác vụ nền (cùng giao thức SDK `stopTask`)
pub(crate) fn stop_task_line(task_id: &str) -> String {
    let mut line = json!({
        "type": "control_request",
        "request_id": format!("stop-task-{task_id}"),
        "request": { "subtype": "stop_task", "task_id": task_id },
    })
    .to_string();
    line.push('\n');
    line
}

/// Một phần tử của `background_tasks_changed.tasks`
fn parse_background_task(v: &Value) -> Option<BackgroundTask> {
    let id = v.get("task_id").and_then(Value::as_str)?.to_string();
    let started_at = v
        .get("start_time")
        .and_then(Value::as_i64)
        .and_then(chrono::DateTime::from_timestamp_millis)
        .unwrap_or_else(chrono::Utc::now)
        .to_rfc3339();
    Some(BackgroundTask {
        id,
        description: v
            .get("description")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string(),
        started_at,
    })
}

/// Áp một sự kiện `system/*` lên danh sách tác vụ nền (hàm thuần, có test).
/// `background_tasks_changed` là danh sách đầy đủ; `task_started` chỉ tính khi tác vụ đã chạy nền
/// (`is_backgrounded`); `task_notification` (xong, lỗi hoặc bị dừng) gỡ tác vụ.
fn apply_background_event(tasks: &mut Vec<BackgroundTask>, subtype: &str, map: &Value) {
    match subtype {
        "background_tasks_changed" => {
            *tasks = map
                .get("tasks")
                .and_then(Value::as_array)
                .map(|a| a.iter().filter_map(parse_background_task).collect())
                .unwrap_or_default();
        }
        "task_started" => {
            if map.get("is_backgrounded").and_then(Value::as_bool) == Some(true) {
                if let Some(t) = parse_background_task(map) {
                    if !tasks.iter().any(|x| x.id == t.id) {
                        tasks.push(t);
                    }
                }
            }
        }
        "task_notification" => {
            if let Some(id) = map.get("task_id").and_then(Value::as_str) {
                tasks.retain(|t| t.id != id);
            }
        }
        _ => {}
    }
}

/// Lấy mọi tiến trình đang đăng ký cho một `cid` (có thể thuộc tài khoản chính hoặc sandbox).
fn sessions_for_cid(cid: &str) -> Vec<Arc<ClaudeSession>> {
    registry()
        .lock()
        .map(|m| {
            m.iter()
                .filter(|((k_cid, _), _)| k_cid == cid)
                .map(|(_, s)| Arc::clone(s))
                .collect()
        })
        .unwrap_or_default()
}

/// Dừng mọi tác vụ nền của cuộc hội thoại. `false` khi không có tiến trình hoặc không có tác vụ nào.
pub(crate) fn stop_background(cid: &str) -> bool {
    let mut stopped = false;
    for session in sessions_for_cid(cid) {
        stopped |= session.stop_background_tasks();
    }
    stopped
}

fn is_placeholder(cid: &str) -> bool {
    cid.is_empty() || cid == "new" || cid.starts_with("sim-")
}

fn register(cid: &str, session: &Arc<ClaudeSession>) {
    if let Ok(mut map) = registry().lock() {
        map.insert(
            (cid.to_string(), session.account.clone()),
            Arc::clone(session),
        );
    }
}

/// Gỡ tiến trình khỏi bảng theo `(cid, account)` (chỉ khi vẫn là tiến trình này) và gỡ kênh hỏi đáp
fn forget(cid: &str, session: &Arc<ClaudeSession>) {
    let key = (cid.to_string(), session.account.clone());
    if let Ok(mut map) = registry().lock() {
        if map.get(&key).is_some_and(|s| Arc::ptr_eq(s, session)) {
            map.remove(&key);
        }
    }
    claude_channel::unregister(&session.state, cid, &session.stdin);
}

/// Tài khoản sandbox còn phiên nào đang chạy lượt hay không (dùng để trả 409 khi xóa tài khoản).
#[allow(dead_code)]
pub(crate) fn has_busy_session_for_account(account_id: &str) -> bool {
    let Some(target) = normalize_account(Some(account_id)) else {
        return false;
    };
    registry()
        .lock()
        .map(|m| {
            m.iter()
                .any(|((_, acc), s)| acc.as_deref() == Some(target.as_str()) && s.is_busy())
        })
        .unwrap_or(false)
}

/// Đóng và dừng mọi tiến trình Claude của một tài khoản sandbox (`killpg` SIGTERM → leo thang SIGKILL).
#[allow(dead_code)]
pub(crate) async fn shutdown_account(account_id: &str) -> usize {
    let Some(target) = normalize_account(Some(account_id)) else {
        return 0;
    };
    let sessions: Vec<Arc<ClaudeSession>> = registry()
        .lock()
        .map(|m| {
            m.iter()
                .filter(|((_, acc), _)| acc.as_deref() == Some(target.as_str()))
                .map(|(_, s)| Arc::clone(s))
                .collect()
        })
        .unwrap_or_default();
    let count = sessions.len();
    for session in sessions {
        let cid = session.cid();
        if !cid.is_empty() {
            forget(&cid, &session);
        }
        close_stdin(&session.stdin).await;
        super::finish::terminate_turn_process(session.pid);
    }
    count
}

async fn close_stdin(stdin: &SharedStdin) {
    claude_channel::close_stdin(stdin).await;
}

/// Dòng `control_request` yêu cầu dừng lượt đang chạy (cùng giao thức extension Claude Code dùng)
pub(crate) fn interrupt_line(request_id: &str) -> String {
    let mut line = json!({
        "type": "control_request",
        "request_id": request_id,
        "request": { "subtype": "interrupt" },
    })
    .to_string();
    line.push('\n');
    line
}

/// Tiến trình Claude của cuộc hội thoại còn đang giữ một lượt (stream có thể đã chốt nhưng CLI chưa phát `result`).
/// Lượt mới gửi vào lúc này sẽ bị chèn (steer) vào tiến trình cũ thay vì dựng lại với cấu hình mới.
pub(crate) fn session_busy(cid: &str) -> bool {
    sessions_for_cid(cid).into_iter().any(|s| s.is_busy())
}

/// Dừng lượt đang chạy của cuộc hội thoại bằng `control_request interrupt`. Tiến trình được GIỮ LẠI: CLI ghi
/// `[Request interrupted by user]` vào transcript để đóng `tool_use` dở, phát `result` (kết thúc lượt) và vẫn nhận
/// lượt sau trong cùng ngữ cảnh. Nếu lượt chưa kết thúc sau [`INTERRUPT_WAIT`] thì dừng cả nhóm tiến trình.
/// Trả `false` khi không có tiến trình nào đang chạy lượt của cuộc hội thoại này.
pub(crate) fn interrupt(cid: &str) -> bool {
    let mut interrupted = false;
    for session in sessions_for_cid(cid) {
        if !session.is_busy() {
            continue;
        }
        let seq = session.turn_seq.load(Ordering::SeqCst);
        tokio::spawn(async move {
            let line = interrupt_line(&format!("interrupt-{seq}"));
            if let Err(e) = claude_channel::write_line(&session.stdin, &line).await {
                eprintln!(
                    "[CLAUDE_SESSION] conv='{}' không gửi được interrupt ({e}), dừng tiến trình {}",
                    session.cid(),
                    session.pid
                );
                super::finish::terminate_turn_process(session.pid);
                return;
            }
            tokio::time::sleep(INTERRUPT_WAIT).await;
            if session.turn_seq.load(Ordering::SeqCst) == seq && session.is_busy() {
                eprintln!(
                    "[CLAUDE_SESSION] conv='{}' lượt chưa dừng sau interrupt, dừng tiến trình {}",
                    session.cid(),
                    session.pid
                );
                super::finish::terminate_turn_process(session.pid);
            }
        });
        interrupted = true;
    }
    interrupted
}

/// Chờ tiến trình của cuộc hội thoại hết lượt đang giữ, tối đa `max`. Chỉ chờ, không dừng gì khi hết hạn.
pub(crate) async fn wait_idle(cid: &str, max: Duration) {
    let deadline = Instant::now() + max;
    while session_busy(cid) && Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

/// Yêu cầu `can_use_tool` cho tool `ExitPlanMode` (trình kế hoạch để người dùng duyệt)
fn is_plan_request(map: &Value) -> bool {
    map.pointer("/request/subtype").and_then(Value::as_str) == Some("can_use_tool")
        && map.pointer("/request/tool_name").and_then(Value::as_str)
            == Some(claude_channel::PLAN_TOOL)
}

/// Người dùng đã trả lời kế hoạch (duyệt hoặc góp ý): CLI làm tiếp trong cùng tiến trình. Mở lại lượt để các sự kiện
/// sau đó được hiển thị; không có tiến trình thì không làm gì.
pub(crate) fn reopen_after_plan(cid: &str) {
    for session in sessions_for_cid(cid) {
        let Ok(mut turn) = session.turn.lock() else {
            continue;
        };
        if turn.is_some() {
            continue;
        }
        *turn = session.begin_autonomous_turn();
        if let Some(active) = turn.as_ref() {
            active
                .ctx
                .emit(cid, String::new(), "starting", String::new());
        }
        break;
    }
}

/// Đọc stdout của tiến trình đến khi nó thoát
async fn read_loop(session: Arc<ClaudeSession>, stdout: ChildStdout, mut child: Child) {
    let mut lines = BufReader::new(stdout).lines();
    while let Ok(Some(line)) = lines.next_line().await {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let Ok(map) = serde_json::from_str::<Value>(trimmed) else {
            continue;
        };
        let kind = map
            .get("type")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        if kind == "control_request" {
            let cid = session.cid();
            let plan = is_plan_request(&map);
            let asked = handle_claude_control(&session.state, &session.stdin, &cid, &map).await;
            if asked {
                session.mark_asked();
            }
            // Kế hoạch đã trình: lượt dừng ở trạng thái xong, yêu cầu duyệt vẫn được giữ (xem `end_turn_for_plan`)
            if plan
                && !cid.is_empty()
                && claude_channel::has_permission_pending(&session.state, &cid)
            {
                session.end_turn_for_plan();
            }
            continue;
        }
        session.on_event(&map, &kind);
    }
    let status = child.wait().await;
    session.finish_active(format!("tiến trình Claude đã thoát ({status:?})"));
    // Tiến trình đã thoát thì các tác vụ nền và lần đánh thức của nó cũng không còn: thoát trạng thái chờ
    if let Ok(mut t) = session.bg_tasks.lock() {
        t.clear();
    }
    if let Ok(mut w) = session.wakeup.lock() {
        *w = None;
    }
    session.finish_wait();
    let cid = session.cid();
    if !cid.is_empty() {
        forget(&cid, &session);
    }
}

async fn drain_stderr(session: Arc<ClaudeSession>, stderr: ChildStderr) {
    let mut lines = BufReader::new(stderr).lines();
    while let Ok(Some(line)) = lines.next_line().await {
        let line = line.trim().to_string();
        if line.is_empty() {
            continue;
        }
        if let Ok(mut tail) = session.stderr_tail.lock() {
            tail.push_back(line.chars().take(300).collect());
            while tail.len() > STDERR_KEEP {
                tail.pop_front();
            }
        }
    }
}

/// Đóng các tiến trình rảnh quá lâu. Chạy nền, mỗi `REAP_EVERY`.
async fn reap_loop() {
    loop {
        tokio::time::sleep(REAP_EVERY).await;
        let candidates: Vec<(String, Arc<ClaudeSession>)> = registry()
            .lock()
            .map(|m| {
                m.iter()
                    .map(|((cid, _), v)| (cid.clone(), Arc::clone(v)))
                    .collect()
            })
            .unwrap_or_default();
        for (cid, session) in candidates {
            if session.is_busy() {
                continue;
            }
            if session.has_background_tasks() {
                // Tác vụ nền có thể chạy lâu hơn IDLE_TIMEOUT. Hết tác vụ thì
                // on_background_changed chờ CLI mở lượt tiếp theo trước khi chốt.
                session.expire_background(chrono::Utc::now());
                continue;
            }
            let idle = session
                .last_used
                .lock()
                .map(|t| t.elapsed() > IDLE_TIMEOUT)
                .unwrap_or(false);
            // Đang chờ người dùng duyệt kế hoạch/quyền thì giữ tiến trình: đóng sẽ mất yêu cầu đang chờ
            if idle
                && !session.is_busy()
                && !session.has_background_tasks()
                && !claude_channel::has_permission_pending(&session.state, &cid)
            {
                forget(&cid, &session);
                close_stdin(&session.stdin).await;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(v: &[&str]) -> Vec<String> {
        v.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn spec_ignores_resume_id_only() {
        let a = spec_of(&args(&[
            "--model",
            "x",
            "--resume",
            "id-1",
            "--add-dir",
            "/p",
        ]));
        let b = spec_of(&args(&[
            "--model",
            "x",
            "--resume",
            "id-2",
            "--add-dir",
            "/p",
        ]));
        let c = spec_of(&args(&[
            "--model",
            "y",
            "--resume",
            "id-1",
            "--add-dir",
            "/p",
        ]));
        assert_eq!(a, b);
        assert_ne!(a, c);
        assert_eq!(a, args(&["--model", "x", "--add-dir", "/p"]));
    }

    #[test]
    fn interrupt_line_matches_extension_control_request() {
        let v: Value = serde_json::from_str(interrupt_line("interrupt-3").trim()).unwrap();
        assert_eq!(v["type"], "control_request");
        assert_eq!(v["request_id"], "interrupt-3");
        assert_eq!(v["request"]["subtype"], "interrupt");
    }

    #[test]
    fn spec_without_resume_is_unchanged() {
        let a = args(&["--model", "x"]);
        assert_eq!(spec_of(&a), a);
    }

    fn task(id: &str) -> Value {
        json!({"task_id": id, "run_id": "r", "task_type": "local_bash",
               "description": format!("lệnh {id}"), "start_time": 1796987935089i64})
    }

    #[test]
    fn background_tasks_changed_replaces_the_whole_list() {
        let mut tasks = Vec::new();
        let ev = json!({"type": "system", "subtype": "background_tasks_changed",
                        "tasks": [task("a"), task("b")]});
        apply_background_event(&mut tasks, "background_tasks_changed", &ev);
        assert_eq!(
            tasks.iter().map(|t| t.id.as_str()).collect::<Vec<_>>(),
            ["a", "b"]
        );
        assert_eq!(tasks[0].description, "lệnh a");
        assert!(
            tasks[0].started_at.starts_with("2026-12-"),
            "start_time (ms) đổi sang RFC3339"
        );

        let empty = json!({"type": "system", "subtype": "background_tasks_changed", "tasks": []});
        apply_background_event(&mut tasks, "background_tasks_changed", &empty);
        assert!(tasks.is_empty());
    }

    #[test]
    fn task_started_counts_only_when_backgrounded() {
        let mut tasks = Vec::new();
        // Lệnh foreground đang chạy trong lượt: chưa phải tác vụ nền
        let fg = json!({"task_id": "fg1", "description": "foreground", "is_backgrounded": false});
        apply_background_event(&mut tasks, "task_started", &fg);
        assert!(tasks.is_empty());
        let bg = json!({"task_id": "bg1", "description": "nền", "is_backgrounded": true});
        apply_background_event(&mut tasks, "task_started", &bg);
        apply_background_event(&mut tasks, "task_started", &bg);
        assert_eq!(tasks.len(), 1, "gửi lại cùng task_id không nhân đôi");
    }

    #[test]
    fn task_notification_removes_finished_stopped_or_failed_tasks() {
        let mut tasks = Vec::new();
        let ev = json!({"tasks": [task("a"), task("b")]});
        apply_background_event(&mut tasks, "background_tasks_changed", &ev);
        for status in ["completed", "stopped", "failed"] {
            let mut t = tasks.clone();
            let n = json!({"task_id": "a", "status": status});
            apply_background_event(&mut t, "task_notification", &n);
            assert_eq!(
                t.iter().map(|x| x.id.as_str()).collect::<Vec<_>>(),
                ["b"],
                "{status}"
            );
        }
        // Sự kiện không liên quan không đổi danh sách
        apply_background_event(&mut tasks, "task_updated", &json!({"task_id": "a"}));
        assert_eq!(tasks.len(), 2);
    }

    #[test]
    fn only_exit_plan_permission_requests_are_plan_requests() {
        let plan = json!({"type": "control_request", "request": {"subtype": "can_use_tool", "tool_name": "ExitPlanMode"}});
        let bash = json!({"type": "control_request", "request": {"subtype": "can_use_tool", "tool_name": "Bash"}});
        let ask = json!({"type": "control_request", "request": {"subtype": "can_use_tool", "tool_name": "AskUserQuestion"}});
        let other = json!({"type": "control_request", "request": {"subtype": "interrupt"}});
        assert!(is_plan_request(&plan));
        assert!(!is_plan_request(&bash));
        assert!(!is_plan_request(&ask));
        assert!(!is_plan_request(&other));
    }

    #[test]
    fn background_task_is_live_only_within_max_age() {
        let now = chrono::DateTime::parse_from_rfc3339("2026-12-22T06:00:00Z")
            .unwrap()
            .with_timezone(&chrono::Utc);
        // Mới bắt đầu: còn sống
        assert!(task_is_live("2026-12-22T05:30:00Z", now));
        // Quá 2 giờ: mồ côi, không còn giữ tiến trình
        assert!(!task_is_live("2026-12-22T03:30:00Z", now));
        // Không đọc được thời điểm: giữ như trước
        assert!(task_is_live("không phải thời gian", now));
    }

    #[test]
    fn stop_task_line_matches_sdk_control_request() {
        let line = stop_task_line("abc");
        assert!(line.ends_with('\n'));
        let v: Value = serde_json::from_str(line.trim()).unwrap();
        assert_eq!(v["type"], "control_request");
        assert_eq!(v["request"]["subtype"], "stop_task");
        assert_eq!(v["request"]["task_id"], "abc");
        assert_eq!(v["request_id"], "stop-task-abc");
    }

    fn assistant_with(tool_input: Option<Value>) -> Value {
        let mut content = vec![json!({"type": "text", "text": "đang chờ"})];
        if let Some(input) = tool_input {
            content.push(json!({"type": "tool_use", "id": "t1",
                "name": "ScheduleWakeup", "input": input}));
        }
        json!({"type": "assistant", "message": {"content": content}})
    }

    #[test]
    fn schedule_wakeup_is_parsed_with_clamped_delay() {
        let calls = wakeup_calls_in(&assistant_with(Some(
            json!({"delaySeconds": 600, "reason": "  kiểm tra kế hoạch  ", "prompt": "x"}),
        )));
        assert_eq!(
            calls,
            vec![WakeupCall::Schedule {
                delay_secs: 600,
                reason: "kiểm tra kế hoạch".to_string(),
            }]
        );
        // Dưới 60 giây hoặc trên 1 giờ thì kẹp vào giới hạn của công cụ
        let short = wakeup_calls_in(&assistant_with(Some(json!({"delaySeconds": 5}))));
        assert!(matches!(
            short[0],
            WakeupCall::Schedule { delay_secs: 60, .. }
        ));
        let long = wakeup_calls_in(&assistant_with(Some(json!({"delaySeconds": 99999}))));
        assert!(matches!(
            long[0],
            WakeupCall::Schedule {
                delay_secs: 3600,
                ..
            }
        ));
        // Số thực cũng đọc được
        let float = wakeup_calls_in(&assistant_with(Some(json!({"delaySeconds": 120.0}))));
        assert!(matches!(
            float[0],
            WakeupCall::Schedule {
                delay_secs: 120,
                ..
            }
        ));
    }

    #[test]
    fn stop_wakeup_and_unrelated_tools_are_recognized() {
        assert_eq!(
            wakeup_calls_in(&assistant_with(Some(json!({"stop": true})))),
            vec![WakeupCall::Stop]
        );
        // Tin không có ScheduleWakeup (hoặc công cụ khác) không tạo lần hẹn nào
        assert!(wakeup_calls_in(&assistant_with(None)).is_empty());
        let other = json!({"type": "assistant", "message": {"content": [
            {"type": "tool_use", "name": "Bash", "input": {"command": "ls"}}]}});
        assert!(wakeup_calls_in(&other).is_empty());
    }

    #[tokio::test]
    async fn background_wait_survives_deploy_and_expires_only_stale_entries() {
        let (_, io) = socketioxide::SocketIo::new_layer();
        let state = AppState::new(io);
        let cid = "claude-bg-deploy";
        let session = dummy_session(&state, cid, vec![], "/p", None, false, 0);
        let now = chrono::Utc::now();
        state.active_streams.lock().unwrap().insert(
            cid.into(),
            crate::models::ChatTurnStreamState {
                conversation_id: cid.into(),
                active_step_type: "background_wait".into(),
                is_running: true,
                ..Default::default()
            },
        );
        *session.wakeup.lock().unwrap() = Some(PendingWakeup {
            due: now + chrono::Duration::minutes(1),
            reason: String::new(),
            set_at: now,
        });
        session.track_background("background_tasks_changed", &json!({"tasks": [
            {"task_id": "deploy", "start_time": now.timestamp_millis()},
            {"task_id": "old", "start_time": (now - chrono::Duration::hours(2)).timestamp_millis()}
        ]}));
        session.expire_background(now + chrono::Duration::minutes(12));
        let snapshot = || state.active_streams.lock().unwrap()[cid].clone();
        let stream = snapshot();
        assert!(stream.is_running);
        assert_eq!(stream.active_step_type, "background_wait");
        assert_eq!(stream.background_tasks.len(), 1);
        assert_eq!(stream.background_tasks[0].id, "deploy");
        assert_eq!(session.wait_epoch.load(Ordering::SeqCst), 0);

        session.track_background(
            "task_notification",
            &json!({"task_id":"deploy","status":"completed"}),
        );
        assert!(snapshot().is_running, "chờ CLI tự sinh lượt");
        tokio::time::sleep(WAIT_EXIT_GRACE + Duration::from_millis(100)).await;
        assert!(!snapshot().is_running);
        assert_eq!(snapshot().active_step_type, "done");
    }

    #[tokio::test]
    async fn wakeup_keeps_wait_alive_until_due_plus_grace() {
        let (_, io) = socketioxide::SocketIo::new_layer();
        let state = AppState::new(io);
        let session = dummy_session(&state, "claude-bg-wakeup", vec![], "/p", None, false, 0);
        let now = chrono::Utc::now();
        let due = now + chrono::Duration::minutes(30);
        *session.wakeup.lock().unwrap() = Some(PendingWakeup {
            due,
            reason: String::new(),
            set_at: now,
        });
        session.expire_background(now + chrono::Duration::minutes(11));
        assert!(session.has_background_tasks());
        session.expire_background(due + chrono::Duration::minutes(4));
        assert!(session.has_background_tasks());
        session.expire_background(due + chrono::Duration::minutes(5));
        assert!(!session.has_background_tasks());
    }

    #[test]
    fn wakeup_line_describes_the_due_time_and_reason() {
        let due = chrono::DateTime::parse_from_rfc3339("2026-12-22T06:30:00Z")
            .unwrap()
            .with_timezone(&chrono::Utc);
        let w = PendingWakeup {
            due,
            reason: "kiểm tra build".to_string(),
            set_at: due - chrono::Duration::minutes(30),
        };
        let at = due
            .with_timezone(&chrono::Local)
            .format("%H:%M")
            .to_string();
        let task = wakeup_task(&w);
        assert!(task.id.starts_with(WAKEUP_ID_PREFIX));
        assert_eq!(
            task.description,
            format!("Đánh thức lúc {at}: kiểm tra build")
        );
        // Không có lý do thì chỉ còn giờ đánh thức
        let bare = PendingWakeup {
            reason: String::new(),
            ..w
        };
        assert_eq!(
            wakeup_task(&bare).description,
            format!("Đánh thức lúc {at}")
        );
    }

    #[test]
    fn spec_changes_when_account_changes_and_main_stays_compatible() {
        let base = args(&["--model", "sonnet", "--resume", "conv-1", "--add-dir", "/p"]);
        let main_none = spec_of_for(&base, None);
        let main_lit = spec_of_for(&base, Some("main"));
        let sb_a = spec_of_for(&base, Some("sb-111111111111"));
        let sb_b = spec_of_for(&base, Some("sb-222222222222"));
        assert_eq!(main_none, spec_of(&base));
        assert_eq!(main_none, main_lit);
        assert_ne!(main_none, sb_a);
        assert_ne!(sb_a, sb_b);
    }

    #[test]
    fn claude_chat_sandbox_spec_binds_project_rw_and_survives_restart() {
        let profile = cli_sandbox::profile_with_base_dir(
            CliKind::Claude,
            "sb-0123456789ab",
            Path::new("/var/lib/muop"),
            PathBuf::from("/home/tester"),
        )
        .unwrap();
        let spec = claude_chat_sandbox_spec(&profile, "/work/proj-a");
        assert!(!spec.die_with_parent);
        assert!(!spec.use_keyring);
        assert_eq!(spec.chdir.as_deref(), Some(Path::new("/work/proj-a")));
        assert!(spec
            .project_dirs
            .iter()
            .any(|p| p == Path::new("/work/proj-a")));
    }

    fn dummy_session(
        state: &AppState,
        cid: &str,
        spec: Vec<String>,
        cwd: &str,
        account: Option<&str>,
        busy: bool,
        pid: u32,
    ) -> Arc<ClaudeSession> {
        let turn = if busy {
            let ctx = TurnCtx {
                state: state.clone(),
                pid,
                cwd: cwd.to_string(),
                prompt: "hi".to_string(),
                started_at: chrono::Utc::now().to_rfc3339(),
                model: "claude-sonnet-5-5".to_string(),
                request: serde_json::from_value(json!({})).unwrap(),
                attempt: 0,
                provider: Provider::ClaudeCli,
                autonomous: false,
                delegated_root: None,
            };
            Some(ActiveTurn {
                ctx,
                st: fresh_state(cid.to_string(), None),
            })
        } else {
            None
        };
        Arc::new(ClaudeSession {
            state: state.clone(),
            cid: Mutex::new(cid.to_string()),
            spec,
            account: normalize_account(account),
            cwd: cwd.to_string(),
            stdin: Arc::new(tokio::sync::Mutex::new(None)),
            pid,
            turn: Mutex::new(turn),
            turn_seq: AtomicU64::new(1),
            stderr_tail: Mutex::new(VecDeque::new()),
            last_used: Mutex::new(Instant::now()),
            template: Mutex::new(None),
            bg_tasks: Mutex::new(Vec::new()),
            wakeup: Mutex::new(None),
            wait_epoch: AtomicU64::new(0),
        })
    }

    #[tokio::test]
    async fn lookup_for_closes_idle_session_on_account_switch() {
        let (_layer, io) = socketioxide::SocketIo::new_layer();
        let state = AppState::new(io);
        let cid = format!("cl1-switch-{}", uuid::Uuid::new_v4().simple());
        let base_args = args(&["--model", "sonnet", "--add-dir", "/p"]);
        let spec_main = spec_of_for(&base_args, None);
        let spec_sb = spec_of_for(&base_args, Some("sb-aaaaaaaaaaaa"));

        let s_main = dummy_session(&state, &cid, spec_main.clone(), "/p", None, false, 90001);
        register(&cid, &s_main);

        // Cùng tài khoản Main + cùng cấu hình → dùng lại
        assert!(matches!(
            lookup_for(&cid, &spec_main, "/p", None).await,
            Lookup::Reuse(ref s) if Arc::ptr_eq(s, &s_main)
        ));

        // Đổi sang tài khoản sandbox → đóng tiến trình cũ (gỡ khỏi registry) và yêu cầu Spawn
        assert!(matches!(
            lookup_for(&cid, &spec_sb, "/p", Some("sb-aaaaaaaaaaaa")).await,
            Lookup::Spawn
        ));
        assert!(
            sessions_for_cid(&cid).is_empty(),
            "tiến trình cũ của Main phải đã được gỡ khi đổi tài khoản"
        );
    }

    #[tokio::test]
    async fn two_accounts_with_same_conversation_id_never_share_process() {
        let (_layer, io) = socketioxide::SocketIo::new_layer();
        let state = AppState::new(io);
        let cid = format!("cl1-iso-{}", uuid::Uuid::new_v4().simple());
        let base_args = args(&["--model", "sonnet", "--add-dir", "/p"]);
        let spec_a = spec_of_for(&base_args, Some("sb-111111111111"));
        let spec_b = spec_of_for(&base_args, Some("sb-222222222222"));

        // Tài khoản A đang bận trên `cid`
        let s_a = dummy_session(
            &state,
            &cid,
            spec_a.clone(),
            "/p",
            Some("sb-111111111111"),
            true,
            90101,
        );
        register(&cid, &s_a);

        // Tài khoản B tra cứu cùng `cid` → KHÔNG nhận Busy(s_a) mà phải Spawn tiến trình riêng
        assert!(matches!(
            lookup_for(&cid, &spec_b, "/p", Some("sb-222222222222")).await,
            Lookup::Spawn
        ));
        // Tài khoản A vẫn nhận đúng Busy(s_a)
        assert!(matches!(
            lookup_for(&cid, &spec_a, "/p", Some("sb-111111111111")).await,
            Lookup::Busy(ref s) if Arc::ptr_eq(s, &s_a)
        ));

        // Đăng ký thêm tiến trình cho B trên cùng `cid`: cả hai cùng tồn tại, tra cứu không lẫn nhau
        let s_b = dummy_session(
            &state,
            &cid,
            spec_b.clone(),
            "/p",
            Some("sb-222222222222"),
            false,
            90102,
        );
        register(&cid, &s_b);

        assert!(matches!(
            lookup_for(&cid, &spec_b, "/p", Some("sb-222222222222")).await,
            Lookup::Reuse(ref s) if Arc::ptr_eq(s, &s_b)
        ));
        assert!(matches!(
            lookup_for(&cid, &spec_a, "/p", Some("sb-111111111111")).await,
            Lookup::Busy(ref s) if Arc::ptr_eq(s, &s_a)
        ));
        assert_eq!(s_a.account(), Some("sb-111111111111"));
        assert_eq!(s_b.account(), Some("sb-222222222222"));
        assert!(has_busy_session_for_account("sb-111111111111"));
        assert!(!has_busy_session_for_account("sb-222222222222"));

        // Dọn registry sau test
        forget(&cid, &s_a);
        forget(&cid, &s_b);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn terminate_turn_process_cleans_up_bwrap_group_without_orphans() {
        if cli_sandbox::bwrap_bin().is_err() {
            return;
        }
        let base = std::env::temp_dir().join(format!(
            "muop-cl1-killpg-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        let proj = base.join("proj");
        std::fs::create_dir_all(&proj).unwrap();
        let profile = cli_sandbox::profile_with_base_dir(
            CliKind::Claude,
            "sb-333333333333",
            &base,
            crate::infra::paths::home_dir(),
        )
        .unwrap();
        profile.ensure_dirs().unwrap();
        let spec = claude_chat_sandbox_spec(&profile, &proj.to_string_lossy());
        let mut cmd = cli_sandbox::wrap_cli_command_for_profile(
            CliKind::Claude,
            &profile,
            "/bin/sh",
            ["-c", "sleep 60 & wait"],
            &spec,
            &[],
        )
        .unwrap();
        let mut child = cmd
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn bwrap");
        let pid = child.id();
        std::thread::sleep(Duration::from_millis(250));
        crate::chat::finish::terminate_turn_process(pid);
        let _ = child.wait();
        std::thread::sleep(Duration::from_millis(200));
        let left = std::process::Command::new("sh")
            .args([
                "-c",
                &format!("pgrep -g {pid} >/dev/null && echo alive || echo dead"),
            ])
            .output()
            .expect("pgrep");
        assert_eq!(
            String::from_utf8_lossy(&left.stdout).trim(),
            "dead",
            "nhóm bwrap phải được dọn sạch không còn tiến trình mồ côi"
        );
        let _ = std::fs::remove_dir_all(&base);
    }
}
