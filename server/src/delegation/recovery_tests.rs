//! PM recovery through the real dispatcher, REST handlers and SQLite journal.
//!
//! A7 and A8 belong in the isolated live suite. They need the same running wake loop
//! and a controllable parent CLI. A7 should fail the first send, append another
//! event, then check that the retry keeps its batch and message ID and acks only
//! after success. A8 should send two kicks to one loop and count accepted turns.
//! The existing wake tests exercise retry batch selection and ack separately.
//! Actual worker/server signals and process reaping also belong in that suite.

use super::*;
use crate::models::{
    ChatSendResponse, DelegationModelRule, PmEventDto, PmPlanDto, PmPlanSubmitTask, PmPlanTaskDto,
};
use axum::{
    body::{to_bytes, Body},
    http::{Request, StatusCode},
};
use chrono::Duration as WallDuration;
use std::cell::RefCell;
use std::time::Duration;
use tower::Service;

const SUCCESS_REPORT: &str =
    r#"<muop-report>{"status":"done","summary":"worker finished"}</muop-report>"#;

struct FakeWorker {
    root: String,
    settings: DelegationSettings,
    children: Vec<String>,
}

thread_local! {
    // Tokio tests in this module use current-thread runtimes. The worker seam is
    // scoped to both that thread and the fixture root, including for spawned launches.
    static WORKER: RefCell<Option<FakeWorker>> = const { RefCell::new(None) };
}

pub(super) fn settings() -> Option<DelegationSettings> {
    WORKER.with(|slot| slot.borrow().as_ref().map(|worker| worker.settings.clone()))
}

pub(super) fn launch(root: &str, request: &ChatSendRequest) -> Option<ChatSendResponse> {
    WORKER.with(|slot| {
        let mut slot = slot.borrow_mut();
        let worker = slot.as_mut()?;
        assert_eq!(
            worker.root, root,
            "test launch must stay inside its fixture"
        );
        let child = if request.conversation_id.is_empty() {
            let child = format!("{root}-worker-{}", Uuid::new_v4());
            worker.children.push(child.clone());
            child
        } else {
            assert!(worker.children.contains(&request.conversation_id));
            request.conversation_id.clone()
        };
        register_child_mapping(&child, root);
        Some(ChatSendResponse {
            ok: true,
            conversation_id: child,
            project_path: request.project_path.clone(),
            error: String::new(),
            source: provider_source_of_model(&request.model).into(),
            delivery: String::new(),
        })
    })
}

struct Fixture {
    root: String,
    state: AppState,
}

impl Fixture {
    fn new() -> Self {
        // Match the API fixture's in-process Socket.IO setup, including the namespace.
        let (_, io) = socketioxide::SocketIo::new_layer();
        io.ns("/", || {});
        let root = format!("test-pm-recovery-{}", Uuid::new_v4());
        let models = ["primary", "backup"].map(|suffix| DelegationModelRule {
            model: format!("claude-cli:{root}-{suffix}"),
            enabled: true,
            role_hint: String::new(),
            max_concurrent: 10,
            skip_when_quota_below_pct: None,
            complexities: Vec::new(),
        });
        let settings = DelegationSettings {
            models: models.into(),
            max_subagents: 3,
            max_concurrent_total: 2,
            max_verify_rounds: 2,
            ..DelegationSettings::default()
        };
        assert!(WORKER
            .replace(Some(FakeWorker {
                root: root.clone(),
                settings,
                children: Vec::new(),
            }))
            .is_none());
        Self {
            root,
            state: AppState::new(io),
        }
    }

    fn plan_id(&self) -> String {
        format!("{}-plan", self.root)
    }

    fn plan(&self, status: &str, mut tasks: Vec<PmPlanTaskDto>) -> PmPlanDto {
        let waves = plan::compute_waves(&tasks).unwrap();
        for (task, wave) in tasks.iter_mut().zip(waves) {
            task.wave = wave;
        }
        let now = Utc::now().to_rfc3339();
        serde_json::from_value(json!({
            "planId": self.plan_id(), "rootConversationId": self.root,
            "parentConversationId": self.root, "projectPath": "/tmp",
            "goal": "Exercise PM recovery", "status": status, "tasks": tasks,
            "createdAt": now, "updatedAt": now
        }))
        .unwrap()
    }

    fn save(&self, plan: &PmPlanDto) {
        assert!(store::upsert_pm_plan(plan, None, &[]));
    }

    fn read_plan(&self) -> PmPlanDto {
        store::pm_plan_by_id(&self.plan_id()).expect("persisted PM plan")
    }

    fn worker(&self, id: &str, status: &str) -> DelegatedTaskRow {
        let child = format!("{}-child-{id}", self.root);
        WORKER.with(|slot| {
            slot.borrow_mut()
                .as_mut()
                .unwrap()
                .children
                .push(child.clone())
        });
        let now = Utc::now().to_rfc3339();
        DelegatedTaskRow {
            task_id: format!("{}-task-{id}", self.root),
            root_conversation_id: self.root.clone(),
            parent_conversation_id: self.root.clone(),
            child_conversation_id: child,
            child_provider: "claude-cli".into(),
            assigned_model: settings().unwrap().models[0].model.clone(),
            parent_member_source: String::new(),
            parent_step_index: 0,
            depth: 1,
            requested_model: String::new(),
            title: id.into(),
            role: "worker".into(),
            prompt_brief: "Run the fixture".into(),
            project_path: "/tmp".into(),
            status: status.into(),
            summary: String::new(),
            error: String::new(),
            fallback_attempts: 0,
            fallback_history_json: "[]".into(),
            retries_used: 0,
            spawned_at: now.clone(),
            finished_at: None,
            updated_at: now,
        }
    }

    fn running_plan(&self) -> DelegatedTaskRow {
        let row = self.worker("T1", "running");
        insert(&row);
        self.save(&self.plan("executing", vec![linked_task("T1", &row)]));
        row
    }

    fn seed_running_turn(&self, row: &DelegatedTaskRow) {
        // Only durable metadata. No PID is added to AppState or signalled by stop.
        store::upsert_running_turn(&store::RunningTurnRow {
            conversation_id: row.child_conversation_id.clone(),
            provider: row.child_provider.clone(),
            pid: 0,
            start_ticks: 0,
            cwd: row.project_path.clone(),
            started_at: row.spawned_at.clone(),
        });
        assert!(self.has_running_turn(row));
    }

    fn has_running_turn(&self, row: &DelegatedTaskRow) -> bool {
        store::list_running_turns()
            .iter()
            .any(|turn| turn.conversation_id == row.child_conversation_id)
    }

    fn append(&self, kind: &str, payload: Value) -> PmEventDto {
        store::pm_event_append(&self.root, &self.plan_id(), kind, "", payload).unwrap()
    }

    fn journal(&self) -> Vec<PmEventDto> {
        store::pm_events_after(&self.root, 0, usize::MAX)
    }

    fn events(&self, kind: &str) -> Vec<PmEventDto> {
        self.journal()
            .into_iter()
            .filter(|event| event.kind == kind)
            .collect()
    }

    fn only_event(&self, kind: &str) -> PmEventDto {
        let events = self.events(kind);
        assert_eq!(events.len(), 1, "{kind}: {:?}", self.journal());
        events.into_iter().next().unwrap()
    }

    fn restart_workers(&self) {
        store::with_pm_recovery_root(&self.root, super::reconcile_on_startup);
    }

    fn restart_plans(&self) {
        store::with_pm_recovery_root(&self.root, plan::reconcile_on_startup);
    }

    async fn request(&self, uri: &str, body: Option<Value>) -> (StatusCode, Value) {
        let mut app = crate::api::router().with_state(self.state.clone());
        let req = Request::builder().uri(uri);
        let req = if let Some(body) = body {
            req.method("POST")
                .header("content-type", "application/json")
                .body(Body::from(body.to_string()))
        } else {
            req.body(Body::empty())
        }
        .unwrap();
        let res = app.call(req).await.unwrap();
        let status = res.status();
        let bytes = to_bytes(res.into_body(), 64 * 1024).await.unwrap();
        (status, serde_json::from_slice(&bytes).unwrap())
    }

    async fn reply(&self, row: &DelegatedTaskRow) -> (StatusCode, Value) {
        self.request(
            "/api/delegation/reply",
            Some(json!({
                "taskId": row.task_id, "prompt": "Continue the interrupted work"
            })),
        )
        .await
    }

    async fn dispatch(&self) {
        plan::dispatch_ready_tasks(self.state.clone(), &self.plan_id()).await;
    }

    fn finish(&self, row: &DelegatedTaskRow, is_ok: bool, stopped: bool, text: &str, error: &str) {
        finish_worker(
            &self.state,
            row,
            WorkerFinish {
                is_ok,
                stopped,
                streaming_text: text.into(),
                error: error.into(),
            },
        );
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let worker = WORKER.take().unwrap();
        pending_child_roots()
            .lock()
            .unwrap_or_else(|err| err.into_inner())
            .retain(|_, entry| entry.root_id != self.root);
        store::cleanup_pm_recovery_test(&self.root, &worker.children);
    }
}

fn insert(row: &DelegatedTaskRow) {
    assert!(store::insert_delegated_task(row));
}

fn read_task(row: &DelegatedTaskRow) -> DelegatedTaskRow {
    store::delegated_task_by_id(&row.task_id).unwrap()
}

fn task(id: &str, status: &str, deps: &[&str]) -> PmPlanTaskDto {
    serde_json::from_value(json!({
        "id": id, "title": id, "role": "worker", "prompt": "Run the fixture",
        "assignedModel": settings().unwrap().models[0].model,
        "estimatedComplexity": "small", "status": status, "dependsOn": deps
    }))
    .unwrap()
}

fn linked_task(id: &str, row: &DelegatedTaskRow) -> PmPlanTaskDto {
    let mut task = task(id, &row.status, &[]);
    task.task_id.clone_from(&row.task_id);
    task.child_conversation_id
        .clone_from(&row.child_conversation_id);
    task
}

fn input(id: &str) -> PmPlanSubmitTask {
    let model = settings().unwrap().models[0].model.clone();
    serde_json::from_value(
        json!({"id": id, "title": id, "model": model, "prompt": "Run the replacement"}),
    )
    .unwrap()
}

async fn eventually(mut condition: impl FnMut() -> bool) {
    tokio::time::timeout(Duration::from_secs(30), async {
        while !condition() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("PM state did not settle before the timeout");
}

#[tokio::test]
async fn restart_interrupts_running_worker_and_emits_one_failure() {
    let f = Fixture::new();
    let row = f.running_plan();
    f.restart_workers();
    f.restart_workers();

    assert_eq!(read_task(&row).status, "interrupted");
    assert!(read_task(&row).finished_at.is_some());
    assert_eq!(f.read_plan().tasks[0].status, "interrupted");
    let failure = f.only_event("task_failed");
    assert_eq!(failure.task_id, row.task_id);
    assert_eq!(failure.payload["failureKind"], "interrupted");
    assert_eq!(failure.payload["reportParsed"], false);
    assert!(failure.payload.get("report").is_none());
    assert_eq!(
        f.only_event("decision_required").payload["pending"][0]["taskId"],
        row.task_id
    );
}

#[tokio::test]
async fn interrupted_worker_can_resume_via_reply_and_complete() {
    let f = Fixture::new();
    let row = f.running_plan();
    f.restart_workers();

    let (status, body) = f.reply(&row).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let resumed = read_task(&row);
    assert_eq!(resumed.status, "running");
    assert_eq!(resumed.retries_used, 1);
    assert_eq!(f.read_plan().tasks[0].retries_used, 1);
    assert_eq!(f.only_event("task_started").payload["retriesUsed"], 1);

    f.finish(&resumed, true, false, SUCCESS_REPORT, "");
    assert_eq!(read_task(&row).status, "completed");
    assert_eq!(f.only_event("task_completed").payload["reportParsed"], true);
    f.dispatch().await;
    assert_eq!(f.read_plan().status, "verifying");
}

fn seed_decision(f: &Fixture, offset: WallDuration) {
    let mut plan = f.plan(
        "executing",
        vec![task("T1", "failed", &[]), task("T2", "blocked", &["T1"])],
    );
    plan.decision_deadline_at = Some(Utc::now() + offset);
    f.save(&plan);
    f.append(
        "decision_required",
        json!({"deadlineAt": plan.decision_deadline_at}),
    );
}

fn assert_decision_expired(f: &Fixture) {
    let plan = f.read_plan();
    assert_eq!(plan.status, "unresolved");
    assert_eq!(plan.decision_deadline_at, None);
    assert_eq!(plan.tasks[1].status, "cancelled");
    assert_eq!(f.only_event("task_cancelled").payload["planTaskId"], "T2");
    assert_eq!(f.only_event("plan_closed").payload["verdict"], "unresolved");
    f.only_event("decision_required");
}

#[tokio::test]
async fn restart_rearms_future_decision_deadline_and_cancels_blocked_task() {
    let f = Fixture::new();
    seed_decision(&f, WallDuration::seconds(5));
    f.restart_plans();
    f.restart_plans();
    assert_eq!(f.read_plan().status, "executing");
    assert!(f.events("plan_closed").is_empty());
    eventually(|| !f.events("plan_closed").is_empty()).await;
    assert_decision_expired(&f);
}

#[tokio::test]
async fn restart_closes_already_expired_decision_synchronously() {
    let f = Fixture::new();
    seed_decision(&f, WallDuration::seconds(-5));
    f.restart_plans();
    f.restart_plans();
    assert_decision_expired(&f);
}

#[tokio::test]
async fn restart_preserves_verifying_without_reissuing_request() {
    let f = Fixture::new();
    f.save(&f.plan("executing", vec![task("T1", "completed", &[])]));
    f.dispatch().await;
    let requested = f.only_event("verify_requested");
    f.restart_plans();
    f.restart_plans();

    assert_eq!(f.read_plan().status, "verifying");
    assert_eq!(f.read_plan().verify_round, 1);
    assert_eq!(f.only_event("verify_requested").seq, requested.seq);
    let plan = plan::report_verification(&f.state, &f.plan_id(), "pass", "Passed", &[]).unwrap();
    assert_eq!(plan.status, "completed");
    assert_eq!(f.only_event("plan_closed").payload["verdict"], "pass");
}

#[test]
fn reopened_journal_preserves_unacked_seq_and_monotonic_ack() {
    let f = Fixture::new();
    let first = f.append("task_completed", json!({"result": 1}));
    let second = f.append("task_completed", json!({"result": 2}));
    assert!(store::pm_event_ack(&f.root, first.seq));

    let (cursor, events) = store::pm_journal_from_reopened_db(&f.root);
    assert_eq!(cursor, first.seq);
    assert_eq!(
        events
            .iter()
            .filter(|event| event.seq > cursor)
            .map(|event| event.seq)
            .collect::<Vec<_>>(),
        [second.seq]
    );
    assert_eq!(events[1].payload, second.payload);
    let third = f.append("task_completed", json!({"result": 3}));
    assert!(third.seq > second.seq);
    assert!(store::pm_event_ack(&f.root, second.seq));
    assert!(store::pm_event_ack(&f.root, first.seq));
    let (cursor, events) = store::pm_journal_from_reopened_db(&f.root);
    assert_eq!(cursor, second.seq);
    assert_eq!(
        events.iter().map(|event| event.seq).collect::<Vec<_>>(),
        [first.seq, second.seq, third.seq]
    );
}

#[tokio::test]
async fn cancelling_running_plan_stops_worker_and_reject_closes_pending_plan_once() {
    let f = Fixture::new();
    let row = f.running_plan();
    f.seed_running_turn(&row);
    assert_eq!(
        plan::reject_plan(&f.state, &f.plan_id(), "Too late")
            .unwrap_err()
            .0,
        409
    );
    assert_eq!(
        plan::cancel_plan(&f.state, &f.plan_id(), "Stop")
            .unwrap()
            .status,
        "cancelled"
    );
    assert!(!f.has_running_turn(&row));
    assert_eq!(read_task(&row).status, "cancelled");
    assert_eq!(
        plan::cancel_plan(&f.state, &f.plan_id(), "Stop again")
            .unwrap_err()
            .0,
        409
    );
    assert_eq!(f.only_event("plan_closed").payload["verdict"], "cancelled");
    f.only_event("task_cancelled");
    drop(f);

    let f = Fixture::new();
    f.save(&f.plan("pending_approval", vec![task("T1", "planned", &[])]));
    assert_eq!(
        plan::reject_plan(&f.state, &f.plan_id(), "Rejected")
            .unwrap()
            .status,
        "rejected"
    );
    assert_eq!(
        plan::reject_plan(&f.state, &f.plan_id(), "Rejected again")
            .unwrap_err()
            .0,
        409
    );
    assert_eq!(f.only_event("plan_closed").payload["verdict"], "rejected");
}

#[tokio::test]
async fn parent_deletion_stops_worker_and_permanent_deletion_removes_worker_rows() {
    let f = Fixture::new();
    let row = f.running_plan();
    f.seed_running_turn(&row);
    on_parent_deleted(&f.state, &f.root, false);
    assert!(!f.has_running_turn(&row));
    assert_eq!(read_task(&row).status, "cancelled");
    assert_eq!(f.read_plan().status, "cancelled");
    assert_eq!(f.only_event("plan_closed").payload["verdict"], "cancelled");

    on_parent_deleted(&f.state, &f.root, true);
    assert!(store::delegated_tasks_by_root(&f.root).is_empty());
    assert!(f.journal().is_empty());
}

fn seed_parent_metadata(parent: &str, plan_id: &str) -> i64 {
    assert!(store::set_pm_mode_enabled(parent, true));
    let event = store::pm_event_append(parent, plan_id, "task_started", "", json!({})).unwrap();
    assert!(store::pm_event_ack(parent, event.seq));
    event.seq
}

fn assert_parent_metadata_kept(parent: &str, seq: i64) {
    assert!(store::pm_state(parent).unwrap().enabled);
    assert_eq!(store::pm_event_cursor(parent), seq);
    assert_eq!(store::pm_events_after(parent, 0, 1)[0].seq, seq);
}

#[tokio::test]
async fn soft_parent_deletion_preserves_pm_metadata_and_child_history() {
    let f = Fixture::new();
    let row = f.running_plan();
    let root_seq = seed_parent_metadata(&f.root, &f.plan_id());
    let child_seq = seed_parent_metadata(&row.child_conversation_id, &f.plan_id());

    on_parent_deleted(&f.state, &f.root, false);

    assert_eq!(f.read_plan().status, "cancelled");
    assert_eq!(read_task(&row).status, "cancelled");
    assert_parent_metadata_kept(&f.root, root_seq);
    assert_parent_metadata_kept(&row.child_conversation_id, child_seq);
}

#[tokio::test]
async fn permanent_parent_deletion_removes_all_pm_metadata() {
    let f = Fixture::new();
    let row = f.running_plan();
    f.seed_running_turn(&row);
    seed_parent_metadata(&f.root, &f.plan_id());
    let child = &row.child_conversation_id;
    seed_parent_metadata(child, &f.plan_id());
    register_child_mapping(child, &f.root);
    let mut nested = f.plan("pending_approval", vec![task("T2", "planned", &[])]);
    nested.plan_id.push_str("-nested");
    nested.parent_conversation_id.clone_from(child);
    f.save(&nested);

    on_parent_deleted(&f.state, &f.root, true);
    assert!(!f.has_running_turn(&row));
    assert!(store::delegated_tasks_by_root(&f.root).is_empty());
    assert!(root_for_delegated_child(child).is_none());
    assert!(store::pm_events_after(child, 0, 1).is_empty());
    assert_eq!(store::pm_event_cursor(child), 0);
    assert!(store::pm_state(child).is_none());
    assert_eq!(
        (
            store::list_pm_plans_for_root(&f.root).len(),
            f.journal().len(),
            store::pm_event_cursor(&f.root),
            store::pm_state(&f.root).is_some()
        ),
        (0, 0, 0, false)
    );
}

#[tokio::test]
async fn trash_purge_by_member_keeps_pm_on_conflict_then_cleans_the_whole_chain() {
    struct ThreadGuard<'a>(&'a str);
    impl Drop for ThreadGuard<'_> {
        fn drop(&mut self) {
            store::thread_delete(self.0);
        }
    }

    let f = Fixture::new();
    let worker = f.running_plan();
    f.seed_running_turn(&worker);
    // Chỉ dùng ID và running_turn của fixture, không thêm thành viên vào delegated_tasks.
    let handoff = f.worker("handoff", "running");
    let member = &handoff.child_conversation_id;
    let _thread = ThreadGuard(&f.root);
    for (id, provider) in [(&f.root, "agy"), (member, "claude-cli")] {
        assert!(store::thread_upsert_member(&store::ThreadMemberRow {
            conversation_id: id.clone(),
            thread_id: f.root.clone(),
            provider: provider.into(),
            is_active: id == member,
            created_at: Utc::now().to_rfc3339(),
        }));
    }
    let root_seq = seed_parent_metadata(&f.root, &f.plan_id());
    let member_seq = seed_parent_metadata(member, "");
    let purge = || {
        f.request(
            "/api/trash/purge",
            Some(json!({"kind": "conversation", "id": member})),
        )
    };

    f.seed_running_turn(&handoff);
    let (status, body) = purge().await;
    assert_eq!(status, StatusCode::CONFLICT, "{body}");
    assert_parent_metadata_kept(&f.root, root_seq);
    assert_parent_metadata_kept(member, member_seq);
    assert!(f.has_running_turn(&worker));

    store::delete_running_turn(member);
    let (status, body) = purge().await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert!(!f.has_running_turn(&worker));
    assert!(store::delegated_tasks_by_root(&f.root).is_empty());
    assert!(store::pm_plan_by_id(&f.plan_id()).is_none());
    assert!(store::thread_members(&f.root).is_empty());
    for id in [&f.root, member] {
        assert!(store::pm_state(id).is_none());
        assert!(store::pm_events_after(id, 0, 1).is_empty());
        assert_eq!(store::pm_event_cursor(id), 0);
    }
}

#[tokio::test]
async fn permanent_parent_deletion_disarms_pending_decision() {
    let f = Fixture::new();
    seed_decision(&f, WallDuration::seconds(4));
    f.restart_plans();
    tokio::task::yield_now().await;
    let deadline = f.read_plan().decision_deadline_at.unwrap();
    assert!(store::pm_event_ack(
        &f.root,
        f.only_event("decision_required").seq
    ));
    assert!(Utc::now() < deadline);

    on_parent_deleted(&f.state, &f.root, true);
    assert!(store::pm_plan_by_id(&f.plan_id()).is_none());
    assert!(f.journal().is_empty());
    tokio::time::sleep(Duration::from_millis(4100)).await;
    assert!(Utc::now() > deadline);
    assert!(store::pm_plan_by_id(&f.plan_id()).is_none());
    assert!(f.journal().is_empty());
    assert_eq!(store::pm_event_cursor(&f.root), 0);
}

#[tokio::test]
async fn permanent_parent_deletion_leaves_other_root_intact() {
    struct OtherRoot(String);
    impl Drop for OtherRoot {
        fn drop(&mut self) {
            store::cleanup_pm_recovery_test(&self.0, &[]);
        }
    }

    let f = Fixture::new();
    f.running_plan();
    let other = OtherRoot(format!("test-pm-other-{}", Uuid::new_v4()));
    let mut row = f.worker("other", "running");
    row.root_conversation_id.clone_from(&other.0);
    row.parent_conversation_id.clone_from(&other.0);
    insert(&row);
    f.seed_running_turn(&row);
    let mut plan = f.plan("executing", vec![linked_task("other", &row)]);
    plan.plan_id = format!("{}-plan", other.0);
    plan.root_conversation_id.clone_from(&other.0);
    plan.parent_conversation_id.clone_from(&other.0);
    f.save(&plan);
    let seq = seed_parent_metadata(&other.0, &plan.plan_id);

    on_parent_deleted(&f.state, &f.root, true);

    assert!(f.has_running_turn(&row));
    assert_eq!(read_task(&row).status, "running");
    assert_eq!(
        store::pm_plan_by_id(&plan.plan_id).unwrap().status,
        "executing"
    );
    assert_parent_metadata_kept(&other.0, seq);
}

#[tokio::test]
async fn crashed_worker_with_bad_or_missing_report_is_cli_error() {
    let f = Fixture::new();
    for (id, text) in [
        ("broken", "<muop-report>{bad json}</muop-report>"),
        ("missing", "worker output without report"),
    ] {
        let row = f.worker(id, "running");
        insert(&row);
        f.finish(&row, false, false, text, "Worker exited with status 1");
        assert_eq!(read_task(&row).status, "failed");
        let events = f.events("task_failed");
        let event = events
            .iter()
            .find(|event| event.task_id == row.task_id)
            .unwrap();
        assert_eq!(event.payload["failureKind"], "cli_error");
    }
    assert_eq!(f.events("task_failed").len(), 2);
    assert!(f.events("task_completed").is_empty());
}

#[tokio::test]
async fn crashed_worker_failure_events_explicitly_mark_invalid_reports() {
    let f = Fixture::new();
    for (id, text) in [
        ("broken", "<muop-report>{bad}</muop-report>"),
        ("missing", ""),
    ] {
        let row = f.worker(id, "running");
        insert(&row);
        f.finish(&row, false, false, text, "Worker exited with status 1");
    }
    let failures = f.events("task_failed");
    assert_eq!(failures.len(), 2);
    assert!(failures
        .iter()
        .all(|event| event.payload["failureKind"] == "cli_error"));
    assert_eq!(
        failures
            .iter()
            .map(|event| &event.payload["reportParsed"])
            .collect::<Vec<_>>(),
        [&json!(false), &json!(false)]
    );
    assert!(failures
        .iter()
        .all(|event| event.payload.get("report").is_none()));
}

#[tokio::test]
async fn failed_worker_includes_structured_report_and_partial_files() {
    let f = Fixture::new();
    let row = f.worker("failure", "running");
    insert(&row);
    let report = json!({
        "status": "failed", "summary": "Check failed", "filesChanged": ["a.rs"],
        "checks": ["cargo check"], "issues": ["Compile error"]
    });
    f.finish(
        &row,
        true,
        false,
        &format!("<muop-report>{report}</muop-report>"),
        "",
    );
    let payload = f.only_event("task_failed").payload;
    assert_eq!(payload["reportParsed"], true);
    assert_eq!(payload["report"], report);
    assert_eq!(payload["partial"]["filesModified"], json!(["a.rs"]));
}

#[tokio::test]
async fn stopped_worker_emits_cancelled_even_if_cli_exits_with_error() {
    let f = Fixture::new();
    let row = f.worker("T1", "running");
    insert(&row);
    f.finish(&row, false, true, "", "Worker exited with status 1");
    assert_eq!(read_task(&row).status, "cancelled");
    assert_eq!(f.only_event("task_cancelled").task_id, row.task_id);
    assert!(f.events("task_failed").is_empty());
}

#[tokio::test]
async fn exhausted_fallback_and_plan_rate_limit_are_classified_in_journal() {
    let f = Fixture::new();
    let mut exhausted = f.worker("exhausted", "running");
    let rules = settings().unwrap().models;
    exhausted.fallback_history_json =
        json!([format!("{} -> {}", rules[1].model, rules[0].model)]).to_string();
    insert(&exhausted);
    f.finish(
        &exhausted,
        false,
        false,
        "",
        "API Error: 429 Too Many Requests",
    );

    let limited = f.running_plan();
    f.finish(
        &limited,
        false,
        false,
        "",
        "API Error: 429 Too Many Requests",
    );
    let failures = f.events("task_failed");
    assert_eq!(failures.len(), 2);
    assert_eq!(failures[0].task_id, exhausted.task_id);
    assert_eq!(failures[0].payload["failureKind"], "fallback_exhausted");
    assert_eq!(failures[1].task_id, limited.task_id);
    assert_eq!(failures[1].payload["failureKind"], "rate_limit");
    assert_eq!(f.read_plan().tasks[0].failure_kind, "rate_limit");
}

#[tokio::test]
async fn successful_fallback_binds_new_worker_and_journals_from_to_reason() {
    let f = Fixture::new();
    let row = f.worker("T1", "running");
    insert(&row);
    let error = "API Error: 429 Too Many Requests";
    let next_model = settings().unwrap().models[1].model.clone();
    f.finish(&row, false, false, "", error);

    eventually(|| !f.events("task_fallback").is_empty()).await;
    let event = f.only_event("task_fallback");
    assert_eq!(event.task_id, row.task_id);
    assert_eq!(
        event.payload,
        json!({"from": row.assigned_model, "to": next_model, "reason": error})
    );
    let replacement = read_task(&row);
    assert_eq!(replacement.status, "running");
    assert_eq!(replacement.assigned_model, next_model);
    assert_eq!(replacement.fallback_attempts, 1);
    assert_ne!(replacement.child_conversation_id, row.child_conversation_id);
    assert!(f.events("task_failed").is_empty());
}

#[tokio::test]
async fn retry_cap_removes_resume_option_and_reply_returns_conflict() {
    let f = Fixture::new();
    let row = f.worker("T1", "running");
    insert(&row);
    f.finish(&row, false, false, "", "Worker exited with status 1");
    let max = settings().unwrap().max_task_retries;
    for expected in 1..=max {
        let (status, body) = f.reply(&row).await;
        assert_eq!(status, StatusCode::OK, "{body}");
        let resumed = read_task(&row);
        assert_eq!(resumed.retries_used, expected);
        f.finish(&resumed, false, false, "", "Worker exited with status 1");
    }
    let failures = f.events("task_failed");
    assert_eq!(failures.len(), max as usize + 1);
    assert_eq!(failures[0].payload["options"][0], "resume");
    let final_failure = failures.last().unwrap();
    assert_eq!(final_failure.payload["retriesUsed"], max);
    assert_eq!(
        final_failure.payload["options"],
        json!(["replace", "skip", "cancel"])
    );

    let (status, body) = f.reply(&row).await;
    assert_eq!(status, StatusCode::CONFLICT, "{body}");
    assert!(body["error"].as_str().unwrap().contains("hết lượt thử lại"));
    assert_eq!(read_task(&row).retries_used, max);
    assert_eq!(read_task(&row).status, "failed");
    assert_eq!(f.events("task_started").len(), max as usize);
}

#[tokio::test]
async fn verification_failure_can_resume_then_closes_at_round_cap() {
    let f = Fixture::new();
    let row = f.running_plan();
    f.finish(&row, true, false, SUCCESS_REPORT, "");
    f.dispatch().await;
    assert_eq!(f.read_plan().status, "verifying");
    assert_eq!(f.read_plan().verify_round, 1);
    let failed = ["T1".to_string()];
    let plan =
        plan::report_verification(&f.state, &f.plan_id(), "fail", "Needs fixes", &failed).unwrap();
    assert_eq!(plan.status, "needs_fix");
    assert_eq!(plan.tasks[0].failure_kind, "verification_failed");

    let (status, body) = f.reply(&row).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    f.finish(&read_task(&row), true, false, SUCCESS_REPORT, "");
    f.dispatch().await;
    assert_eq!(f.read_plan().status, "verifying");
    assert_eq!(f.read_plan().verify_round, 2);
    let rounds: Vec<_> = f
        .events("verify_requested")
        .into_iter()
        .map(|event| event.payload["round"].clone())
        .collect();
    assert_eq!(rounds, [json!(1), json!(2)]);

    let plan = plan::report_verification(&f.state, &f.plan_id(), "fail", "Still failing", &failed)
        .unwrap();
    assert_eq!(plan.status, "unresolved");
    let closed = f.only_event("plan_closed");
    assert_eq!(closed.payload["verdict"], "unresolved");
    assert_eq!(closed.payload["failedTasks"], json!(["T1"]));
}

#[tokio::test]
async fn add_task_rejects_completed_and_rejected_plans() {
    for status in ["completed", "rejected"] {
        let f = Fixture::new();
        f.save(&f.plan(status, vec![task("T1", "completed", &[])]));
        let err = plan::add_task(&f.state, &f.plan_id(), input("T2"), None)
            .await
            .unwrap_err();
        assert_eq!(err.0, 409, "{err:?}");
        assert_eq!(f.read_plan().status, status);
        assert_eq!(f.read_plan().tasks.len(), 1);
        assert!(f.journal().is_empty());
    }
}

#[tokio::test]
async fn replacement_chain_rewires_dependencies_to_the_latest_task() {
    let f = Fixture::new();
    f.save(&f.plan(
        "executing",
        vec![
            task("T1", "completed", &[]),
            task("T2", "failed", &["T1"]),
            task("T3", "blocked", &["T2"]),
            task("T4", "blocked", &["T3"]),
        ],
    ));
    let mut replacement = input("T2b");
    replacement.depends_on = vec!["T1".into()];
    let plan = plan::add_task(&f.state, &f.plan_id(), replacement, Some("T2"))
        .await
        .unwrap();
    assert_eq!(plan.tasks[2].depends_on, ["T2b"]);
    let running = store::delegated_task_by_id(&plan.tasks[4].task_id).unwrap();
    f.finish(&running, false, false, "", "Replacement failed");

    let mut replacement = input("T2c");
    replacement.depends_on = vec!["T1".into()];
    let plan = plan::add_task(&f.state, &f.plan_id(), replacement, Some("T2b"))
        .await
        .unwrap();
    assert_eq!(plan.tasks[1].status, "superseded");
    assert_eq!(plan.tasks[4].status, "superseded");
    assert_eq!(plan.tasks[2].depends_on, ["T2c"]);
    assert_eq!(plan.tasks[3].depends_on, ["T3"]);
    assert_eq!(plan.tasks[5].depends_on, ["T1"]);
    assert_eq!(plan.tasks[5].status, "running");
    let replacements: Vec<_> = f
        .events("task_superseded")
        .into_iter()
        .map(|event| event.payload["replacementPlanTaskId"].clone())
        .collect();
    assert_eq!(replacements, [json!("T2b"), json!("T2c")]);
}

#[tokio::test]
async fn skip_can_unblock_or_cancel_entire_dependency_chain() {
    for unblock in [true, false] {
        let f = Fixture::new();
        f.save(&f.plan(
            "executing",
            vec![
                task("T1", "failed", &[]),
                task("T2", "blocked", &["T1"]),
                task("T3", "blocked", &["T2"]),
                task("T4", "blocked", &["T3"]),
            ],
        ));
        plan::skip_task(&f.state, &f.plan_id(), "T1", "Optional task", unblock)
            .await
            .unwrap();
        assert_eq!(f.read_plan().tasks[0].status, "skipped");
        assert_eq!(
            f.only_event("task_skipped").payload["unblockDependents"],
            unblock
        );
        if unblock {
            for index in 1..=3 {
                let plan = f.read_plan();
                assert_eq!(plan.tasks[index].status, "running", "{plan:?}");
                let row = store::delegated_task_by_id(&plan.tasks[index].task_id).unwrap();
                f.finish(&row, true, false, SUCCESS_REPORT, "");
                f.dispatch().await;
            }
            assert_eq!(f.events("task_completed").len(), 3);
            assert!(f.events("task_cancelled").is_empty());
        } else {
            assert!(f.read_plan().tasks[1..]
                .iter()
                .all(|task| task.status == "cancelled"));
            assert_eq!(f.events("task_cancelled").len(), 3);
            assert!(f.events("task_started").is_empty());
        }
        assert_eq!(f.read_plan().status, "verifying");
    }
}

#[tokio::test]
async fn concurrent_worker_failures_request_both_decisions_then_resolve_individually() {
    let f = Fixture::new();
    let first = f.worker("T1", "running");
    let second = f.worker("T2", "running");
    for row in [&first, &second] {
        insert(row);
    }
    f.save(&f.plan(
        "executing",
        vec![linked_task("T1", &first), linked_task("T2", &second)],
    ));
    for row in [&first, &second] {
        on_child_turn_finished(
            &f.state,
            &row.child_conversation_id,
            false,
            false,
            false,
            "",
            "Worker exited with status 1",
        );
    }
    eventually(|| !f.events("decision_required").is_empty()).await;
    let decision = f.only_event("decision_required");
    let pending: Vec<_> = decision.payload["pending"]
        .as_array()
        .unwrap()
        .iter()
        .map(|task| task["taskId"].as_str().unwrap())
        .collect();
    assert_eq!(pending, [&first.task_id, &second.task_id]);
    assert_eq!(f.events("task_failed").len(), 2);

    plan::skip_task(&f.state, &f.plan_id(), "T1", "Handle first", true)
        .await
        .unwrap();
    let remaining = f.events("decision_required");
    assert_eq!(remaining.len(), 2);
    assert_eq!(remaining[1].payload["pending"].as_array().unwrap().len(), 1);
    assert_eq!(remaining[1].payload["pending"][0]["taskId"], second.task_id);
    plan::skip_task(&f.state, &f.plan_id(), "T2", "Handle second", true)
        .await
        .unwrap();
    assert_eq!(f.read_plan().status, "verifying");
    assert_eq!(f.events("task_skipped").len(), 2);
}

#[tokio::test]
async fn dispatch_reuses_slots_without_failing_tasks_waiting_for_capacity() {
    let f = Fixture::new();
    let ids = ["T1", "T2", "T3", "T4", "T5"];
    f.save(&f.plan(
        "executing",
        ids.into_iter().map(|id| task(id, "planned", &[])).collect(),
    ));
    let cap = max_active_subagents(&settings().unwrap()) as usize;
    assert_eq!(cap, 2);
    f.dispatch().await;

    for (completed, id) in ids.into_iter().enumerate() {
        let expected_running = cap.min(ids.len() - completed);
        // A dispatch can hand off a reserved launch to another scheduled dispatcher.
        eventually(|| {
            store::count_delegated_running_by_root(&f.root) as usize >= expected_running
                && f.events("task_started").len() >= completed + expected_running
        })
        .await;
        let plan = f.read_plan();
        assert_eq!(
            plan.tasks
                .iter()
                .filter(|task| task.status == "running")
                .count(),
            expected_running
        );
        assert_eq!(
            store::count_delegated_running_by_root(&f.root) as usize,
            expected_running
        );
        let task = &plan.tasks[completed];
        assert_eq!((task.id.as_str(), task.status.as_str()), (id, "running"));
        let row = store::delegated_task_by_id(&task.task_id).unwrap();
        f.finish(&row, true, false, SUCCESS_REPORT, "");
        assert_eq!(
            store::count_delegated_running_by_root(&f.root) as usize,
            expected_running - 1
        );
        f.dispatch().await;
    }

    assert_eq!(f.read_plan().status, "verifying");
    assert_eq!(f.events("task_started").len(), ids.len());
    assert_eq!(f.events("task_completed").len(), ids.len());
    assert!(f.events("task_failed").is_empty());
}

#[tokio::test]
async fn repeated_approve_and_approve_after_close_return_conflict() {
    let f = Fixture::new();
    f.save(&f.plan("pending_approval", vec![task("T1", "completed", &[])]));
    let approve = || {
        f.request(
            "/api/delegation/plan/approve",
            Some(json!({"planId": f.plan_id()})),
        )
    };
    let (first, second) = tokio::join!(approve(), approve());
    let statuses = [first.0, second.0];
    assert!(
        statuses.contains(&StatusCode::OK) && statuses.contains(&StatusCode::CONFLICT),
        "{first:?}, {second:?}"
    );

    f.dispatch().await;
    plan::report_verification(&f.state, &f.plan_id(), "pass", "Passed", &[]).unwrap();
    let (status, body) = approve().await;
    assert_eq!(status, StatusCode::CONFLICT, "{body}");
    assert_eq!(f.read_plan().status, "completed");
    f.only_event("plan_approved");
}

#[test]
fn journal_prunes_only_acknowledged_history_beyond_500_entries() {
    let f = Fixture::new();
    let acknowledged: Vec<_> = (0..506)
        .map(|index| f.append("task_completed", json!({"index": index})).seq)
        .collect();
    let unacked: Vec<_> = (506..510)
        .map(|index| f.append("task_completed", json!({"index": index})).seq)
        .collect();
    let cursor = *acknowledged.last().unwrap();
    assert_eq!(f.journal().len(), 510);
    assert!(store::pm_event_ack(&f.root, cursor));

    let retained = &acknowledged[acknowledged.len() - 500..];
    let journal = f.journal();
    assert_eq!(
        journal.iter().map(|event| event.seq).collect::<Vec<_>>(),
        [retained, &unacked].concat()
    );
    assert_eq!(store::pm_event_cursor(&f.root), cursor);
}

#[test]
fn concurrent_journal_appends_are_unique_ordered_and_lossless() {
    let f = Fixture::new();
    let threads = 8;
    let per_thread = 32;
    let start = std::sync::Barrier::new(threads);
    let plan_id = f.plan_id();
    let mut ids = std::thread::scope(|scope| {
        let root = &f.root;
        let plan = &plan_id;
        let start = &start;
        let handles: Vec<_> = (0..threads)
            .map(|thread| {
                scope.spawn(move || {
                    start.wait();
                    (0..per_thread)
                        .map(|index| {
                            store::pm_event_append(
                                root,
                                plan,
                                "task_completed",
                                "",
                                json!({"thread": thread, "index": index}),
                            )
                            .unwrap()
                            .seq
                        })
                        .collect::<Vec<_>>()
                })
            })
            .collect();
        handles
            .into_iter()
            .flat_map(|handle| handle.join().unwrap())
            .collect::<Vec<_>>()
    });
    ids.sort_unstable();
    assert_eq!(ids.len(), threads * per_thread);
    assert!(ids.windows(2).all(|pair| pair[0] < pair[1]));
    assert_eq!(
        f.journal()
            .iter()
            .map(|event| event.seq)
            .collect::<Vec<_>>(),
        ids
    );
}

#[tokio::test]
async fn peek_never_acks_or_registers_waiter_or_idle_poll() {
    let f = Fixture::new();
    let event = f.append("task_completed", json!({"summary": "Unacked"}));
    let uri = format!("/api/delegation/events?parentId={}", f.root);
    let (status, body) = f.request(&format!("{uri}&peek=true"), None).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["events"][0]["seq"], event.seq);

    let (status, body) = f
        .request(
            &format!("{uri}&peek=true&afterSeq={}&timeoutSecs=1", event.seq),
            None,
        )
        .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["events"], json!([]));
    assert_eq!(body["idlePolls"], 0);
    assert_eq!(store::pm_event_cursor(&f.root), 0);
    assert!(!events::waiter_seen_within(
        &f.root,
        Duration::from_secs(60)
    ));

    let (status, body) = f
        .request(&format!("{uri}&afterSeq={}", event.seq), None)
        .await;
    assert_eq!(status, StatusCode::OK, "{body}");
    assert_eq!(body["idlePolls"], 1);
    assert_eq!(store::pm_event_cursor(&f.root), event.seq);
    assert!(events::waiter_seen_within(&f.root, Duration::from_secs(60)));
}

#[tokio::test]
async fn running_plan_can_change_the_model_of_a_waiting_task_only() {
    let f = Fixture::new();
    f.save(&f.plan(
        "executing",
        vec![
            task("T1", "completed", &[]),
            task("T2", "planned", &["T1"]),
            task("T3", "running", &[]),
        ],
    ));
    let other = settings().unwrap().models[1].model.clone();
    let plan = plan::override_task_model(&f.state, &f.plan_id(), "T2", &other).unwrap();
    assert_eq!(plan.tasks[1].assigned_model, other);
    assert_eq!(plan.tasks[1].requested_model, other);
    assert_eq!(f.read_plan().tasks[1].assigned_model, other);
    // Task đã chạy / đã xong: từ chối, không đổi gì.
    for id in ["T1", "T3"] {
        let err = plan::override_task_model(&f.state, &f.plan_id(), id, &other).unwrap_err();
        assert_eq!(err.0, 409, "{id}: {err:?}");
    }
    assert_ne!(f.read_plan().tasks[0].assigned_model, other);
    // Model rỗng: 400.
    assert_eq!(
        plan::override_task_model(&f.state, &f.plan_id(), "T2", " ")
            .unwrap_err()
            .0,
        400
    );
    // Kế hoạch đã đóng: 409.
    f.save(&f.plan("completed", vec![task("T2", "planned", &[])]));
    assert_eq!(
        plan::override_task_model(&f.state, &f.plan_id(), "T2", &other)
            .unwrap_err()
            .0,
        409
    );
}

fn task_edit(value: serde_json::Value) -> crate::models::PmPlanTaskEdit {
    serde_json::from_value(value).unwrap()
}

#[tokio::test]
async fn edit_task_changes_any_field_of_a_waiting_task_atomically() {
    let f = Fixture::new();
    f.save(&f.plan(
        "executing",
        vec![
            task("T1", "running", &[]),
            task("T2", "planned", &["T1"]),
            task("T3", "planned", &["T2"]),
        ],
    ));
    let other = settings().unwrap().models[1].model.clone();
    let plan = plan::edit_task(
        &f.state,
        &f.plan_id(),
        task_edit(json!({
            "id": "T3", "model": other, "title": "Tên mới", "prompt": "Prompt mới",
            "scopeFiles": ["a.rs"], "dependsOn": ["T1"], "acceptanceCriteria": ["ok"],
            "estimatedComplexity": "large", "role": "reviewer"
        })),
    )
    .await
    .unwrap();
    let t3 = &plan.tasks[2];
    assert_eq!(t3.assigned_model, other);
    assert_eq!(t3.requested_model, other);
    assert_eq!(t3.title, "Tên mới");
    assert_eq!(t3.prompt, "Prompt mới");
    assert_eq!(t3.scope_files, ["a.rs"]);
    assert_eq!(t3.depends_on, ["T1"]);
    assert_eq!(t3.acceptance_criteria, ["ok"]);
    assert_eq!(t3.estimated_complexity, "large");
    assert_eq!(t3.role, "reviewer");
    assert_eq!(t3.wave, plan.tasks[1].wave);
    assert_eq!(f.read_plan().tasks[2].title, "Tên mới");

    let before = serde_json::to_value(f.read_plan()).unwrap();
    for (edit, code) in [
        (json!({"id": "T1", "title": "x"}), 409),
        (json!({"id": "T2", "model": " "}), 400),
        (json!({"id": "T2", "dependsOn": ["T2"]}), 400),
        (json!({"id": "T2", "dependsOn": ["nope"]}), 400),
        (json!({"id": "T2", "title": " "}), 400),
        (json!({"id": "T2"}), 400),
        (json!({"id": "T9", "title": "x"}), 404),
    ] {
        let err = plan::edit_task(&f.state, &f.plan_id(), task_edit(edit.clone()))
            .await
            .unwrap_err();
        assert_eq!(err.0, code, "{edit}: {err:?}");
    }
    assert_eq!(serde_json::to_value(f.read_plan()).unwrap(), before);

    f.save(&f.plan("completed", vec![task("T2", "planned", &[])]));
    let err = plan::edit_task(
        &f.state,
        &f.plan_id(),
        task_edit(json!({"id": "T2", "title": "x"})),
    )
    .await
    .unwrap_err();
    assert_eq!(err.0, 409);
}
