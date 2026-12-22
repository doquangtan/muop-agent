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

use super::claude_channel::{self, SharedStdin};
use super::events::handle_claude_event;
use super::finish::finish_turn;
use super::provider::Provider;
use super::start::handle_claude_control;
use super::state::AppState;
use super::turn::{TurnCtx, TurnState};
use crate::models::BackgroundTask;
use serde_json::json;
use serde_json::Value;
use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, Once, OnceLock};
use std::time::{Duration, Instant};
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::{Child, ChildStderr, ChildStdin, ChildStdout};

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
/// Trần sau `result` khi còn tác vụ nền (cùng trần 10 phút của extension Claude Code). Hết trần thì stream chốt
/// `done`; tiến trình và tác vụ vẫn chạy, lượt tự sinh sau đó vẫn được theo dõi như lượt thường.
const BG_RUN_END_CEILING: Duration = Duration::from_secs(10 * 60);
/// Tác vụ nền cũ hơn mức này không còn giữ tiến trình sống (tác vụ đã mồ côi, không có thông báo kết thúc).
const BG_TASK_MAX_AGE_SECS: i64 = 2 * 60 * 60;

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
    /// Tham số khởi động (không gồm `--resume`) để biết có dùng lại được không
    spec: Vec<String>,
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
    /// Tăng mỗi khi có lượt bắt đầu hoặc bộ hẹn giờ thoát chờ bị thay: hẹn giờ cũ tự bỏ
    wait_epoch: AtomicU64,
}

type Registry = Mutex<HashMap<String, Arc<ClaudeSession>>>;

fn registry() -> &'static Registry {
    static REGISTRY: OnceLock<Registry> = OnceLock::new();
    REGISTRY.get_or_init(|| Mutex::new(HashMap::new()))
}

static REAPER: Once = Once::new();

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

/// Tra cứu tiến trình của cuộc hội thoại cho lượt mới. Tiến trình rảnh nhưng khác cấu hình thì đóng luôn.
pub(crate) async fn lookup(cid: &str, spec: &[String], cwd: &str) -> Lookup {
    let existing = registry().lock().ok().and_then(|m| m.get(cid).cloned());
    let Some(session) = existing else {
        eprintln!("[CLAUDE_SESSION] conv='{cid}' chưa có tiến trình sống, spawn mới");
        return Lookup::Spawn;
    };
    if session.is_busy() {
        return Lookup::Busy(session);
    }
    if session.spec != spec || session.cwd != cwd {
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
    Lookup::Reuse(session)
}

/// Đăng ký tiến trình của một cuộc hội thoại và bắt đầu đọc. Lượt đầu nằm trong `ctx`/`st`, ghi `payload` vào stdin.
pub(crate) async fn adopt(
    ctx: TurnCtx,
    st: TurnState,
    spawned: Spawned,
    spec: Vec<String>,
    cwd: String,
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
    let session = Arc::new(ClaudeSession {
        state: state.clone(),
        cid: Mutex::new(known.clone()),
        spec,
        cwd,
        stdin: Arc::new(tokio::sync::Mutex::new(Some(stdin))),
        pid,
        turn: Mutex::new(Some(ActiveTurn { ctx, st })),
        turn_seq: AtomicU64::new(1),
        stderr_tail: Mutex::new(VecDeque::new()),
        last_used: Mutex::new(Instant::now()),
        template: Mutex::new(Some(template)),
        bg_tasks: Mutex::new(Vec::new()),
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
            if turn.is_none() && kind == "system" && subtype == "init" {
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
            if self.has_background_tasks() {
                self.schedule_bg_ceiling();
            }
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

    /// Trần sau `result` khi còn tác vụ nền: nếu sau [`BG_RUN_END_CEILING`] vẫn chưa có gì thay đổi thì chốt stream.
    /// Danh sách tác vụ vẫn được giữ, nên tiến trình không bị đóng và lượt tự sinh vẫn được theo dõi.
    fn schedule_bg_ceiling(self: &Arc<Self>) {
        let epoch = self.wait_epoch.fetch_add(1, Ordering::SeqCst) + 1;
        let me = Arc::clone(self);
        tokio::spawn(async move {
            tokio::time::sleep(BG_RUN_END_CEILING).await;
            if me.wait_epoch.load(Ordering::SeqCst) != epoch || me.is_busy() {
                return;
            }
            if !me.has_background_tasks() {
                return;
            }
            eprintln!(
                "[CLAUDE_SESSION] conv='{}' quá {}s sau result vẫn còn tác vụ nền, chốt stream",
                me.cid(),
                BG_RUN_END_CEILING.as_secs()
            );
            me.finish_wait();
        });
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

    fn bg_snapshot(&self) -> Vec<BackgroundTask> {
        self.bg_tasks.lock().map(|t| t.clone()).unwrap_or_default()
    }

    fn has_background_tasks(&self) -> bool {
        self.bg_tasks.lock().map(|t| !t.is_empty()).unwrap_or(false)
    }

    /// Có tác vụ nền còn sống (không quá cũ): dùng để quyết định có giữ tiến trình khi rảnh không
    fn has_live_background_tasks(&self) -> bool {
        let now = chrono::Utc::now();
        self.bg_tasks
            .lock()
            .map(|t| t.iter().any(|task| task_is_live(&task.started_at, now)))
            .unwrap_or(false)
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

/// Dừng mọi tác vụ nền của cuộc hội thoại. `false` khi không có tiến trình hoặc không có tác vụ nào.
pub(crate) fn stop_background(cid: &str) -> bool {
    let Some(session) = registry().lock().ok().and_then(|m| m.get(cid).cloned()) else {
        return false;
    };
    session.stop_background_tasks()
}

fn is_placeholder(cid: &str) -> bool {
    cid.is_empty() || cid == "new" || cid.starts_with("sim-")
}

fn register(cid: &str, session: &Arc<ClaudeSession>) {
    if let Ok(mut map) = registry().lock() {
        map.insert(cid.to_string(), Arc::clone(session));
    }
}

/// Gỡ tiến trình khỏi bảng theo cuộc hội thoại (chỉ khi vẫn là tiến trình này) và gỡ kênh hỏi đáp
fn forget(cid: &str, session: &Arc<ClaudeSession>) {
    if let Ok(mut map) = registry().lock() {
        if map.get(cid).is_some_and(|s| Arc::ptr_eq(s, session)) {
            map.remove(cid);
        }
    }
    claude_channel::unregister(&session.state, cid, &session.stdin);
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

/// Dừng lượt đang chạy của cuộc hội thoại bằng `control_request interrupt`. Tiến trình được GIỮ LẠI: CLI ghi
/// `[Request interrupted by user]` vào transcript để đóng `tool_use` dở, phát `result` (kết thúc lượt) và vẫn nhận
/// lượt sau trong cùng ngữ cảnh. Nếu lượt chưa kết thúc sau [`INTERRUPT_WAIT`] thì dừng cả nhóm tiến trình.
/// Trả `false` khi không có tiến trình nào đang chạy lượt của cuộc hội thoại này.
pub(crate) fn interrupt(cid: &str) -> bool {
    let Some(session) = registry().lock().ok().and_then(|m| m.get(cid).cloned()) else {
        return false;
    };
    if !session.is_busy() {
        return false;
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
    true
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
    let Some(session) = registry().lock().ok().and_then(|m| m.get(cid).cloned()) else {
        return;
    };
    let Ok(mut turn) = session.turn.lock() else {
        return;
    };
    if turn.is_some() {
        return;
    }
    *turn = session.begin_autonomous_turn();
    if let Some(active) = turn.as_ref() {
        active
            .ctx
            .emit(cid, String::new(), "starting", String::new());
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
    // Tiến trình đã thoát thì các tác vụ nền của nó cũng không còn: thoát trạng thái chờ
    if let Ok(mut t) = session.bg_tasks.lock() {
        t.clear();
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
            .map(|m| m.iter().map(|(k, v)| (k.clone(), Arc::clone(v))).collect())
            .unwrap_or_default();
        for (cid, session) in candidates {
            let idle = session
                .last_used
                .lock()
                .map(|t| t.elapsed() > IDLE_TIMEOUT)
                .unwrap_or(false);
            // Còn tác vụ nền còn sống thì giữ tiến trình: đóng sẽ mất lượt tự sinh khi tác vụ xong.
            // Tác vụ quá cũ (mồ côi) không còn giữ tiến trình.
            // Đang chờ người dùng duyệt kế hoạch/quyền thì giữ tiến trình: đóng sẽ mất yêu cầu đang chờ
            if idle
                && !session.is_busy()
                && !session.has_live_background_tasks()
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
}
