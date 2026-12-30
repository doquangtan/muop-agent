//! Chat agy qua hub (RPC Cascade), giống cách extension Antigravity gọi hub.
//!
//! - Cuộc hội thoại mới: `StartCascade` (id cascade chính là id cuộc hội thoại). Cuộc cũ: giữ id.
//! - Gửi tin: `SendUserCascadeMessage` với model trong `cascadeConfig.plannerConfig.planModel`.
//! - Theo dõi: `GetCascadeTrajectory` (status `CASCADE_RUN_STATUS_RUNNING` / `IDLE`) và
//!   `GetCascadeTrajectorySteps` (các bước từ `stepOffset`). Văn bản đi vào cùng sự kiện `step_update`
//!   như đường ACP, nên phần kết thúc lượt (`finish_turn`) không đổi.
//! - Câu hỏi của agy (bước `ASK_QUESTION` ở trạng thái WAITING) kết thúc lượt, như đường ACP. Tin nhắn kế
//!   tiếp của người dùng là đáp án và được gửi bằng `HandleCascadeUserInteraction` (`writeInResponse`).
//! - Dừng: `CancelCascadeInvocation`.
//! - Ảnh đính kèm, hoặc hub không chạy, hoặc model không có trong hub: dùng đường ACP cũ (xem `start.rs`).

use super::acp::step_update;
use super::events::handle_agy_event;
use super::finish::finish_turn;
use super::provider::Provider;
use super::state::AppState;
use super::turn::{TurnCtx, TurnState};
use crate::agy_hub::HubClient;
use crate::models::BackgroundTask;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

const POLL_EVERY: Duration = Duration::from_millis(400);
/// Khoảng hỏi khi agent điều phối đã dừng để chờ subagent chạy nền
const SUBAGENT_POLL: Duration = Duration::from_secs(2);
/// Sau khi tác vụ nền vừa hết mà hub vẫn IDLE, chờ thêm ngắn để kịp nhận lượt tự sinh (`SYSTEM_MESSAGE`)
const BG_WAKE_GRACE: Duration = Duration::from_secs(5);
/// Sau khi subagent đã xong, chờ thêm để agent điều phối kịp tiếp tục (nhận kết quả subagent)
const SUBAGENT_GRACE: Duration = Duration::from_secs(15);
/// Quá thời gian này thì lượt được coi là lỗi (tránh treo luồng nền mãi). Gồm cả thời gian chờ subagent.
const TURN_LIMIT: Duration = Duration::from_secs(60 * 60);
const RPC_TIMEOUT: Duration = Duration::from_secs(60);
/// Số lỗi RPC liên tiếp chịu được trong lúc theo dõi trước khi báo lỗi lượt
const MAX_POLL_ERRORS: u32 = 10;
const MODELS_TTL: Duration = Duration::from_secs(600);

const SOURCE_CLI: &str = "CORTEX_TRAJECTORY_SOURCE_CLI";
const RUN_IDLE: &str = "CASCADE_RUN_STATUS_IDLE";
const RUN_RUNNING: &str = "CASCADE_RUN_STATUS_RUNNING";
const STEP_USER: &str = "CORTEX_STEP_TYPE_USER_INPUT";
const STEP_PLANNER: &str = "CORTEX_STEP_TYPE_PLANNER_RESPONSE";
const STEP_INVOKE_SUBAGENT: &str = "CORTEX_STEP_TYPE_INVOKE_SUBAGENT";
const STEP_ASK: &str = "CORTEX_STEP_TYPE_ASK_QUESTION";
const STEP_ERROR: &str = "CORTEX_STEP_TYPE_ERROR_MESSAGE";
const STATUS_DONE: &str = "CORTEX_STEP_STATUS_DONE";

/// Một câu hỏi của agy đang chờ đáp án
#[derive(Clone)]
struct Question {
    trajectory_id: String,
    step_index: u64,
    questions: Vec<String>,
    /// Đáp án có sẵn của từng câu (cùng thứ tự với `questions`)
    options: Vec<Vec<String>>,
}

/// Lượt đang theo dõi trên hub
struct LiveTurn {
    cancel: AtomicBool,
    client: HubClient,
}

#[derive(Default)]
struct Registry {
    turns: HashMap<String, Arc<LiveTurn>>,
    questions: HashMap<String, Question>,
}

fn registry() -> &'static Mutex<Registry> {
    static REG: OnceLock<Mutex<Registry>> = OnceLock::new();
    REG.get_or_init(|| Mutex::new(Registry::default()))
}

/// Bảng model của hub: id (như `gemini-4-hydrogen-low`) → enum `Model` của Cascade (`MODEL_PLACEHOLDER_M527`)
fn models_cache() -> &'static Mutex<Option<(Instant, HashMap<String, String>)>> {
    static CACHE: OnceLock<Mutex<Option<(Instant, HashMap<String, String>)>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(None))
}

/// Yêu cầu một lượt agy
pub(crate) struct Request {
    /// Id cuộc hội thoại (rỗng hoặc `new` cho cuộc mới)
    pub conversation_id: String,
    /// `file://` của thư mục project
    pub project_uri: String,
    /// Model dạng id của agy (không có tiền tố `agy:`)
    pub model_id: String,
    pub text: String,
}

/// Kết quả khởi động lượt: id cuộc hội thoại và chỉ số bước cần đọc từ đó
pub(crate) struct Started {
    pub cascade_id: String,
    pub cursor: u64,
}

/// Enum model của Cascade cho một id model (hoặc `None` nếu hub không có model đó)
fn model_enum(client: &HubClient, model_id: &str) -> Result<Option<String>, String> {
    let fresh = models_cache().lock().ok().and_then(|c| {
        c.as_ref()
            .filter(|(at, _)| at.elapsed() < MODELS_TTL)
            .map(|(_, m)| m.clone())
    });
    let map = match fresh {
        Some(map) => map,
        None => {
            let root = client.call("GetAvailableModels", &json!({}), RPC_TIMEOUT)?;
            let mut map = HashMap::new();
            if let Some(models) = root.pointer("/response/models").and_then(Value::as_object) {
                for (id, info) in models {
                    if let Some(e) = info.get("model").and_then(Value::as_str) {
                        map.insert(id.clone(), e.to_string());
                    }
                }
            }
            if let Ok(mut c) = models_cache().lock() {
                *c = Some((Instant::now(), map.clone()));
            }
            map
        }
    };
    Ok(map.get(model_id).cloned())
}

/// Số bước đã có trong cuộc hội thoại (0 nếu chưa có: proto3 bỏ giá trị 0)
fn total_steps(client: &HubClient, cid: &str) -> Result<u64, String> {
    let root = client.call(
        "GetCascadeTrajectory",
        &json!({ "cascadeId": cid }),
        RPC_TIMEOUT,
    )?;
    Ok(root
        .get("numTotalSteps")
        .and_then(Value::as_u64)
        .unwrap_or(0))
}

/// Bắt đầu lượt: StartCascade (nếu cuộc mới) và SendUserCascadeMessage, hoặc đáp án cho câu hỏi đang chờ.
/// Chạy trong luồng blocking (RPC đồng bộ).
pub(crate) async fn start(client: HubClient, req: Request) -> Result<Started, String> {
    tokio::task::spawn_blocking(move || start_blocking(&client, req))
        .await
        .map_err(|e| format!("lỗi nội bộ khi gửi lượt agy: {e}"))?
}

fn start_blocking(client: &HubClient, req: Request) -> Result<Started, String> {
    let cid_in = req.conversation_id.trim().to_string();
    let known = !cid_in.is_empty() && cid_in != "new" && !cid_in.starts_with("sim-");
    if known {
        let pending = registry()
            .lock()
            .ok()
            .and_then(|r| r.questions.get(&cid_in).cloned());
        if let Some(q) = pending {
            let cursor = total_steps(client, &cid_in)?;
            answer_blocking(client, &cid_in, &q, &req.text).map_err(tag_send_error)?;
            if let Ok(mut r) = registry().lock() {
                r.questions.remove(&cid_in);
            }
            return Ok(Started {
                cascade_id: cid_in,
                cursor,
            });
        }
    }
    let Some(enum_name) = model_enum(client, &req.model_id)? else {
        return Err(format!("hub agy không có model {}", req.model_id));
    };
    let cid = if known {
        cid_in
    } else {
        let root = client.call(
            "StartCascade",
            &json!({ "source": SOURCE_CLI, "workspaceUris": [req.project_uri] }),
            RPC_TIMEOUT,
        )?;
        root.get("cascadeId")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .ok_or("hub agy không trả về mã cuộc hội thoại")?
            .to_string()
    };
    let cursor = total_steps(client, &cid)?;
    let message_text = req
        .text
        .replace(crate::delegation::PENDING_NEW_CONV_ID, &cid);
    client
        .call(
            "SendUserCascadeMessage",
            &json!({
                "cascadeId": cid,
                "items": [{ "text": message_text }],
                "cascadeConfig": send_cascade_config(&enum_name),
            }),
            RPC_TIMEOUT,
        )
        .map_err(tag_send_error)?;
    Ok(Started {
        cascade_id: cid,
        cursor,
    })
}

/// `cascadeConfig` của một lượt gửi. Model nằm ở `plannerConfig.planModel`. Lệnh shell (`runCommand`) chạy NGOÀI
/// sandbox của terminal: trên macOS sandbox chặn lệnh như chụp màn hình (`Operation not permitted`), và hub bỏ qua
/// trường không biết nên phải đặt đúng đường dẫn `plannerConfig.toolConfig.runCommand` (đối chiếu với descriptor của
/// binary agy 1.5.32). Chỉ dùng khi chế độ quyền là toàn quyền (lượt hỏi đi đường ACP).
fn send_cascade_config(plan_model: &str) -> Value {
    json!({
        "plannerConfig": {
            "planModel": plan_model,
            "toolConfig": {
                "runCommand": {
                    "enableTerminalSandbox": false,
                    "readOnlySandbox": false,
                },
            },
        },
    })
}

/// Đáp án (`writeInResponse`) cho từng câu hỏi của agy. Tin nhắn có dòng `- <câu hỏi>: <đáp án>` (định dạng app gửi
/// khi trả lời nhiều câu) thì lấy đúng đáp án của từng câu. Không có dòng nào khớp thì toàn bộ tin nhắn là đáp án
/// của câu đầu, các câu sau để trống để agy hỏi lại (như trước).
pub(crate) fn writein_answers(text: &str, questions: &[String]) -> Vec<String> {
    let lines: Vec<&str> = text.lines().map(str::trim).collect();
    let structured = |q: &str| -> Option<String> {
        let prefix = format!("- {q}: ");
        lines
            .iter()
            .find_map(|l| l.strip_prefix(prefix.as_str()))
            .map(|a| a.trim().to_string())
            .filter(|a| !a.is_empty())
    };
    let any_structured = questions.iter().any(|q| structured(q).is_some());
    questions
        .iter()
        .enumerate()
        .map(|(i, q)| {
            if any_structured {
                structured(q).unwrap_or_default()
            } else if i == 0 {
                text.trim().to_string()
            } else {
                String::new()
            }
        })
        .collect()
}

fn answer_blocking(client: &HubClient, cid: &str, q: &Question, text: &str) -> Result<(), String> {
    let answers = writein_answers(text, &q.questions);
    let responses: Vec<Value> = q
        .questions
        .iter()
        .zip(answers)
        .map(|(question, answer)| json!({ "question": question, "writeInResponse": answer }))
        .collect();
    client.call(
        "HandleCascadeUserInteraction",
        &json!({
            "cascadeId": cid,
            "interaction": {
                "trajectoryId": q.trajectory_id,
                "stepIndex": q.step_index,
                "askQuestion": { "responses": responses },
            },
        }),
        RPC_TIMEOUT,
    )?;
    Ok(())
}

/// Chạy nền việc theo dõi một lượt đã bắt đầu, rồi kết thúc lượt. `ctx` và `st` đã được chuẩn bị.
/// Body `HandleCascadeUserInteraction` duyệt một bước XIN QUYỀN CHẠY LỆNH của hub (`requestedInteraction.permission`
/// với `resource.action == "command"`, đang WAITING) hoặc gọi MCP của chính `muop-agent`
/// (`resource.action == "mcp"` và `resource.target` bắt đầu bằng `"muop-agent/"`). Trả `None` nếu bước không phải yêu cầu như vậy.
/// Cho phép lệnh và chạy ngoài sandbox (`sandboxOverride`): app không có giao diện duyệt nên hub sẽ treo mãi.
/// Trường nằm đúng trong `CascadeUserInteraction.permission` (đối chiếu descriptor của binary agy 1.5.32).
///
/// `full_access` (preset agy là toàn quyền): tự cho phép MỌI quyền đang chờ (file, mcp, mạng...), không chỉ lệnh và
/// MCP của muop. Khi đang hỏi, chỉ lệnh và MCP của muop được tự duyệt như trước.
pub(crate) fn command_permission_answer(
    cid: &str,
    step: &Value,
    index: u64,
    full_access: bool,
) -> Option<Value> {
    if step.get("status").and_then(Value::as_str) != Some("CORTEX_STEP_STATUS_WAITING") {
        return None;
    }
    let permission = step.pointer("/requestedInteraction/permission")?;
    let action = permission
        .pointer("/resource/action")
        .and_then(Value::as_str);
    let target = permission
        .pointer("/resource/target")
        .and_then(Value::as_str)
        .unwrap_or("");
    let is_command = action == Some("command");
    let mcp_prefix = format!("{}/", crate::mcp::SERVER_NAME);
    let is_muop_mcp = action == Some("mcp") && target.starts_with(&mcp_prefix);
    if !full_access && !is_command && !is_muop_mcp {
        return None;
    }
    let trajectory_id = step
        .pointer("/metadata/sourceTrajectoryStepInfo/trajectoryId")
        .and_then(Value::as_str)
        .unwrap_or("");
    let perm_answer = if is_command {
        json!({ "allow": true, "sandboxOverride": true })
    } else {
        json!({ "allow": true })
    };
    Some(json!({
        "cascadeId": cid,
        "interaction": {
            "trajectoryId": trajectory_id,
            "stepIndex": index,
            "permission": perm_answer,
        },
    }))
}

/// Số bước gần nhất (trước `cursor`) được xét lại mỗi lần poll: bước xin quyền có thể chuyển
/// PENDING → RUNNING → WAITING sau khi cursor đã đi qua nó.
const PERMISSION_LOOKBACK: u64 = 8;

/// Tự duyệt các bước xin quyền chạy lệnh đang chờ trong cửa sổ gần nhất. Mỗi bước chỉ gửi một lần (`approved`).
/// Preset agy là toàn quyền (TURBO/AUTO/NONE). Không đọc được preset thì coi là đang hỏi: lỗi thoáng qua không được
/// làm lượt tự duyệt quyền file.
fn agy_full_access(client: &HubClient) -> bool {
    client
        .call("GetPermissionSettings", &json!({}), Duration::from_secs(5))
        .ok()
        .and_then(|v| {
            v.get("globalPreset")
                .and_then(Value::as_str)
                .map(crate::chat::agy_preset_is_full)
        })
        .unwrap_or(false)
}

fn approve_waiting_commands(
    client: &HubClient,
    cid: &str,
    cursor: u64,
    approved: &mut std::collections::HashSet<u64>,
    full_access: bool,
) {
    let from = cursor.saturating_sub(PERMISSION_LOOKBACK);
    let Ok(root) = client.call(
        "GetCascadeTrajectorySteps",
        &json!({ "cascadeId": cid, "stepOffset": from }),
        RPC_TIMEOUT,
    ) else {
        return;
    };
    let Some(steps) = root.get("steps").and_then(Value::as_array) else {
        return;
    };
    for (i, step) in steps.iter().enumerate() {
        let index = from + i as u64;
        if index >= cursor {
            break;
        }
        let Some(body) = command_permission_answer(cid, step, index, full_access) else {
            continue;
        };
        if !approved.insert(index) {
            continue;
        }
        match client.call("HandleCascadeUserInteraction", &body, RPC_TIMEOUT) {
            Ok(_) => {
                eprintln!("[AGY_CASCADE] cid={cid} đã duyệt quyền (command/muop-agent MCP) ở bước {index}")
            }
            Err(e) => eprintln!("[AGY_CASCADE] cid={cid} duyệt quyền bước {index} lỗi: {e}"),
        }
    }
}

pub(crate) fn spawn_run(ctx: TurnCtx, st: TurnState, client: HubClient, cid: String, cursor: u64) {
    let state = ctx.state.clone();
    let cid_guard = cid.clone();
    tokio::task::spawn_blocking(move || {
        // Nếu vòng theo dõi panic, stream vẫn phải được chốt (không để kẹt ở trạng thái đang chạy)
        let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            run(ctx, st, client, cid, cursor)
        }));
        if outcome.is_err() {
            eprintln!("[AGY_CASCADE] cid={cid_guard} vòng theo dõi bị panic, chốt stream");
            if let Ok(mut r) = registry().lock() {
                r.turns.remove(&cid_guard);
            }
            super::finish::mark_stream_crashed(&state, &cid_guard);
        }
    });
}

/// Trần cho lượt agy còn tác vụ nền: quá mức này thì dừng theo dõi (cùng cỡ với giới hạn của lệnh build/test dài)
const BG_WAIT_LIMIT: Duration = Duration::from_secs(2 * 60 * 60);
/// Cascade không bao giờ chuyển sang `RUNNING` (tin nhắn không được xử lý) quá mức này thì báo lỗi, không đợi đến hết
/// [`TURN_LIMIT`]
const NEVER_STARTED_LIMIT: Duration = Duration::from_secs(60);

/// Chỉ trừ thời gian chạy thực vào TURN_LIMIT. Khi agent tiếp tục sau
/// một lệnh nền dài, phần thời gian còn lại của lượt phải được giữ nguyên.
struct TurnClock {
    deadline: Instant,
    background_since: Option<Instant>,
}

impl TurnClock {
    fn new(now: Instant) -> Self {
        Self {
            deadline: now + TURN_LIMIT,
            background_since: None,
        }
    }

    fn wait_for_background(&mut self, now: Instant) {
        self.background_since.get_or_insert(now);
    }

    fn resume(&mut self, now: Instant) {
        if let Some(since) = self.background_since.take() {
            self.deadline += now.duration_since(since);
        }
    }

    fn timeout_error(&self, now: Instant) -> Option<&'static str> {
        match self.background_since {
            Some(since) if now.duration_since(since) > BG_WAIT_LIMIT => {
                Some("Tác vụ nền của lượt agy chạy quá 2 giờ, đã dừng theo dõi")
            }
            None if now > self.deadline => Some("Lượt agy quá thời gian"),
            _ => None,
        }
    }
}

/// Mã subagent trong một bước: bước tạo subagent (`Created the following subagent: {conversationId: ...}`)
/// hoặc danh sách subagent đang hoạt động (`You have N active subagent(s): [...]`).
fn subagent_ids(step: &Value) -> Vec<String> {
    // Bước gọi subagent của hub: `invokeSubagent.results[].conversationId`
    let invoke = step.get("type").and_then(Value::as_str) == Some(STEP_INVOKE_SUBAGENT);
    let text = step.to_string();
    if !invoke
        && !text.contains("Created the following subagent")
        && !text.contains("active subagent(s)")
    {
        return Vec::new();
    }
    let mut out = Vec::new();
    collect_conversation_ids(step, &mut out);
    out
}

/// Số bước phía trước để tìm subagent đang hoạt động khi lượt bắt đầu
const SUBAGENT_LOOKBACK: u64 = 500;

/// Subagent đang hoạt động khi lượt bắt đầu: lấy từ các bước trước lượt (danh sách hoặc lần tạo gần nhất).
/// Lượt "tiếp tục" thường chỉ nhận kết quả của subagent đã tạo ở lượt trước.
fn recent_subagent_ids(client: &HubClient, cid: &str, cursor: u64) -> Vec<String> {
    let from = cursor.saturating_sub(SUBAGENT_LOOKBACK);
    let Ok(v) = client.call(
        "GetCascadeTrajectorySteps",
        &json!({ "cascadeId": cid, "stepOffset": from }),
        RPC_TIMEOUT,
    ) else {
        return Vec::new();
    };
    let steps = v
        .get("steps")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let mut out = Vec::new();
    for step in steps.iter().take((cursor - from) as usize) {
        for id in subagent_ids(step) {
            push_unique(&id, &mut out);
        }
    }
    out
}

fn collect_conversation_ids(v: &Value, out: &mut Vec<String>) {
    match v {
        Value::Object(map) => {
            for (key, val) in map {
                if key == "conversationId" {
                    push_unique(val.as_str().unwrap_or(""), out);
                }
                collect_conversation_ids(val, out);
            }
        }
        Value::Array(items) => {
            for item in items {
                collect_conversation_ids(item, out);
            }
        }
        // Bước của agy thường ghi JSON trong chuỗi văn bản: `"conversationId": "<id>"`
        Value::String(text) => {
            let mut rest = text.as_str();
            while let Some(pos) = rest.find("\"conversationId\"") {
                rest = &rest[pos + "\"conversationId\"".len()..];
                let Some(after_colon) = rest.trim_start().strip_prefix(':') else {
                    continue;
                };
                let Some(quoted) = after_colon.trim_start().strip_prefix('"') else {
                    continue;
                };
                if let Some(end) = quoted.find('"') {
                    push_unique(&quoted[..end], out);
                    rest = &quoted[end..];
                }
            }
        }
        _ => {}
    }
}

fn push_unique(id: &str, out: &mut Vec<String>) {
    if !id.is_empty() && !out.iter().any(|x| x == id) {
        out.push(id.to_string());
    }
}

/// Có subagent nào trong danh sách còn đang làm việc không (lỗi khi hỏi thì coi như không làm việc, không treo lượt).
/// Không dùng riêng `status` của run: khi subagent đang chờ một lệnh nền, run có thể báo IDLE trong khi bước lệnh
/// vẫn RUNNING. Vì vậy xem thêm trạng thái các bước cuối: còn bước đang chạy thì subagent còn việc.
fn any_subagent_running(client: &HubClient, ids: &[String]) -> bool {
    ids.iter()
        .any(|id| cascade_busy(client, id, RPC_TIMEOUT).unwrap_or(false))
}

/// Một cascade (subagent) còn đang làm việc trên hub: run `RUNNING`/`WAITING`, còn bước chưa kết thúc
/// (không phải daemon) trong `STEP_TAIL` bước cuối, hoặc còn subagent con (cháu) đang làm việc.
/// `None` khi hub không trả lời (lỗi hoặc quá `timeout`), để người gọi tự chọn cách tin khác.
pub(crate) fn cascade_busy(client: &HubClient, id: &str, timeout: Duration) -> Option<bool> {
    cascade_busy_depth(client, id, timeout, 2)
}

fn cascade_busy_depth(client: &HubClient, id: &str, timeout: Duration, depth: u8) -> Option<bool> {
    let root = client
        .call("GetCascadeTrajectory", &json!({ "cascadeId": id }), timeout)
        .ok()?;
    let status = root.get("status").and_then(Value::as_str).unwrap_or("");
    if status == RUN_RUNNING || status.contains("WAITING") {
        return Some(true);
    }
    let total = root
        .get("numTotalSteps")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let tail = client
        .call(
            "GetCascadeTrajectorySteps",
            &json!({ "cascadeId": id, "stepOffset": total.saturating_sub(STEP_TAIL) }),
            timeout,
        )
        .ok()?;
    let steps = tail
        .get("steps")
        .and_then(Value::as_array)
        .map(Vec::as_slice)
        .unwrap_or(&[]);
    if cascade_steps_busy(steps) {
        return Some(true);
    }
    if depth > 0 {
        let mut children = Vec::new();
        for s in steps {
            for child in subagent_ids(s) {
                if child != id {
                    push_unique(&child, &mut children);
                }
            }
        }
        if children
            .iter()
            .any(|child| cascade_busy_depth(client, child, timeout, depth - 1).unwrap_or(false))
        {
            return Some(true);
        }
    }
    Some(false)
}

/// Số bước cuối của subagent cần xem khi kiểm tra có đang làm việc không.
/// Subagent có thể đẩy lệnh dài (build/test) ra nền rồi làm thêm nhiều bước trước khi sang trạng thái chờ,
/// nên cần cửa sổ đủ rộng như agent chính (`MAIN_TAIL`).
const STEP_TAIL: u64 = 100;

/// Có bước nào chưa kết thúc (không phải daemon) trong đoạn bước cuối của cascade không. Hàm thuần, có test.
pub(crate) fn cascade_steps_busy(steps: &[Value]) -> bool {
    steps.iter().any(|s| {
        let in_progress = s
            .get("status")
            .and_then(Value::as_str)
            .is_some_and(step_in_progress);
        if !in_progress {
            return false;
        }
        let is_daemon = s
            .pointer("/taskDetails/isDaemon")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        !is_daemon
    })
}

/// Trạng thái bước còn đang thực hiện (chưa xong)
fn step_in_progress(status: &str) -> bool {
    matches!(
        status,
        "CORTEX_STEP_STATUS_RUNNING"
            | "CORTEX_STEP_STATUS_ACTIVE"
            | "CORTEX_STEP_STATUS_PENDING"
            | "CORTEX_STEP_STATUS_WAITING"
    )
}

/// Số bước cuối của agent chính cần xem khi tìm tác vụ nền (agent có thể làm thêm vài bước sau khi chạy lệnh nền)
const MAIN_TAIL: u64 = 100;

/// Tác vụ nền của agent chính trong một đoạn bước: bước đang thực hiện (thường là `GENERIC` khi đang chạy trên
/// agy mới, hoặc `RUN_COMMAND`) có `taskDetails` không phải daemon (`isDaemon != true`). Lúc đó cascade báo
/// `IDLE` (agent đã kết thúc lượt theo chỉ dẫn của agy) nhưng lệnh còn chạy, và agy sẽ tự đánh thức agent
/// khi lệnh xong. Hàm thuần, có test.
pub(crate) fn background_tasks_in(steps: &[Value]) -> Vec<BackgroundTask> {
    steps
        .iter()
        .filter(|s| {
            s.get("status")
                .and_then(Value::as_str)
                .is_some_and(step_in_progress)
        })
        .filter_map(|s| {
            let task = s.get("taskDetails")?;
            if task
                .get("isDaemon")
                .and_then(Value::as_bool)
                .unwrap_or(false)
            {
                return None;
            }
            let text =
                |v: Option<&Value>| v.and_then(Value::as_str).unwrap_or("").trim().to_string();
            let id = text(task.get("id"));
            if id.is_empty() {
                return None;
            }
            let description = [
                task.get("description"),
                s.pointer("/runCommand/commandLine"),
                s.pointer("/generic/args/CommandLine"),
                s.pointer("/generic/args/Description"),
                task.get("title"),
            ]
            .into_iter()
            .map(text)
            .find(|d| !d.is_empty())
            .unwrap_or_default();
            Some(BackgroundTask {
                id,
                description,
                started_at: text(task.get("movedToBackgroundAt")),
            })
        })
        .collect()
}

/// Lỗi đọc hub không xác nhận tác vụ nền đã kết thúc. Đọc lại các bước
/// cuối theo cursor đã có, kể cả khi không có bước mới.
fn main_background_tasks(
    client: &HubClient,
    cid: &str,
    cursor: u64,
) -> Result<Vec<BackgroundTask>, String> {
    let tail = client.call(
        "GetCascadeTrajectorySteps",
        &json!({ "cascadeId": cid, "stepOffset": cursor.saturating_sub(MAIN_TAIL) }),
        RPC_TIMEOUT,
    )?;
    background_tasks_from_tail(&tail)
}

fn background_tasks_from_tail(tail: &Value) -> Result<Vec<BackgroundTask>, String> {
    let steps = tail
        .get("steps")
        .and_then(Value::as_array)
        .filter(|steps| !steps.is_empty())
        .ok_or("Hub agy không trả về các bước để kiểm tra tác vụ nền")?;
    Ok(background_tasks_in(steps))
}

/// Báo stream đang `background_wait` kèm danh sách tác vụ (chỉ phát lại khi danh sách đổi)
fn publish_background_wait(
    ctx: &TurnCtx,
    st: &TurnState,
    cid: &str,
    tasks: &[BackgroundTask],
    last: &mut Vec<BackgroundTask>,
) {
    if last.as_slice() == tasks {
        return;
    }
    *last = tasks.to_vec();
    eprintln!(
        "[AGY_CASCADE] cid={cid} IDLE: chờ {} tác vụ nền ({})",
        tasks.len(),
        tasks
            .iter()
            .map(|t| t.id.as_str())
            .collect::<Vec<_>>()
            .join(", ")
    );
    ctx.emit(
        cid,
        super::turn::with_thoughts(&st.committed, &st.thoughts),
        "background_wait",
        String::new(),
    );
    let updated = ctx.state.active_streams.lock().ok().and_then(|mut m| {
        m.get_mut(cid).map(|s| {
            s.background_tasks = tasks.to_vec();
            s.clone()
        })
    });
    if let Some(s) = updated {
        ctx.state.broadcast_stream_state(&s);
    }
}

/// Số cuộc hội thoại agy đang có lượt chạy hoặc đang chờ trả lời câu hỏi. Lượt chờ trả lời không có thời hạn: chỉ
/// người dùng dừng hoặc trả lời mới kết thúc, nên được tính như lượt đang chạy.
pub(crate) fn active_turns() -> usize {
    registry()
        .lock()
        .map(|r| {
            let mut ids: std::collections::HashSet<&String> = r.turns.keys().collect();
            ids.extend(r.questions.keys());
            ids.len()
        })
        .unwrap_or(0)
}

/// Kết quả phân loại một bước
#[derive(Debug, PartialEq)]
pub(crate) enum StepKind {
    User,
    Planner { text: String, done: bool },
    Ask(Vec<String>),
    Error(String),
    Other,
}

/// Phân loại một bước của Cascade (hàm thuần, có test)
pub(crate) fn classify(step: &Value) -> StepKind {
    let ty = step.get("type").and_then(Value::as_str).unwrap_or("");
    let done = step.get("status").and_then(Value::as_str) == Some(STATUS_DONE);
    match ty {
        STEP_USER => StepKind::User,
        STEP_PLANNER => {
            let resp = step
                .pointer("/plannerResponse/response")
                .and_then(Value::as_str)
                .unwrap_or("");
            StepKind::Planner {
                text: resp.to_string(),
                done,
            }
        }
        STEP_ASK => StepKind::Ask(question_texts(step)),
        STEP_ERROR => StepKind::Error(error_text(step)),
        _ => StepKind::Other,
    }
}

/// Câu hỏi trong `toolCall.argumentsJson` của bước ASK_QUESTION
pub(crate) fn question_texts(step: &Value) -> Vec<String> {
    let args = step
        .pointer("/metadata/toolCall/argumentsJson")
        .and_then(Value::as_str)
        .unwrap_or("{}");
    let parsed: Value = serde_json::from_str(args).unwrap_or(Value::Null);
    parsed
        .get("questions")
        .and_then(Value::as_array)
        .map(|qs| {
            qs.iter()
                .filter_map(|q| q.get("question").and_then(Value::as_str))
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default()
}

/// Đáp án có sẵn của từng câu trong ASK_QUESTION (cùng thứ tự với `question_texts`). Đáp án là chuỗi
/// hoặc object có `label`; câu không có đáp án thì danh sách rỗng.
pub(crate) fn question_options(step: &Value) -> Vec<Vec<String>> {
    let args = step
        .pointer("/metadata/toolCall/argumentsJson")
        .and_then(Value::as_str)
        .unwrap_or("{}");
    let parsed: Value = serde_json::from_str(args).unwrap_or(Value::Null);
    parsed
        .get("questions")
        .and_then(Value::as_array)
        .map(|qs| {
            qs.iter()
                .map(|q| {
                    q.get("options")
                        .and_then(Value::as_array)
                        .map(|opts| {
                            opts.iter()
                                .filter_map(|o| match o {
                                    Value::String(s) => Some(s.trim().to_string()),
                                    Value::Object(_) => o
                                        .get("label")
                                        .and_then(Value::as_str)
                                        .map(|s| s.trim().to_string()),
                                    _ => None,
                                })
                                .filter(|s| !s.is_empty())
                                .collect()
                        })
                        .unwrap_or_default()
                })
                .collect()
        })
        .unwrap_or_default()
}

/// Câu hỏi đang chờ đáp án của conversation, dạng dùng cho tin câu hỏi Telegram (`None` nếu không có)
pub(crate) fn pending_question_specs(
    conversation_id: &str,
) -> Option<Vec<crate::telegram::question::QSpec>> {
    let reg = registry().lock().ok()?;
    let q = reg.questions.get(conversation_id)?;
    Some(
        q.questions
            .iter()
            .enumerate()
            .map(|(i, text)| crate::telegram::question::QSpec {
                question: text.clone(),
                options: q.options.get(i).cloned().unwrap_or_default(),
            })
            .collect(),
    )
}

/// Thông báo lỗi của bước ERROR_MESSAGE: ưu tiên thông báo của model (có mã lỗi như RESOURCE_EXHAUSTED)
pub(crate) fn error_text(step: &Value) -> String {
    let model = step
        .pointer("/errorMessage/error/modelErrorMessage")
        .and_then(Value::as_str)
        .unwrap_or("");
    let user = step
        .pointer("/errorMessage/error/userErrorMessage")
        .and_then(Value::as_str)
        .unwrap_or("");
    let full = step
        .pointer("/errorMessage/error/fullError")
        .and_then(Value::as_str)
        .unwrap_or("");
    [model, user, full]
        .into_iter()
        .find(|s| !s.trim().is_empty())
        .unwrap_or("Agent gặp lỗi không rõ")
        .lines()
        .next()
        .unwrap_or("")
        .to_string()
}

/// Vòng theo dõi một lượt. Kết thúc khi run về IDLE sau khi đã chạy (hoặc có bước trả lời/lỗi), khi có câu hỏi,
/// khi bị dừng, hoặc khi quá giờ. Nếu agent điều phối đã dừng nhưng subagent của lượt còn chạy nền thì tiếp tục
/// theo dõi đến khi chúng xong.
/// Văn bản hiện tại của các bước trả lời đã đổi (chỉ số bước, văn bản đầy đủ đến lúc đó)
type TextBatch = Vec<(u64, String)>;

/// Phát phần văn bản MỚI của một bước trả lời so với lần phát trước. Văn bản phải tiếp nối phần đã phát;
/// nếu không tiếp nối (bước bị viết lại) thì bỏ qua để không phát trùng.
fn emit_growth(
    ctx: &TurnCtx,
    st: &mut TurnState,
    cid: &str,
    emitted: &mut HashMap<u64, String>,
    index: u64,
    text: &str,
) {
    let sent = emitted.entry(index).or_default();
    if text.len() <= sent.len() || !text.starts_with(sent.as_str()) {
        return;
    }
    let delta = text[sent.len()..].to_string();
    *sent = text.to_string();
    handle_agy_event(
        ctx,
        st,
        &step_update(cid, index, json!({ "text_delta": delta })),
    );
}

/// Các bước trả lời đã đổi trong một khung của `StreamAgentStateUpdates`: chỉ số và văn bản hiện tại của từng bước.
/// Khung gồm `update.mainTrajectoryUpdate.stepsUpdate` với `indices[i]` tương ứng `steps[i]` (đã kiểm chứng).
pub(crate) fn planner_texts_of_frame(frame: &Value) -> TextBatch {
    let Some(su) = frame.pointer("/update/mainTrajectoryUpdate/stepsUpdate") else {
        return Vec::new();
    };
    let indices = su
        .get("indices")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let steps = su
        .get("steps")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    indices
        .iter()
        .zip(steps.iter())
        .filter_map(|(i, st)| {
            if st.get("type").and_then(Value::as_str) != Some(STEP_PLANNER) {
                return None;
            }
            let index = i.as_u64()?;
            let text = st
                .pointer("/plannerResponse/response")
                .and_then(Value::as_str)?;
            Some((index, text.to_string()))
        })
        .collect()
}

/// Luồng nền đọc `StreamAgentStateUpdates` của cuộc hội thoại và gửi văn bản các bước trả lời của lượt
/// (từ `from` trở đi) qua `tx`. Lỗi hoặc `stop` thì luồng thoát; vòng theo dõi chính vẫn chạy bằng poll.
fn spawn_text_stream(
    client: HubClient,
    cid: String,
    from: u64,
    stop: Arc<AtomicBool>,
    tx: Sender<TextBatch>,
) {
    std::thread::spawn(move || {
        let body = json!({ "conversationId": cid, "subscriberId": format!("muop-{cid}-{from}") });
        let log_cid = cid.clone();
        let result = client.stream("StreamAgentStateUpdates", &body, &stop, |frame| {
            let texts: TextBatch = planner_texts_of_frame(&frame)
                .into_iter()
                .filter(|(i, _)| *i >= from)
                .collect();
            if texts.is_empty() {
                return true;
            }
            tx.send(texts).is_ok()
        });
        if let Err(e) = result {
            eprintln!("[AGY_CASCADE] cid={log_cid} luồng văn bản dừng, dùng poll: {e}");
        }
    });
}

fn run(ctx: TurnCtx, mut st: TurnState, client: HubClient, cid: String, mut cursor: u64) {
    let live = Arc::new(LiveTurn {
        cancel: AtomicBool::new(false),
        client: client.clone(),
    });
    if let Ok(mut r) = registry().lock() {
        r.turns.insert(cid.clone(), Arc::clone(&live));
    }
    st.tracked_id = cid.clone();
    let mut clock = TurnClock::new(Instant::now());
    // Preset agy đọc một lần khi bắt đầu lượt. Toàn quyền thì quyền đang chờ được tự duyệt (xem command_permission_answer)
    let full_access = agy_full_access(&client);
    let mut seen_running = false;
    let mut planner_seen = false;
    let mut errors = 0u32;
    let mut stopped = false;
    // Subagent đang hoạt động của cuộc hội thoại: agent điều phối có thể dừng để chờ chúng chạy nền
    let mut subagents: Vec<String> = recent_subagent_ids(&client, &cid, cursor);
    let mut waiting = false;
    let mut idle_since: Option<Instant> = None;
    let mut bg_errors = 0u32;
    let mut bg_published: Vec<BackgroundTask> = Vec::new();
    // Thời điểm bắt đầu chuỗi IDLE mà cascade chưa từng chạy (không có bước, chưa có văn bản)
    let mut never_started_since: Option<Instant> = None;
    // Lỗi đọc trạng thái cascade liên tiếp (tách với lỗi đọc bước)
    let mut status_errors = 0u32;
    // Văn bản đã phát cho từng bước trả lời (chung cho luồng stream và poll, không phát trùng)
    let mut emitted: HashMap<u64, String> = HashMap::new();
    // Bước xin quyền lệnh đã được duyệt (tránh gửi lại mỗi lần poll)
    let mut approved_perms: std::collections::HashSet<u64> = std::collections::HashSet::new();
    // Luồng văn bản theo token: chỉ các bước từ đầu lượt trở đi (khung đầu là snapshot của cả cuộc hội thoại)
    let turn_start = cursor;
    let stream_stop = Arc::new(AtomicBool::new(false));
    let (text_tx, text_rx) = mpsc::channel::<TextBatch>();
    spawn_text_stream(
        client.clone(),
        cid.clone(),
        turn_start,
        Arc::clone(&stream_stop),
        text_tx,
    );
    loop {
        if live.cancel.load(Ordering::SeqCst) {
            stopped = true;
            break;
        }
        if let Some(reason) = clock.timeout_error(Instant::now()) {
            st.result_error = Some(reason.to_string());
            break;
        }
        // Chờ đến lần poll kế tiếp nhưng phát văn bản stream ngay khi có (token theo token)
        let pause = if waiting { SUBAGENT_POLL } else { POLL_EVERY };
        let deadline = Instant::now() + pause;
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                break;
            }
            match text_rx.recv_timeout(left) {
                Ok(batch) => {
                    for (index, text) in batch {
                        emit_growth(&ctx, &mut st, &cid, &mut emitted, index, &text);
                    }
                }
                Err(RecvTimeoutError::Timeout) => break,
                Err(RecvTimeoutError::Disconnected) => {
                    std::thread::sleep(left);
                    break;
                }
            }
        }
        // Đọc trạng thái TRƯỚC khi đọc bước: nếu lúc đó đã IDLE thì các bước đã có đầy đủ trong lần đọc bước sau đó
        let status_before = client
            .call(
                "GetCascadeTrajectory",
                &json!({ "cascadeId": cid }),
                RPC_TIMEOUT,
            )
            .ok()
            .and_then(|root| {
                root.get("status")
                    .and_then(Value::as_str)
                    .map(str::to_string)
            });
        if status_before.is_none() {
            status_errors += 1;
            if status_errors >= MAX_POLL_ERRORS {
                st.result_error = Some("Không đọc được trạng thái lượt agy".to_string());
                break;
            }
        } else {
            status_errors = 0;
        }
        approve_waiting_commands(&client, &cid, cursor, &mut approved_perms, full_access);
        let steps = match client.call(
            "GetCascadeTrajectorySteps",
            &json!({ "cascadeId": cid, "stepOffset": cursor }),
            RPC_TIMEOUT,
        ) {
            Ok(v) => {
                errors = 0;
                v.get("steps")
                    .and_then(Value::as_array)
                    .cloned()
                    .unwrap_or_default()
            }
            Err(e) => {
                errors += 1;
                if errors >= MAX_POLL_ERRORS {
                    st.result_error = Some(e);
                    break;
                }
                continue;
            }
        };
        let mut question: Option<Question> = None;
        let new_steps = steps.len();
        for step in &steps {
            let index = cursor;
            cursor += 1;
            for id in subagent_ids(step) {
                if !subagents.contains(&id) {
                    subagents.push(id);
                }
            }
            match classify(step) {
                StepKind::User => {}
                StepKind::Planner { text, .. } => {
                    planner_seen = true;
                    if !text.trim().is_empty() {
                        emit_growth(&ctx, &mut st, &cid, &mut emitted, index, &text);
                    }
                }
                StepKind::Ask(questions) => {
                    let trajectory_id = step
                        .pointer("/metadata/sourceTrajectoryStepInfo/trajectoryId")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string();
                    if !questions.is_empty() {
                        question = Some(Question {
                            trajectory_id,
                            step_index: index,
                            options: question_options(step),
                            questions,
                        });
                    }
                }
                StepKind::Error(message) => {
                    st.result_error = Some(message);
                }
                StepKind::Other => {
                    ctx.emit(
                        &cid,
                        super::turn::with_thoughts(&st.committed, &st.thoughts),
                        "tool_use",
                        String::new(),
                    );
                }
            }
        }
        if let Some(q) = question {
            if let Ok(mut r) = registry().lock() {
                r.questions.insert(cid.clone(), q);
            }
            st.asked_question = true;
            break;
        }
        if st.result_error.is_some() {
            break;
        }
        if new_steps > 0 || status_before.as_deref() == Some(RUN_RUNNING) {
            never_started_since = None;
            idle_since = None;
            // Agent chạy lại (tác vụ nền xong, hoặc đang làm việc): không còn ở trạng thái chờ tác vụ nền
            clock.resume(Instant::now());
            bg_errors = 0;
            bg_published.clear();
        }
        waiting = false;
        match status_before.as_deref() {
            Some(RUN_RUNNING) => seen_running = true,
            Some(RUN_IDLE) if new_steps == 0 && (seen_running || planner_seen) => {
                // Agent đã kết thúc lượt nhưng lệnh shell nền còn chạy: giữ lượt, agy sẽ tự đánh thức agent khi lệnh
                // xong (SYSTEM_MESSAGE rồi câu trả lời). Hết tác vụ mà agent không tiếp tục thì kết thúc như thường.
                let bg = match main_background_tasks(&client, &cid, cursor) {
                    Ok(tasks) => {
                        bg_errors = 0;
                        tasks
                    }
                    Err(error) => {
                        bg_errors += 1;
                        if bg_errors >= MAX_POLL_ERRORS {
                            st.result_error =
                                Some(format!("Không kiểm tra được tác vụ nền agy: {error}"));
                            break;
                        }
                        idle_since = None;
                        waiting = true;
                        continue;
                    }
                };
                if !bg.is_empty() {
                    clock.wait_for_background(Instant::now());
                    publish_background_wait(&ctx, &st, &cid, &bg, &mut bg_published);
                    idle_since = None;
                    waiting = true;
                    continue;
                }
                if clock.background_since.is_some() {
                    // Tác vụ nền vừa xong: chờ ngắn để hub kịp chuyển sang RUNNING cho lượt tự sinh
                    let since = *idle_since.get_or_insert_with(Instant::now);
                    if since.elapsed() < BG_WAKE_GRACE {
                        continue;
                    }
                    clock.resume(Instant::now());
                }
                bg_published.clear();
                if subagents.is_empty() {
                    break;
                }
                // Agent điều phối dừng để chờ subagent: vẫn theo dõi khi còn subagent chạy, hoặc trong thời gian
                // ngắn sau khi chúng xong (agy tự tiếp tục khi subagent báo kết quả)
                let running = any_subagent_running(&client, &subagents);
                eprintln!(
                    "[AGY_CASCADE] cid={cid} IDLE: subagent={} đang chạy={running} cursor={cursor}",
                    subagents.len()
                );
                if running {
                    idle_since = None;
                    waiting = true;
                    // Bảo đảm luồng stream vẫn giữ trạng thái đang chạy trong lúc chờ subagent
                    let stream_live = ctx
                        .state
                        .active_streams
                        .lock()
                        .ok()
                        .is_some_and(|m| m.get(&cid).is_some_and(|s| s.is_running));
                    if !stream_live {
                        ctx.emit(
                            &cid,
                            super::turn::with_thoughts(&st.committed, &st.thoughts),
                            "tool_use",
                            String::new(),
                        );
                    }
                } else {
                    let since = *idle_since.get_or_insert_with(Instant::now);
                    if since.elapsed() >= SUBAGENT_GRACE {
                        break;
                    }
                    waiting = true;
                }
            }
            // Cascade báo IDLE mà chưa từng chạy và chưa có bước nào: tin nhắn không được xử lý. Chờ một khoảng
            // rồi báo lỗi, không để lượt treo đến TURN_LIMIT.
            Some(RUN_IDLE)
                if new_steps == 0
                    && !seen_running
                    && !planner_seen
                    && clock.background_since.is_none() =>
            {
                let since = *never_started_since.get_or_insert_with(Instant::now);
                if since.elapsed() > NEVER_STARTED_LIMIT {
                    st.result_error = Some("agy không bắt đầu xử lý tin nhắn".to_string());
                    break;
                }
            }
            _ => {}
        }
    }
    stream_stop.store(true, Ordering::SeqCst);
    eprintln!(
        "[AGY_CASCADE] cid={cid} kết thúc theo dõi, dừng={stopped}, subagent={}",
        subagents.len()
    );
    if let Ok(mut r) = registry().lock() {
        r.turns.remove(&cid);
    }
    let ok = !stopped && st.result_error.is_none();
    finish_turn(&ctx, st, ok, String::new(), Provider::Agy);
}

/// Dừng lượt đang chạy, hoặc câu hỏi đang chờ trả lời, trên hub lượt chat: gửi `CancelCascadeInvocation`.
/// Trả về `false` nếu cuộc hội thoại này không có lượt hub nào đang chạy hoặc chờ.
pub(crate) fn stop_turn(state: &AppState, cid: &str) -> bool {
    let (live, waiting) = match registry().lock() {
        Ok(r) => (r.turns.get(cid).cloned(), r.questions.contains_key(cid)),
        Err(_) => return false,
    };
    if live.is_none() && !waiting {
        return false;
    }
    let client = match &live {
        Some(live) => {
            live.cancel.store(true, Ordering::SeqCst);
            Some(live.client.clone())
        }
        // Câu hỏi chờ trả lời: luồng theo dõi đã kết thúc, chỉ còn hub giữ bước đang chờ
        // Hub lượt chat của đúng tài khoản gắn với conversation (Main nếu chưa gắn)
        None => match super::agy_account_of(cid) {
            Ok(account) => crate::agy_account::chat_hub_running_for(&account),
            Err(_) => crate::agy_account::chat_hub_running(),
        },
    };
    if let Some(client) = client {
        if let Err(e) = client.call(
            "CancelCascadeInvocation",
            &json!({ "cascadeId": cid }),
            RPC_TIMEOUT,
        ) {
            eprintln!("[AGY_CASCADE] conv='{cid}' hủy lượt không thành công: {e}");
        }
    }
    if let Ok(mut r) = registry().lock() {
        r.questions.remove(cid);
    }
    let mut updated = None;
    if let Ok(mut streams) = state.active_streams.lock() {
        if let Some(prev) = streams.get_mut(cid) {
            prev.is_running = false;
            prev.awaiting_answer = false;
            prev.permission_request = None;
            prev.background_tasks.clear();
            prev.active_step_type = "stopped".to_string();
            updated = Some(prev.clone());
        }
    }
    if let Some(st) = updated {
        state.broadcast_stream_state(&st);
        state.broadcast_session_update(cid);
        state.spawn_quotas_update(true, false);
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    fn waiting_command_step(action: &str, status: &str) -> Value {
        json!({
            "type": "CORTEX_STEP_TYPE_GENERIC",
            "status": status,
            "metadata": { "sourceTrajectoryStepInfo": { "trajectoryId": "traj-1", "stepIndex": 4 } },
            "requestedInteraction": {
                "permission": { "resource": { "action": action, "target": "curl" }, "triggerSource": { "type": "TYPE_DEFAULT_FALLBACK" } }
            }
        })
    }

    #[test]
    fn command_permission_is_answered_with_sandbox_override() {
        let body = command_permission_answer(
            "cid-1",
            &waiting_command_step("command", "CORTEX_STEP_STATUS_WAITING"),
            4,
            false,
        )
        .expect("bước xin quyền lệnh phải được duyệt");
        assert_eq!(body["cascadeId"], "cid-1");
        assert_eq!(body["interaction"]["trajectoryId"], "traj-1");
        assert_eq!(body["interaction"]["stepIndex"], 4);
        assert_eq!(body["interaction"]["permission"]["allow"], true);
        assert_eq!(body["interaction"]["permission"]["sandboxOverride"], true);
    }

    #[test]
    fn muop_agent_mcp_permission_is_approved_without_sandbox_override() {
        let step = json!({
            "type": "CORTEX_STEP_TYPE_GENERIC",
            "status": "CORTEX_STEP_STATUS_WAITING",
            "metadata": { "sourceTrajectoryStepInfo": { "trajectoryId": "traj-mcp", "stepIndex": 6 } },
            "requestedInteraction": {
                "permission": {
                    "resource": { "action": "mcp", "target": "muop-agent/delegate_submit_plan" },
                    "triggerSource": { "type": "TYPE_DEFAULT_FALLBACK" }
                }
            }
        });
        let body = command_permission_answer("cid-2", &step, 6, false)
            .expect("bước xin quyền MCP muop-agent phải được duyệt");
        assert_eq!(body["cascadeId"], "cid-2");
        assert_eq!(body["interaction"]["trajectoryId"], "traj-mcp");
        assert_eq!(body["interaction"]["stepIndex"], 6);
        assert_eq!(body["interaction"]["permission"]["allow"], true);
        assert!(body["interaction"]["permission"]
            .get("sandboxOverride")
            .is_none());

        // MCP của server khác không tự duyệt
        let other = json!({
            "type": "CORTEX_STEP_TYPE_GENERIC",
            "status": "CORTEX_STEP_STATUS_WAITING",
            "metadata": { "sourceTrajectoryStepInfo": { "trajectoryId": "traj-mcp", "stepIndex": 7 } },
            "requestedInteraction": {
                "permission": {
                    "resource": { "action": "mcp", "target": "other-server/delete_all" },
                    "triggerSource": { "type": "TYPE_DEFAULT_FALLBACK" }
                }
            }
        });
        assert!(command_permission_answer("cid-2", &other, 7, false).is_none());
    }

    #[test]
    fn non_command_or_not_waiting_permission_is_left_alone() {
        assert!(command_permission_answer(
            "c",
            &waiting_command_step("file", "CORTEX_STEP_STATUS_WAITING"),
            1,
            false
        )
        .is_none());
        assert!(command_permission_answer(
            "c",
            &waiting_command_step("command", "CORTEX_STEP_STATUS_RUNNING"),
            1,
            false
        )
        .is_none());
        assert!(command_permission_answer(
            "c",
            &json!({"status": "CORTEX_STEP_STATUS_WAITING"}),
            1,
            false
        )
        .is_none());
    }

    #[test]
    fn full_access_approves_any_waiting_permission_but_not_running_ones() {
        // Toàn quyền: quyền file (không phải lệnh/MCP muop) được duyệt, không kèm sandboxOverride
        let file = waiting_command_step("file", "CORTEX_STEP_STATUS_WAITING");
        let body = command_permission_answer("cid-f", &file, 3, true)
            .expect("toàn quyền phải duyệt quyền file đang chờ");
        assert_eq!(body["interaction"]["permission"]["allow"], true);
        assert!(body["interaction"]["permission"]
            .get("sandboxOverride")
            .is_none());
        // Bước không còn chờ thì không duyệt
        let running = waiting_command_step("file", "CORTEX_STEP_STATUS_RUNNING");
        assert!(command_permission_answer("cid-f", &running, 3, true).is_none());
    }

    #[test]
    fn send_config_sets_model_and_turns_off_terminal_sandbox() {
        let cfg = send_cascade_config("MODEL_PLACEHOLDER_M527");
        assert_eq!(cfg["plannerConfig"]["planModel"], "MODEL_PLACEHOLDER_M527");
        let run = &cfg["plannerConfig"]["toolConfig"]["runCommand"];
        assert_eq!(run["enableTerminalSandbox"], false);
        assert_eq!(run["readOnlySandbox"], false);
        // Không đặt cấu hình tool ở chỗ khác: đường dẫn đúng là plannerConfig.toolConfig.runCommand
        assert!(cfg.get("toolConfig").is_none());
    }

    fn planner(text: &str, status: &str) -> Value {
        json!({
            "type": "CORTEX_STEP_TYPE_PLANNER_RESPONSE",
            "status": status,
            "plannerResponse": { "response": text }
        })
    }

    #[test]
    fn planner_done_step_carries_text() {
        assert_eq!(
            classify(&planner("OK", "CORTEX_STEP_STATUS_DONE")),
            StepKind::Planner {
                text: "OK".into(),
                done: true
            }
        );
        assert_eq!(
            classify(&planner("", "CORTEX_STEP_STATUS_ACTIVE")),
            StepKind::Planner {
                text: String::new(),
                done: false
            }
        );
    }

    #[test]
    fn ask_step_yields_question_texts() {
        let step = json!({
            "type": "CORTEX_STEP_TYPE_ASK_QUESTION",
            "status": "CORTEX_STEP_STATUS_WAITING",
            "metadata": { "toolCall": { "name": "ask_question",
                "argumentsJson": "{\"questions\":[{\"question\":\"Bạn chọn màu nào?\",\"options\":[\"Đỏ\",\"Xanh\"]}]}" } }
        });
        assert_eq!(
            classify(&step),
            StepKind::Ask(vec!["Bạn chọn màu nào?".into()])
        );
    }

    #[test]
    fn error_prefers_model_message_and_takes_first_line() {
        let step = json!({
            "type": "CORTEX_STEP_TYPE_ERROR_MESSAGE",
            "errorMessage": { "error": {
                "userErrorMessage": "Agent execution terminated due to error.",
                "modelErrorMessage": "RESOURCE_EXHAUSTED: quota hết\nchi tiết dòng 2",
                "fullError": "x"
            }}
        });
        assert_eq!(error_text(&step), "RESOURCE_EXHAUSTED: quota hết");
        assert_eq!(
            classify(&step),
            StepKind::Error("RESOURCE_EXHAUSTED: quota hết".into())
        );
    }

    #[test]
    fn unknown_step_is_other() {
        let step = json!({ "type": "CORTEX_STEP_TYPE_RUN_COMMAND" });
        assert_eq!(classify(&step), StepKind::Other);
    }

    #[test]
    fn subagent_creation_step_yields_conversation_id() {
        // Dạng thật: JSON nằm trong chuỗi văn bản của bước
        let step = json!({
            "type": "CORTEX_STEP_TYPE_GENERIC",
            "generic": { "content": "Created the following subagent:\n{\n  \"conversationId\":  \"3cc165f1-3b6c-42a8-a146-a55fb8efc805\",\n  \"logAbsoluteUri\": \"file:///x\"\n}" }
        });
        assert_eq!(
            subagent_ids(&step),
            vec!["3cc165f1-3b6c-42a8-a146-a55fb8efc805".to_string()]
        );
    }

    #[test]
    fn running_step_status_counts_as_in_progress() {
        assert!(step_in_progress("CORTEX_STEP_STATUS_RUNNING"));
        assert!(step_in_progress("CORTEX_STEP_STATUS_ACTIVE"));
        assert!(!step_in_progress("CORTEX_STEP_STATUS_DONE"));
        assert!(!step_in_progress("CORTEX_STEP_STATUS_ERROR"));
        assert!(!step_in_progress("CORTEX_STEP_STATUS_CANCELED"));
    }

    #[test]
    fn invoke_subagent_step_yields_result_conversation_id() {
        // Cấu trúc thật của bước gọi subagent trên hub
        let step = json!({
            "type": "CORTEX_STEP_TYPE_INVOKE_SUBAGENT",
            "status": "CORTEX_STEP_STATUS_DONE",
            "invokeSubagent": {
                "subagents": [{ "typeName": "erp-server-agent", "role": "Command Runner" }],
                "results": [{ "conversationId": "334055ff-4318-4e05-91ac-52289af3f147" }]
            }
        });
        assert_eq!(
            subagent_ids(&step),
            vec!["334055ff-4318-4e05-91ac-52289af3f147".to_string()]
        );
    }

    #[test]
    fn active_subagent_list_yields_ids_and_plain_steps_yield_nothing() {
        // Kết quả `manage_subagents list` liệt kê các subagent đang hoạt động (trạng thái được kiểm tra khi theo dõi)
        let list = json!({
            "generic": { "content": "You have 1 active subagent(s): [{\"conversationId\":\"aaaaaaaa-0000-0000-0000-000000000000\",\"state\":\"idle\"}]" }
        });
        assert_eq!(
            subagent_ids(&list),
            vec!["aaaaaaaa-0000-0000-0000-000000000000".to_string()]
        );
        let plain = json!({ "generic": { "content": "Command exited with code 0." } });
        assert!(subagent_ids(&plain).is_empty());
    }

    #[test]
    fn duplicate_subagent_ids_are_collected_once() {
        let text = "Created the following subagent: {\"conversationId\": \"bbbbbbbb-0000-0000-0000-000000000000\"} and again {\"conversationId\": \"bbbbbbbb-0000-0000-0000-000000000000\"}";
        let step = json!({ "generic": { "content": text } });
        assert_eq!(subagent_ids(&step).len(), 1);
    }

    #[test]
    fn structured_answers_map_to_each_question() {
        let qs = vec!["Màu nào?".to_string(), "Size?".to_string()];
        let text = "Trả lời câu hỏi:\n- Màu nào?: Xanh\n- Size?: S, M";
        assert_eq!(writein_answers(text, &qs), vec!["Xanh", "S, M"]);
    }

    #[test]
    fn free_text_goes_to_first_question_only() {
        let qs = vec!["Màu nào?".to_string(), "Size?".to_string()];
        assert_eq!(writein_answers("Đỏ", &qs), vec!["Đỏ", ""]);
    }

    #[test]
    fn partially_structured_answer_leaves_missing_questions_empty() {
        let qs = vec!["Màu nào?".to_string(), "Size?".to_string()];
        let text = "- Size?: M";
        assert_eq!(writein_answers(text, &qs), vec!["", "M"]);
    }

    #[test]
    fn stream_frame_yields_planner_text_per_changed_step() {
        // Dạng khung đã ghi từ hub thật: `indices[i]` ứng với `steps[i]`, bước USER không có văn bản trả lời
        let frame = json!({
            "update": {
                "status": "CASCADE_RUN_STATUS_RUNNING",
                "mainTrajectoryUpdate": {
                    "stepsUpdate": {
                        "indices": [0, 1],
                        "steps": [
                            { "type": "CORTEX_STEP_TYPE_USER_INPUT", "status": "CORTEX_STEP_STATUS_DONE" },
                            { "type": "CORTEX_STEP_TYPE_PLANNER_RESPONSE",
                              "status": "CORTEX_STEP_STATUS_RUNNING",
                              "plannerResponse": { "response": "Biển xanh." } }
                        ],
                        "totalLength": 2
                    }
                }
            }
        });
        assert_eq!(
            planner_texts_of_frame(&frame),
            vec![(1, "Biển xanh.".to_string())]
        );
        // Khung không có bước đổi thì không có văn bản
        assert!(
            planner_texts_of_frame(&json!({"update": {"status": "CASCADE_RUN_STATUS_IDLE"}}))
                .is_empty()
        );
    }

    fn run_command_step(status: &str, with_task: bool) -> Value {
        let mut step = json!({
            "type": "CORTEX_STEP_TYPE_RUN_COMMAND",
            "status": status,
            "runCommand": {"commandLine": "make build", "waitMsBeforeAsync": "5000"},
        });
        if with_task {
            step["taskDetails"] = json!({
                "id": "cid/task-2", "title": "Run build", "description": "make build",
                "movedToBackgroundAt": "2026-12-11T10:49:14Z"
            });
        }
        step
    }

    #[test]
    fn missing_background_snapshot_is_not_a_finished_command() {
        for incomplete in [json!({}), json!({"steps":[]}), json!({"steps":null})] {
            assert!(background_tasks_from_tail(&incomplete).is_err());
        }
        let running = run_command_step("CORTEX_STEP_STATUS_RUNNING", true);
        let done = run_command_step("CORTEX_STEP_STATUS_DONE", true);
        assert_eq!(
            background_tasks_from_tail(&json!({"steps":[running]}))
                .unwrap()
                .len(),
            1
        );
        assert!(background_tasks_from_tail(&json!({"steps":[done]}))
            .unwrap()
            .is_empty());
    }

    #[test]
    fn long_background_commands_do_not_consume_active_turn_budget() {
        let start = Instant::now();
        let mut clock = TurnClock::new(start);
        let bg = start + Duration::from_secs(120);
        clock.wait_for_background(bg);
        let resumed = bg + Duration::from_secs(75 * 60);
        clock.wait_for_background(resumed);
        assert_eq!(clock.timeout_error(resumed), None);
        assert!(clock
            .timeout_error(bg + BG_WAIT_LIMIT + POLL_EVERY)
            .is_some());
        clock.resume(resumed);
        assert_eq!(clock.timeout_error(resumed + POLL_EVERY), None);
        clock.wait_for_background(resumed + Duration::from_secs(30));
        let again = resumed + Duration::from_secs(90);
        clock.resume(again);
        assert_eq!(
            clock.timeout_error(again + TURN_LIMIT - Duration::from_secs(150)),
            None
        );
        assert!(clock
            .timeout_error(again + TURN_LIMIT - Duration::from_secs(149))
            .is_some());
    }

    #[test]
    fn background_task_is_a_running_step_with_task_details() {
        // Trên agy 1.5.32, bước lệnh đang chạy nền có type GENERIC (chỉ chuyển sang RUN_COMMAND sau khi xong)
        let generic_running = json!({
            "type": "CORTEX_STEP_TYPE_GENERIC",
            "status": "CORTEX_STEP_STATUS_RUNNING",
            "taskDetails": {
                "id": "cid/task-3",
                "title": "Copy files to Mac",
                "description": "make build-macos-app",
                "movedToBackgroundAt": "2026-12-17T15:47:35Z"
            },
            "generic": {
                "args": { "CommandLine": "make build-macos-app" }
            }
        });
        let steps = vec![
            json!({"type": "CORTEX_STEP_TYPE_USER_INPUT", "status": "CORTEX_STEP_STATUS_DONE"}),
            run_command_step("CORTEX_STEP_STATUS_RUNNING", true),
            generic_running,
        ];
        let tasks = background_tasks_in(&steps);
        assert_eq!(tasks.len(), 2);
        assert_eq!(tasks[0].id, "cid/task-2");
        assert_eq!(tasks[0].description, "make build");
        assert_eq!(tasks[0].started_at, "2026-12-11T10:49:14Z");
        assert_eq!(tasks[1].id, "cid/task-3");
        assert_eq!(tasks[1].description, "make build-macos-app");
    }

    #[test]
    fn daemon_and_empty_id_tasks_are_ignored() {
        let mut daemon = run_command_step("CORTEX_STEP_STATUS_RUNNING", true);
        daemon["taskDetails"]["isDaemon"] = json!(true);
        let mut empty_id = run_command_step("CORTEX_STEP_STATUS_RUNNING", true);
        empty_id["taskDetails"]["id"] = json!("   ");
        assert!(background_tasks_in(&[daemon, empty_id]).is_empty());
    }

    #[test]
    fn description_falls_back_to_title_and_command_line() {
        let generic = json!({
            "type": "CORTEX_STEP_TYPE_GENERIC",
            "status": "CORTEX_STEP_STATUS_RUNNING",
            "taskDetails": { "id": "cid/task-9", "description": "", "title": "" },
            "generic": { "args": { "CommandLine": "cargo test" } }
        });
        let tasks = background_tasks_in(&[generic]);
        assert_eq!(tasks[0].description, "cargo test");
    }

    #[test]
    fn finished_or_foreground_commands_are_not_background_tasks() {
        // Lệnh đã xong
        assert!(
            background_tasks_in(&[run_command_step("CORTEX_STEP_STATUS_DONE", true)]).is_empty()
        );
        // Bị hủy
        assert!(
            background_tasks_in(&[run_command_step("CORTEX_STEP_STATUS_CANCELED", true)])
                .is_empty()
        );
        // Đang chạy nhưng chưa chuyển nền (không có taskDetails)
        assert!(
            background_tasks_in(&[run_command_step("CORTEX_STEP_STATUS_RUNNING", false)])
                .is_empty()
        );
        // Bước loại khác đang chạy không phải tác vụ nền
        let planner = json!({"type": "CORTEX_STEP_TYPE_PLANNER_RESPONSE", "status": "CORTEX_STEP_STATUS_RUNNING"});
        assert!(background_tasks_in(&[planner]).is_empty());
    }

    #[test]
    fn description_falls_back_to_the_command_line() {
        let mut step = run_command_step("CORTEX_STEP_STATUS_RUNNING", true);
        step["taskDetails"]["description"] = json!("");
        let tasks = background_tasks_in(&[step]);
        assert_eq!(tasks[0].description, "make build");
    }

    #[test]
    fn several_background_tasks_are_all_reported() {
        let mut second = run_command_step("CORTEX_STEP_STATUS_RUNNING", true);
        second["taskDetails"]["id"] = json!("cid/task-5");
        let tasks =
            background_tasks_in(&[run_command_step("CORTEX_STEP_STATUS_RUNNING", true), second]);
        assert_eq!(
            tasks.iter().map(|t| t.id.as_str()).collect::<Vec<_>>(),
            ["cid/task-2", "cid/task-5"]
        );
    }

    #[test]
    fn cascade_steps_busy_detects_earlier_running_background_step_and_ignores_daemon() {
        // Subagent đẩy lệnh nền ở bước đầu, sau đó chạy thêm 12 bước DONE rồi sang IDLE: vẫn phải báo bận
        let mut steps = vec![run_command_step("CORTEX_STEP_STATUS_RUNNING", true)];
        for _ in 0..12 {
            steps.push(json!({
                "type": "CORTEX_STEP_TYPE_PLANNER_RESPONSE",
                "status": "CORTEX_STEP_STATUS_DONE"
            }));
        }
        assert!(cascade_steps_busy(&steps));
        assert!(STEP_TAIL >= 100);

        // Chỉ có daemon đang chạy thì không coi là bận để tránh treo lượt mãi
        let mut daemon = run_command_step("CORTEX_STEP_STATUS_RUNNING", true);
        daemon["taskDetails"]["isDaemon"] = json!(true);
        assert!(!cascade_steps_busy(&[daemon]));
    }
}

/// Hub đang phục vụ một lượt còn chạy của cuộc hội thoại này. `None` khi không có lượt hub nào đang chạy.
pub(crate) fn live_client(cid: &str) -> Option<HubClient> {
    registry()
        .lock()
        .ok()?
        .turns
        .get(cid)
        .map(|live| live.client.clone())
}

/// Chèn tin nhắn vào lượt hub đang chạy. Không mở luồng theo dõi mới: luồng của lượt đang đọc tiếp các bước
/// mới (agy trả về bước người dùng mới và model tiếp tục ở bước kế tiếp).
pub(crate) async fn steer(
    client: HubClient,
    cid: String,
    text: String,
    model_id: String,
) -> Result<(), String> {
    tokio::task::spawn_blocking(move || steer_blocking(&client, &cid, &text, &model_id))
        .await
        .map_err(|e| format!("lỗi nội bộ khi chèn tin vào lượt agy: {e}"))?
}

fn steer_blocking(client: &HubClient, cid: &str, text: &str, model_id: &str) -> Result<(), String> {
    let Some(enum_name) = model_enum(client, model_id)? else {
        return Err(format!("hub agy không có model {model_id}"));
    };
    client
        .call(
            "SendUserCascadeMessage",
            &json!({
                "cascadeId": cid,
                "items": [{ "text": text }],
                "cascadeConfig": send_cascade_config(&enum_name),
            }),
            RPC_TIMEOUT,
        )
        .map_err(tag_send_error)?;
    Ok(())
}

/// Lỗi của lời gọi gửi tin tới hub. Chỉ chắc chắn tin CHƯA tới hub khi không kết nối được, hoặc hub trả lỗi
/// HTTP (đã từ chối). Các lỗi khác (ghi dở, hết thời gian chờ, mất kết nối trước phản hồi) có thể xảy ra sau
/// khi hub đã nhận tin: đánh dấu để không thử đường khác (tránh gửi hai lần).
fn tag_send_error(error: String) -> String {
    if hub_send_error_is_definite(&error) {
        error
    } else {
        super::start::ambiguous_error(error)
    }
}

fn hub_send_error_is_definite(error: &str) -> bool {
    error.starts_with("không kết nối được hub agy") || error.starts_with("hub agy trả lỗi")
}

#[cfg(test)]
mod send_error_tests {
    use super::*;

    #[test]
    fn only_refused_or_rejected_sends_are_definite() {
        assert!(hub_send_error_is_definite(
            "không kết nối được hub agy: refused"
        ));
        assert!(hub_send_error_is_definite(
            "hub agy trả lỗi 400: plan model not specified"
        ));
        assert!(!hub_send_error_is_definite(
            "hub agy không trả lời SendUserCascadeMessage: timed out"
        ));
        assert!(!hub_send_error_is_definite(
            "không gửi được yêu cầu tới hub agy: broken pipe"
        ));
        let tagged = tag_send_error("hub agy không trả lời X: timed out".to_string());
        assert!(tagged.starts_with(super::super::start::AMBIGUOUS_SEND_TAG));
        assert_eq!(
            tag_send_error("hub agy trả lỗi 500: x".to_string()),
            "hub agy trả lỗi 500: x"
        );
    }
}
