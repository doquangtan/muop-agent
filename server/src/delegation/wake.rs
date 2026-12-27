//! Đánh thức model điều phối khi nhật ký PM còn sự kiện cần xử lý.

use super::{context, events, knobs};
use crate::chat::{handoff, thread, AppState};
use crate::infra::{paths, store};
use crate::models::{ChatSendRequest, ChatSendResponse, PmEventDto};
use rusqlite::{Connection, OpenFlags};
use std::collections::HashMap;
use std::time::Duration;
use tokio::sync::Notify;
use tokio::time::{self, Instant, MissedTickBehavior};

const MAX_ATTEMPTS: u8 = 3;
const MAX_EVENTS: usize = 50;
const COMPACT_ABOVE_BYTES: usize = 16 * 1024;

static WAKE: Notify = Notify::const_new();

pub fn kick(parent: &str) {
    if !super::is_placeholder_conv_id(parent) {
        WAKE.notify_one();
    }
}

pub fn kick_pending() {
    for (parent, _, _) in pending_parents() {
        kick(&parent);
    }
}

fn pending_parents() -> Vec<(String, i64, i64)> {
    match Connection::open_with_flags(paths::db_path(), OpenFlags::SQLITE_OPEN_READ_ONLY)
        .and_then(|db| read_pending_parents(&db))
    {
        Ok(parents) => parents,
        Err(error) => {
            tracing::warn!("Không đọc được sự kiện PM chưa ack: {error}");
            Vec::new()
        }
    }
}

fn read_pending_parents(db: &Connection) -> rusqlite::Result<Vec<(String, i64, i64)>> {
    let mut query = db.prepare(
        "SELECT e.parent_conversation_id, MAX(e.seq), COALESCE(c.acked_seq, 0)
         FROM pm_events e
         LEFT JOIN pm_event_cursor c ON c.parent_conversation_id = e.parent_conversation_id
         WHERE e.seq > COALESCE(c.acked_seq, 0)
           AND e.kind IN ('task_completed', 'task_failed', 'task_blocked', 'task_cancelled',
                          'decision_required', 'verify_requested', 'plan_approved',
                          'plan_rejected', 'plan_closed', 'plan_revision_requested')
         GROUP BY e.parent_conversation_id",
    )?;
    let rows = query.query_map([], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))?;
    rows.collect()
}

struct PendingWake {
    next_attempt: Option<Instant>,
    attempts: u8,
    through_seq: Option<i64>,
}

impl PendingWake {
    fn debounce(now: Instant, delay: Duration) -> Self {
        Self {
            next_attempt: Some(now + delay),
            attempts: 0,
            through_seq: None,
        }
    }

    fn is_due(&self, now: Instant) -> bool {
        self.attempts < MAX_ATTEMPTS && self.next_attempt.is_none_or(|at| at <= now)
    }
}

pub fn spawn_loop(state: AppState) {
    tokio::spawn(async move {
        let timing = knobs::get();
        let debounce = timing.wake_debounce;
        // Chu kỳ quét dự phòng phải khác 0, kể cả khi bỏ qua debounce.
        let scan_interval = if debounce.is_zero() {
            knobs::DEFAULT_WAKE_DEBOUNCE
        } else {
            debounce
        };
        let mut ticker = time::interval(scan_interval);
        ticker.set_missed_tick_behavior(MissedTickBehavior::Skip);
        let mut pending = HashMap::<String, PendingWake>::new();
        loop {
            let next = pending.values().filter_map(|wake| wake.next_attempt).min();
            tokio::select! {
                _ = ticker.tick() => {}
                _ = WAKE.notified() => {}
                _ = async {
                    match next {
                        Some(at) => time::sleep_until(at).await,
                        None => std::future::pending().await,
                    }
                } => {}
            }
            let Ok(parents) = tokio::task::spawn_blocking(pending_parents).await else {
                continue;
            };
            pending.retain(|parent, _| parents.iter().any(|(id, _, _)| id == parent));
            for (parent, newest_actionable, cursor) in parents {
                let wake = pending
                    .entry(parent.clone())
                    .or_insert_with(|| PendingWake::debounce(Instant::now(), debounce));
                if wake.through_seq.is_some_and(|to| to <= cursor) {
                    // Model đã nhận lô qua MCP trong lúc hệ thống chờ thử gửi lại.
                    *wake = PendingWake::debounce(Instant::now(), debounce);
                }
                if !wake.is_due(Instant::now()) {
                    continue;
                }
                match wake_if_needed(&state, &parent, newest_actionable, wake.through_seq).await {
                    WakeOutcome::Idle => {
                        // Vẫn quét theo chu kỳ nếu các sự kiện còn lại sinh ra trong lúc gửi.
                        pending.remove(&parent);
                    }
                    WakeOutcome::Busy => {
                        // Debounce 0 đợi thông báo hoặc lần quét tiếp theo.
                        wake.next_attempt =
                            (!debounce.is_zero()).then(|| Instant::now() + debounce);
                    }
                    WakeOutcome::Failed { to_seq, error } => {
                        wake.attempts += 1;
                        wake.through_seq = to_seq;
                        wake.next_attempt = (wake.attempts < MAX_ATTEMPTS)
                            .then(|| Instant::now() + timing.wake_retry);
                        if wake.next_attempt.is_none() {
                            tracing::warn!(
                                parent, attempts = wake.attempts, %error,
                                "Đã hết số lần thử đánh thức PM. Sự kiện vẫn chờ xử lý."
                            );
                        }
                    }
                }
            }
        }
    });
}

enum WakeOutcome {
    Idle,
    Busy,
    Failed { to_seq: Option<i64>, error: String },
}

fn chain_is_running<'a>(
    parent: &str,
    running: impl IntoIterator<Item = &'a str>,
    root_of: impl Fn(&str) -> String,
) -> bool {
    let root = root_of(parent);
    running.into_iter().any(|id| root_of(id) == root)
}

fn can_send(state: &AppState, parent: &str) -> bool {
    // Đang đổi điều phối viên: lô sự kiện chờ để điều phối viên mới nhận qua prompt chuyển giao / pm_next_event
    if super::coordinator::is_switching(&thread::root_of(parent)) {
        return false;
    }
    let grace = knobs::get().waiter_grace;
    if !grace.is_zero() && events::waiter_seen_within(parent, grace) {
        return false;
    }
    let Ok(streams) = state.active_streams.lock() else {
        return false;
    };
    let running: Vec<_> = streams
        .iter()
        .filter(|(_, stream)| stream.is_running)
        .map(|(id, _)| id.clone())
        .collect();
    drop(streams);
    !chain_is_running(parent, running.iter().map(String::as_str), thread::root_of)
}

fn client_message_id(parent: &str, to_seq: i64) -> String {
    format!("pm-event:{parent}:{to_seq}")
}

fn select_batch(
    parent: &str,
    mut events: Vec<PmEventDto>,
    through_seq: Option<i64>,
    already_claimed: impl Fn(&str) -> bool,
) -> Vec<PmEventDto> {
    events.truncate(MAX_EVENTS);
    if let Some(to_seq) = through_seq.filter(|to| events.first().is_some_and(|e| e.seq <= *to)) {
        events.retain(|event| event.seq <= to_seq);
    }
    // Nếu server đã gửi lô trước khi restart nhưng chưa ack, dùng lại đúng mã lô đó.
    if let Some(index) = events
        .iter()
        .position(|event| already_claimed(&client_message_id(parent, event.seq)))
    {
        events.truncate(index + 1);
    }
    events
}

fn render_batch(events: &mut [PmEventDto]) -> Result<String, serde_json::Error> {
    let mut json = serde_json::to_string(events)?;
    if json.len() > COMPACT_ABOVE_BYTES {
        // Gom các task hoàn tất vào cùng lô và bỏ dữ liệu lặp trong báo cáo.
        // Mỗi task giữ seq riêng để PM vẫn xử lý theo thứ tự.
        for event in events.iter_mut().filter(|e| e.kind == "task_completed") {
            let Some(payload) = event.payload.as_object_mut() else {
                continue;
            };
            if let Some(summary) = payload.get_mut("summary") {
                if let Some(text) = summary.as_str() {
                    let mut chars = text.chars();
                    let mut short = chars.by_ref().take(400).collect::<String>();
                    if chars.next().is_some() {
                        short.push('…');
                        *summary = short.into();
                    }
                }
            }
            if let Some(report) = payload
                .get_mut("report")
                .and_then(serde_json::Value::as_object_mut)
            {
                report.retain(|key, _| matches!(key.as_str(), "status" | "issues" | "checks"));
            }
        }
        json = serde_json::to_string(events)?;
    }
    let from = events.first().map_or(0, |event| event.seq);
    let to = events.last().map_or(0, |event| event.seq).to_string();
    let json = json.replace('<', r"\u003c");
    Ok(format!(
        "{}version=\"1\" fromSeq=\"{from}\" toSeq=\"{to}\">{json}{}\n{}",
        context::PM_EVENT_OPEN,
        context::PM_EVENT_CLOSE,
        context::pm_event_instruction(&to)
    ))
}

fn load_request(
    parent: &str,
    newest_actionable: i64,
    through_seq: Option<i64>,
) -> Result<Option<(ChatSendRequest, i64)>, WakeOutcome> {
    let cursor = store::pm_event_cursor(parent);
    if newest_actionable <= cursor {
        return Ok(None);
    }
    let mut batch = select_batch(
        parent,
        store::pm_events_after(parent, cursor, MAX_EVENTS),
        through_seq,
        store::client_message_claimed,
    );
    let Some(last) = batch.last() else {
        return Ok(None);
    };
    let to_seq = last.seq;
    let failed = |error| WakeOutcome::Failed {
        to_seq: Some(to_seq),
        error,
    };
    let root = thread::root_of(parent);
    let active = store::thread_members(&root)
        .into_iter()
        .find(|member| member.is_active);
    let target = active
        .as_ref()
        .map_or(parent, |member| &member.conversation_id);
    let mut model = store::conversation_model(target).unwrap_or_default();
    let mut project_path = store::conversation_project(target)
        .map(|(_, path)| path)
        .unwrap_or_default();
    if model.is_empty() || project_path.is_empty() {
        if let Some(session) =
            crate::scanner::get_single_session_raw_no_redirect(target, &HashMap::new())
        {
            if model.is_empty() {
                model = match session.source.as_str() {
                    "claude-cli" => crate::chat::CLAUDE_PREFIX,
                    crate::chat::CODEX_SOURCE => crate::chat::CODEX_PREFIX,
                    _ => crate::chat::AGY_PREFIX,
                }
                .to_string();
            }
            if project_path.is_empty() {
                project_path = session.project_path;
            }
        }
    }
    if project_path.is_empty() {
        project_path = store::pm_plan_by_id(&last.plan_id)
            .map(|plan| plan.project_path)
            .unwrap_or_default();
    }
    if model.is_empty() {
        return Err(failed(
            "Không tìm thấy model của conversation PM".to_string(),
        ));
    }
    let prompt = render_batch(&mut batch)
        .map_err(|error| failed(format!("Không đóng được phong bì sự kiện PM: {error}")))?;
    Ok(Some((
        ChatSendRequest {
            prompt,
            project_path,
            conversation_id: parent.to_string(),
            agent_name: String::new(),
            model,
            images: Vec::new(),
            remote_project: None,
            client_message_id: Some(client_message_id(parent, to_seq)),
            pm_mode: true,
            agy_account_id: None,
        },
        to_seq,
    )))
}

fn ack_after_send(
    response: ChatSendResponse,
    to_seq: i64,
    ack: impl FnOnce(i64) -> bool,
) -> WakeOutcome {
    if !response.ok {
        return WakeOutcome::Failed {
            to_seq: Some(to_seq),
            error: format!("Không gửi được lượt đánh thức PM: {}", response.error),
        };
    }
    if !ack(to_seq) {
        return WakeOutcome::Failed {
            to_seq: Some(to_seq),
            error: "Không ghi được ack của lượt đánh thức PM".to_string(),
        };
    }
    WakeOutcome::Idle
}

async fn wake_if_needed(
    state: &AppState,
    parent: &str,
    newest_actionable: i64,
    through_seq: Option<i64>,
) -> WakeOutcome {
    let app = state.clone();
    let id = parent.to_string();
    let prepared = tokio::task::spawn_blocking(move || {
        if !can_send(&app, &id) {
            return Err(WakeOutcome::Busy);
        }
        load_request(&id, newest_actionable, through_seq)
    })
    .await;
    let (request, to_seq) = match prepared {
        Ok(Ok(Some(request))) => request,
        Ok(Ok(None)) => return WakeOutcome::Idle,
        Ok(Err(outcome)) => return outcome,
        Err(error) => {
            return WakeOutcome::Failed {
                to_seq: through_seq,
                error: format!("Không chuẩn bị được lượt đánh thức PM: {error}"),
            }
        }
    };
    // Việc đọc transcript có thể mất thời gian: kiểm tra lại trước khi giao lượt.
    let app = state.clone();
    let id = parent.to_string();
    if !tokio::task::spawn_blocking(move || {
        can_send(&app, &id) && store::pm_event_cursor(&id) < to_seq
    })
    .await
    .unwrap_or(false)
    {
        return WakeOutcome::Busy;
    }
    let response = handoff::send_routed(state.clone(), request).await;
    let parent = parent.to_string();
    tokio::task::spawn_blocking(move || {
        ack_after_send(response, to_seq, |seq| store::pm_event_ack(&parent, seq))
    })
    .await
    .unwrap_or_else(|error| WakeOutcome::Failed {
        to_seq: Some(to_seq),
        error: format!("Không ghi được ack của lượt đánh thức PM: {error}"),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn event(seq: i64, kind: &str) -> PmEventDto {
        PmEventDto {
            seq,
            parent_conversation_id: "cha".into(),
            plan_id: "plan".into(),
            kind: kind.into(),
            task_id: format!("task-{seq}"),
            created_at: "2026-12-22T00:00:00Z".into(),
            payload: json!({}),
        }
    }

    #[test]
    fn active_stream_in_same_thread_blocks_wake() {
        let root = |id: &str| match id {
            "member" | "parent" => "root".to_string(),
            _ => id.to_string(),
        };
        assert!(chain_is_running("parent", ["member"], root));
        assert!(chain_is_running("parent", ["parent"], root));
        assert!(!chain_is_running("parent", ["other"], root));
    }

    #[test]
    fn recent_waiter_blocks_wake() {
        let (_, io) = socketioxide::SocketIo::new_layer();
        let state = AppState::new(io);
        let parent = "wake-test-waiter";
        events::waiter_touch(parent);
        assert!(!can_send(&state, parent));
    }

    #[test]
    fn isolated_wake_uses_configured_debounce_including_zero() {
        let now = Instant::now();
        for (value, millis) in [("0", 0), ("125", 125)] {
            let timing = knobs::PmKnobs::read(|name| match name {
                "MUOP_ISOLATED" => Some("1".to_owned()),
                "MUOP_PM_WAKE_DEBOUNCE_MS" => Some(value.to_owned()),
                _ => None,
            });
            let wake = PendingWake::debounce(now, timing.wake_debounce);
            let due = now + Duration::from_millis(millis);
            assert!(!wake.is_due(due - Duration::from_millis(1)));
            assert!(wake.is_due(due));
        }

        let mut waiting = PendingWake::debounce(now, Duration::ZERO);
        waiting.next_attempt = None;
        assert!(waiting.is_due(now));
        waiting.attempts = MAX_ATTEMPTS;
        assert!(!waiting.is_due(now));
    }

    #[test]
    fn failed_send_does_not_ack_events() {
        let response = ChatSendResponse {
            ok: false,
            conversation_id: "cha".into(),
            project_path: String::new(),
            error: "Gửi thất bại".into(),
            source: String::new(),
            delivery: String::new(),
        };
        assert!(matches!(
            ack_after_send(response.clone(), 7, |_| panic!(
                "Không được ack khi gửi lỗi"
            )),
            WakeOutcome::Failed {
                to_seq: Some(7),
                ..
            }
        ));
        assert!(matches!(
            ack_after_send(
                ChatSendResponse {
                    ok: true,
                    ..response
                },
                7,
                |seq| seq == 7
            ),
            WakeOutcome::Idle
        ));
    }

    #[test]
    fn batch_preserves_retry_id_and_recovers_previously_claimed_boundary() {
        let events: Vec<_> = (1..=60).map(|seq| event(seq, "task_completed")).collect();
        assert_eq!(
            select_batch("cha", events.clone(), None, |_| false).len(),
            50
        );
        assert_eq!(
            select_batch("cha", events.clone(), Some(4), |_| false).len(),
            4
        );
        let client_id = client_message_id("cha", 6);
        assert_eq!(client_id, "pm-event:cha:6");
        let batch = select_batch("cha", events, None, |id| id == client_id);
        assert_eq!(batch.last().unwrap().seq, 6);
    }

    #[test]
    fn oversized_batch_compacts_completed_events_and_preserves_other_kinds() {
        let mut batch = [
            event(2, "task_completed"),
            event(3, "task_completed"),
            event(4, "verify_requested"),
        ];
        for completed in &mut batch[..2] {
            completed.payload = json!({
                "summary": "Hoàn tất ".repeat(2000),
                "filesModified": ["src/one.rs"],
                "report": {"status": "done", "summary": "Hoàn tất ".repeat(2000), "issues": []},
            });
        }
        batch[2].payload = json!({"verificationSteps": ["cargo test"]});
        let envelope = render_batch(&mut batch).unwrap();
        assert!(envelope.starts_with("<muop-pm-event version=\"1\" fromSeq=\"2\" toSeq=\"4\">"));
        let (clean, events) = context::strip_pm_event(&envelope);
        assert!(clean.is_empty());
        let decoded: Vec<PmEventDto> = serde_json::from_str(&events.unwrap()).unwrap();
        assert_eq!(
            decoded.iter().map(|event| event.seq).collect::<Vec<_>>(),
            [2, 3, 4]
        );
        assert_eq!(decoded[0].payload["filesModified"], json!(["src/one.rs"]));
        assert!(decoded[0].payload["summary"]
            .as_str()
            .unwrap()
            .ends_with('…'));
        assert!(decoded[0].payload["report"].get("summary").is_none());
        assert_eq!(decoded[2].payload, batch[2].payload);
    }

    #[test]
    fn wake_envelope_carries_the_plan_parent_and_coordinator_change_never_wakes() {
        // Mỗi sự kiện mang đúng parentConversationId của kế hoạch (điều phối viên thành viên chuỗi đọc từ đây)
        let mut batch = [event(4, "task_completed")];
        batch[0].parent_conversation_id = "plan-parent".into();
        let envelope = render_batch(&mut batch).unwrap();
        assert!(envelope.contains("\"parentConversationId\":\"plan-parent\""));
        assert!(envelope.contains("afterSeq=4"));

        // coordinator_changed không thuộc loại đánh thức
        let db = Connection::open_in_memory().unwrap();
        db.execute_batch(
            "CREATE TABLE pm_events (seq INTEGER, parent_conversation_id TEXT, kind TEXT);
             CREATE TABLE pm_event_cursor (parent_conversation_id TEXT, acked_seq INTEGER);
             INSERT INTO pm_events VALUES (1, 'p', 'coordinator_changed');",
        )
        .unwrap();
        assert!(read_pending_parents(&db).unwrap().is_empty());
    }

    #[test]
    fn only_actionable_unacked_events_trigger_wake() {
        let db = Connection::open_in_memory().unwrap();
        db.execute_batch(
            "CREATE TABLE pm_events (seq INTEGER, parent_conversation_id TEXT, kind TEXT);
             CREATE TABLE pm_event_cursor (parent_conversation_id TEXT, acked_seq INTEGER);
             INSERT INTO pm_events VALUES
                (1, 'info', 'task_started'), (2, 'info', 'task_fallback'),
                (3, 'acked', 'task_completed'), (4, 'pending', 'task_started'),
                (5, 'pending', 'plan_approved'), (6, 'pending', 'task_completed'),
                (7, 'revised', 'plan_revised'), (8, 'asked', 'plan_revision_requested');
             INSERT INTO pm_event_cursor VALUES ('acked', 3), ('pending', 4);",
        )
        .unwrap();
        let mut pending = read_pending_parents(&db).unwrap();
        pending.sort();
        assert_eq!(
            pending,
            [("asked".to_string(), 8, 0), ("pending".to_string(), 6, 4)]
        );
    }
}
