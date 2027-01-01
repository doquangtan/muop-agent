//! Một luồng SSE cho mỗi lượt, mọi lượt dùng chung tiến trình OpenCode.
use super::*;
use crate::infra::store;
use crate::models::{
    AgentStep, ConversationSession, FileTouchRecord, PermissionRequest, ToolCallInfo,
};
use crate::opencode::{
    client::Client,
    events::{Event, Events},
    process,
};
use attachments::{PreparedFile, PreparedImage};
use std::sync::{LazyLock, Weak};
use tokio::sync::Mutex as AsyncMutex;

type Context = TurnCtx<TurnProvider>;
const MODE: &str = "opencode_permission_mode";

#[derive(Clone)]
struct Active {
    state: AppState,
    client: Client,
    sid: String,
    model: String,
    plan: bool,
    stopping: bool,
    permissions: Vec<Value>,
    forms: Vec<Value>,
    steers: Vec<String>,
}
static ACTIVE: LazyLock<Mutex<HashMap<String, Active>>> = LazyLock::new(Default::default);
type Gate = AsyncMutex<()>;
static GATES: LazyLock<Mutex<HashMap<String, Weak<Gate>>>> = LazyLock::new(Default::default);

// Tuần tự hóa gửi và chốt lượt trong cùng một conversation.
async fn enter(cid: &str) -> tokio::sync::OwnedMutexGuard<()> {
    let gate = {
        let mut gates = GATES.lock().unwrap();
        gates.retain(|_, v| v.strong_count() > 0);
        let slot = gates.entry(cid.into()).or_default();
        slot.upgrade().unwrap_or_else(|| {
            let gate = Arc::new(Gate::new(()));
            *slot = Arc::downgrade(&gate);
            gate
        })
    };
    gate.lock_owned().await
}

fn current(cid: &str) -> Option<Active> {
    ACTIVE.lock().ok()?.get(cid).cloned()
}
pub(crate) fn active(cid: &str) -> bool {
    ACTIVE.lock().is_ok_and(|m| m.contains_key(cid))
}
fn valid_id(id: &str) -> bool {
    !id.is_empty()
        && id
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-'))
}
fn full() -> bool {
    store::get_app_setting(MODE).as_deref() == Some("full")
}

fn rules(full: bool, plan: bool) -> Value {
    let mut rules = vec![
        json!({"action":"*","resource":"*","effect":if full{"allow"}else{"ask"}}),
        json!({"action":"question","resource":"*","effect":"allow"}),
    ];
    if plan {
        for action in ["edit", "opencode_api", "bash"] {
            rules.push(json!({"action":action,"resource":"*","effect":"deny"}));
        }
    }
    Value::Array(rules)
}

pub(crate) async fn permission_mode(mode: Option<&'static str>) -> Value {
    if let Some(mode) = mode {
        if !store::set_app_setting(MODE, mode) {
            return json!({"ok":false,"error":"Không lưu được quyền OpenCode"});
        }
        let ids: Vec<_> = ACTIVE.lock().unwrap().keys().cloned().collect();
        for cid in ids {
            let _guard = enter(&cid).await;
            let Some(a) = current(&cid) else {
                continue;
            };
            if let Err(e) = a
                .client
                .patch(
                    &format!("/api/session/{}", a.sid),
                    &json!({"permissions":rules(full(),a.plan)}),
                )
                .await
            {
                return json!({"ok":false,"error":e});
            }
            if full() {
                for p in a.permissions {
                    if let Some(id) = p["id"].as_str() {
                        let _ = answer_permission(&cid, id, true, "").await;
                    }
                }
            }
        }
    }
    json!({"ok":true,"provider":OPENCODE_SOURCE,"mode":if full(){"full"}else{"ask"},"editable":true,"error":""})
}

fn decision(allow: bool, reason: &str) -> Value {
    if allow {
        json!({"decision":"once"})
    } else {
        json!({"decision":"reject","message":reason})
    }
}
pub(crate) async fn answer_permission(
    cid: &str,
    id: &str,
    allow: bool,
    reason: &str,
) -> Result<(), String> {
    let a = current(cid)
        .filter(|a| valid_id(id) && a.permissions.iter().any(|p| p["id"] == id))
        .ok_or("Yêu cầu quyền OpenCode không còn chờ")?;
    a.client
        .post(
            &format!("/api/session/{}/permission/{id}/reply", a.sid),
            &decision(allow, reason),
        )
        .await?;
    if let Some(active) = ACTIVE.lock().unwrap().get_mut(cid) {
        active.permissions.retain(|p| p["id"] != id);
    }
    surface_state(&a.state, cid);
    Ok(())
}

pub(crate) fn interrupt(cid: &str) -> bool {
    let found = {
        let mut map = ACTIVE.lock().unwrap();
        if let Some(a) = map.get_mut(cid) {
            a.stopping = true;
            true
        } else {
            false
        }
    };
    if !found {
        return false;
    }
    let cid = cid.to_owned();
    tokio::spawn(async move {
        let _guard = enter(&cid).await;
        let Some(a) = current(&cid) else {
            return;
        };
        for p in &a.permissions {
            if let Some(id) = p["id"].as_str().filter(|id| valid_id(id)) {
                let _ = a
                    .client
                    .post(
                        &format!("/api/session/{}/permission/{id}/reply", a.sid),
                        &decision(false, "Người dùng đã dừng lượt."),
                    )
                    .await;
            }
        }
        for f in &a.forms {
            if let Some(id) = f["id"].as_str().filter(|id| valid_id(id)) {
                let _ = a
                    .client
                    .delete(&format!("/api/session/{}/form/{id}", a.sid))
                    .await;
            }
        }
        if let Err(e) = a
            .client
            .post(
                &format!("/api/session/{}/interrupt?resume=false", a.sid),
                &json!({}),
            )
            .await
        {
            tracing::warn!("Không dừng được lượt OpenCode {cid}: {e}");
        }
    });
    true
}

pub(super) async fn cancel_form(cid: &str) -> bool {
    let Some(a) = current(cid) else {
        return false;
    };
    let Some(id) = a
        .forms
        .first()
        .and_then(|f| f["id"].as_str())
        .filter(|id| valid_id(id))
    else {
        return false;
    };
    a.client
        .delete(&format!("/api/session/{}/form/{id}", a.sid))
        .await
        .is_ok()
}

fn label(f: &Value) -> &str {
    f["label"]
        .as_str()
        .or_else(|| f["title"].as_str())
        .or_else(|| f["key"].as_str())
        .unwrap_or_default()
}

fn form_answer(form: &Value, text: &str) -> Result<Value, String> {
    let fields = form["fields"]
        .as_array()
        .ok_or("Biểu mẫu OpenCode không hợp lệ")?;
    let questions = fields
        .iter()
        .map(|f| label(f).to_string())
        .collect::<Vec<_>>();
    let mut out = json!({});
    for (f, (_, s)) in fields.iter().zip(answers_for(text, &questions)) {
        let key = f["key"].as_str().ok_or("Thiếu mã câu hỏi")?;
        let option = |s: &str| {
            f["options"]
                .as_array()
                .and_then(|o| o.iter().find(|v| v["label"] == s))
                .map(|v| v["value"].clone())
                .unwrap_or_else(|| json!(s))
        };
        out[key] = match f["type"].as_str() {
            Some("multiselect") => Value::Array(s.split(',').map(|x| option(x.trim())).collect()),
            Some("number") => json!(s.parse::<f64>().map_err(|_| "Vui lòng nhập số")?),
            Some("integer") => json!(s.parse::<i64>().map_err(|_| "Vui lòng nhập số nguyên")?),
            Some("boolean") => match s.to_lowercase().as_str() {
                "true" | "yes" | "có" => json!(true),
                "false" | "no" | "không" => json!(false),
                _ => return Err("Vui lòng trả lời có hoặc không".into()),
            },
            _ => option(&s),
        };
    }
    Ok(json!({"answer":out}))
}

fn surface_state(state: &AppState, cid: &str) {
    let Some(a) = current(cid) else {
        return;
    };
    let request = a.permissions.first().map(|p| PermissionRequest {
        request_id: p["id"].as_str().unwrap_or_default().into(),
        tool_name: p["action"].as_str().unwrap_or("OpenCode").into(),
        input: p.clone(),
        created_at: Utc::now().to_rfc3339(),
    });
    let stream = {
        let mut streams = state.active_streams.lock().unwrap();
        let Some(s) = streams.get_mut(cid) else {
            return;
        };
        s.permission_request = request;
        s.awaiting_answer = !a.forms.is_empty();
        s.clone()
    };
    state.broadcast_stream_state(&stream);
}

fn surface(ctx: &Context, cid: &str) {
    surface_state(&ctx.state, cid);
}

pub(crate) async fn answer_plan(
    state: &AppState,
    cid: &str,
    id: &str,
    answer: PlanAnswer,
) -> Result<(), String> {
    let stream = state
        .active_streams
        .lock()
        .ok()
        .and_then(|mut m| {
            let s = m.get_mut(cid)?;
            if s.provider != OPENCODE_SOURCE || s.permission_request.as_ref()?.request_id != id {
                return None;
            }
            let saved = s.clone();
            s.permission_request = None;
            Some(saved)
        })
        .ok_or("Kế hoạch OpenCode không còn chờ")?;
    let prompt = match answer {
        PlanAnswer::Approve => "Triển khai kế hoạch vừa được duyệt.".to_string(),
        PlanAnswer::Stay(text) if !text.trim().is_empty() => {
            format!("/plan Cập nhật kế hoạch theo góp ý: {}", text.trim())
        }
        PlanAnswer::Stay(_) | PlanAnswer::Cancel => {
            state.emit_latest_opencode(cid);
            return Ok(());
        }
    };
    let req=serde_json::from_value(json!({"conversationId":cid,"projectPath":stream.project_path,"model":stream.model,"prompt":prompt})).map_err(|_|"Không tạo được lượt kế hoạch")?;
    let result = start_chat_turn(state.clone(), req).await;
    if result.ok {
        return Ok(());
    }
    if let Some(s) = state
        .active_streams
        .lock()
        .unwrap()
        .get_mut(cid)
        .filter(|s| s.started_at == stream.started_at)
    {
        s.permission_request = stream.permission_request;
    }
    state.emit_latest_opencode(cid);
    Err(result.error)
}

impl AppState {
    fn emit_latest_opencode(&self, cid: &str) {
        let stream = self
            .active_streams
            .lock()
            .ok()
            .and_then(|s| s.get(cid).cloned());
        if let Some(s) = stream {
            self.broadcast_stream_state(&s);
        }
    }
}

pub(super) async fn send(
    ctx: Context,
    images: Vec<PreparedImage>,
    files: Vec<PreparedFile>,
) -> ChatSendResponse {
    let cwd = ctx.cwd.clone();
    let cid = ctx.request.conversation_id.clone();
    let result = launch(ctx, images, files).await;
    let (conversation_id, delivery, error) = match result {
        Ok((cid, delivery)) => (cid, delivery, String::new()),
        Err(e) => (cid, "", e),
    };
    ChatSendResponse {
        ok: error.is_empty(),
        conversation_id,
        project_path: cwd,
        error,
        source: OPENCODE_SOURCE.into(),
        delivery: delivery.into(),
    }
}

fn file_uri(path: &Path, name: &str) -> Result<Value, String> {
    let uri = reqwest::Url::from_file_path(path).map_err(|_| "Đường dẫn đính kèm không hợp lệ")?;
    Ok(json!({"uri":uri.as_str(),"name":name}))
}

fn same_directory(a: &str, b: &str) -> bool {
    let pa = Path::new(a);
    let pb = Path::new(b);
    if pa == pb {
        return true;
    }
    match (std::fs::canonicalize(pa), std::fs::canonicalize(pb)) {
        (Ok(ca), Ok(cb)) => ca == cb,
        _ => false,
    }
}

async fn launch(
    ctx: Context,
    images: Vec<PreparedImage>,
    files: Vec<PreparedFile>,
) -> Result<(String, &'static str), String> {
    let model = opencode_model(&ctx.model)?;
    let (command, text) = strip_plan_command(&ctx.prompt);
    if text.is_empty() {
        return Err("Nhập nội dung kế hoạch sau /plan".into());
    }
    let plan = command || ctx.request.agent_name == "plan";
    let agent = if plan { "plan" } else { "build" };
    let compact = text == "/compact";
    let existing = ctx.request.conversation_id.trim();
    let resume = !crate::delegation::is_placeholder_conv_id(existing);
    // Provider tùy biến chết/treo thì báo ngay, không để OpenCode chờ 5 phút × 4 lần. Bỏ qua khi đã có lượt
    // đang chạy trong phiên (steer, hàng đợi) vì lúc đó không mở yêu cầu mới tới provider.
    if !(resume && current(existing).is_some()) {
        if let Some(provider) = model["providerID"].as_str() {
            crate::opencode::probe::check_provider(provider).await?;
        }
    }
    let client = process::shared().await?;
    let permissions = rules(full(), plan);
    let sid = if resume {
        if !valid_id(existing) || !existing.starts_with("ses_") {
            return Err("Mã phiên OpenCode không hợp lệ".into());
        }
        existing.to_owned()
    } else {
        let mut ready = false;
        for ms in [0, 250, 500, 750, 1000, 1000, 1000, 1000] {
            tokio::time::sleep(Duration::from_millis(ms)).await;
            let models_ok = client
                .list_models()
                .await
                .is_ok_and(|models| !models.is_empty());
            let agents_ok = client
                .get("/api/agent")
                .await
                .is_ok_and(|resp| resp["data"].as_array().is_some_and(|v| !v.is_empty()));
            if models_ok && agents_ok {
                ready = true;
                break;
            }
        }
        if !ready {
            return Err("OpenCode chưa có model hoặc agent".into());
        }
        let reply = client
            .post(
                "/api/session",
                &json!({"location":{"directory":ctx.cwd},"model":model,"agent":agent,"permissions":permissions}),
            )
            .await?;
        reply["data"]["id"]
            .as_str()
            .filter(|s| valid_id(s) && s.starts_with("ses_"))
            .ok_or("OpenCode không trả mã phiên")?
            .to_owned()
    };
    // Như thread Codex, giữ id gốc để có thể mở lại cả phiên do CLI tạo.
    let cid = sid.clone();
    let _guard = enter(&cid).await;
    if ctx.attempt == 0 && resume {
        retry::cancel(&ctx.state, &cid);
    }
    let endpoint = format!("/api/session/{sid}");
    let running = current(&cid);
    if let Some(a) = &running {
        if let Some(form) = a.forms.first() {
            let id = form["id"]
                .as_str()
                .filter(|id| valid_id(id))
                .ok_or("Mã biểu mẫu không hợp lệ")?;
            a.client
                .post(
                    &format!("{endpoint}/form/{id}/reply"),
                    &form_answer(form, text)?,
                )
                .await?;
            return Ok((cid, ""));
        }
        if compact || plan != a.plan || ctx.model != a.model {
            let mut queued = ctx.request;
            queued.conversation_id = cid.clone();
            queue::push_follow_up(&cid, queued);
            return Ok((cid, queue::DELIVERY_FOLLOW_UP));
        }
    }
    let mut attachments = Vec::new();
    for img in &images {
        attachments.push(file_uri(
            &img.path,
            img.path
                .file_name()
                .and_then(|x| x.to_str())
                .unwrap_or("image"),
        )?);
    }
    for f in &files {
        attachments.push(file_uri(&f.path, &f.name)?);
    }
    let (prompt, commit) = crate::delegation::maybe_inject_pm_context(
        &cid,
        &ctx.cwd,
        text,
        ctx.request.pm_mode,
        OPENCODE_SOURCE,
    );
    let body = if compact {
        json!({"delivery":"steer"})
    } else if attachments.is_empty() {
        json!({"text":prompt,"delivery":"steer"})
    } else {
        json!({"text":prompt,"files":attachments,"delivery":"steer"})
    };
    let action = if compact { "compact" } else { "prompt" };
    if let Some(a) = running {
        let response = a
            .client
            .post(&format!("{endpoint}/prompt"), &body)
            .await
            .map_err(ambiguous_error)?;
        if let Some(id) = response["data"]["id"].as_str() {
            if let Some(a) = ACTIVE.lock().unwrap().get_mut(&cid) {
                a.steers.push(id.into());
            }
        }
        if let Some(c) = commit {
            crate::delegation::commit_pm_context(c, &cid);
        }
        return Ok((cid, queue::DELIVERY_STEER));
    }
    if resume {
        let info = client.get(&endpoint).await?;
        let dir = info["data"]["location"]["directory"]
            .as_str()
            .unwrap_or_default();
        if !same_directory(dir, &ctx.cwd) {
            return Err("Thư mục phiên OpenCode khác project đã chọn".into());
        }
        if info["data"]["permissions"] != permissions {
            client
                .patch(&endpoint, &json!({"permissions":permissions}))
                .await?;
        }
        if info["data"]["agent"] != agent {
            client
                .post(&format!("{endpoint}/agent"), &json!({"agent":agent}))
                .await?;
        }
        if info["data"]["model"] != model {
            client
                .post(&format!("{endpoint}/model"), &json!({"model":model}))
                .await?;
        }
    }
    let events = Events::connect(&client).await?;
    client
        .post(&format!("{endpoint}/{action}"), &body)
        .await
        .map_err(ambiguous_error)?;
    if let Some(c) = commit {
        crate::delegation::commit_pm_context(c, &cid);
    }
    let a = Active {
        state: ctx.state.clone(),
        client,
        sid,
        model: ctx.model.clone(),
        plan,
        stopping: false,
        permissions: Vec::new(),
        forms: Vec::new(),
        steers: Vec::new(),
    };
    let mut history = History::new(&ctx, &cid);
    history.user(&ctx.prompt, &images, &files);
    history.save_async().await;
    ctx.register(&cid);
    ACTIVE.lock().unwrap().insert(cid.clone(), a.clone());
    ctx.emit(&cid, String::new(), "thinking", String::new());
    ctx.state.broadcast_session_update(&cid);
    spawn(ctx, a, events, history);
    Ok((cid, ""))
}

// Lưu phần đuôi phục vụ session_view và bàn giao. Khóa fingerprint là
// session id thật của OpenCode, giống id conversation trong giao thức chat.
pub(super) fn session(
    cid: &str,
    streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ConversationSession> {
    if !cid.starts_with("ses_") {
        return None;
    }
    let (sid, raw) = store::transcript_meta_get("opencode-turn", cid)?;
    if sid != cid {
        return None;
    }
    let mut s: ConversationSession = serde_json::from_str(&raw).ok()?;
    if s.status == "running" && !streams.get(cid).is_some_and(|v| v.is_running) && !active(cid) {
        s.status = "interrupted".into();
        s.is_interrupted = true;
    }
    Some(s)
}

struct History(ConversationSession);

impl History {
    fn new(ctx: &Context, cid: &str) -> Self {
        let mut s = session(cid, &HashMap::new()).unwrap_or_else(|| ConversationSession {
            id: cid.into(),
            title: attachments::strip_handoff_context(&ctx.prompt)
                .chars()
                .take(100)
                .collect(),
            project_path: ctx.cwd.clone(),
            project_name: Path::new(&ctx.cwd)
                .file_name()
                .unwrap_or_default()
                .to_string_lossy()
                .into(),
            source: OPENCODE_SOURCE.into(),
            created_at: ctx.started_at.clone(),
            ..Default::default()
        });
        s.selected_model = ctx.model.clone();
        s.context_model = ctx.model.clone();
        s.status = "running".into();
        s.is_interrupted = false;
        s.interrupted_reason = None;
        Self(s)
    }
    fn prepare_save(&mut self) -> Option<(String, String)> {
        let s = &mut self.0;
        s.updated_at = Utc::now().to_rfc3339();
        s.steps.drain(..s.steps.len().saturating_sub(100));
        s.files_touched
            .drain(..s.files_touched.len().saturating_sub(250));
        serde_json::to_string(s).ok().map(|raw| (s.id.clone(), raw))
    }
    async fn save_async(&mut self) {
        let Some((id, raw)) = self.prepare_save() else {
            return;
        };
        let _ = tokio::task::spawn_blocking(move || {
            if !store::transcript_meta_set("opencode-turn", &id, &id, &raw) {
                tracing::warn!("Không lưu được phiên OpenCode {id}");
            }
        })
        .await;
    }
    fn step(&mut self, user: bool) -> &mut AgentStep {
        let idx = self.0.steps.last().map_or(0, |s| s.step_index + 1);
        let spec = self.0.selected_model.trim_start_matches(OPENCODE_PREFIX);
        let (model, effort) = spec.split_once('#').unwrap_or((spec, ""));
        self.0.steps.push(AgentStep {
            step_index: idx,
            step_type: if user {
                "USER_INPUT"
            } else {
                "PLANNER_RESPONSE"
            }
            .into(),
            source: if user { "USER" } else { "MODEL" }.into(),
            status: "DONE".into(),
            created_at: Utc::now().to_rfc3339(),
            agent_name: if user { "user" } else { "Coordinator" }.into(),
            provider: OPENCODE_SOURCE.into(),
            model: model.into(),
            model_effort: effort.into(),
            phase: "completed".into(),
            ..Default::default()
        });
        self.0.steps.last_mut().unwrap()
    }
    fn user(&mut self, prompt: &str, images: &[PreparedImage], files: &[PreparedFile]) {
        let step = self.step(true);
        let (content, hidden) = attachments::split_handoff_context(prompt);
        step.content = content;
        step.hidden_pm_context = hidden;
        step.image_count = images.len();
        step.image_urls = images
            .iter()
            .map(|i| attachments::agy_attachment_url(&i.path.to_string_lossy()))
            .collect();
        step.file_names = files.iter().map(|f| f.name.clone()).collect();
    }
    fn touched(&mut self, path: &str, source: &str) {
        let Some(step) = self.0.steps.last() else {
            return;
        };
        let path = Path::new(&self.0.project_path)
            .join(path)
            .to_string_lossy()
            .into_owned();
        if self
            .0
            .files_touched
            .iter()
            .any(|r| r.path == path && r.step_index == step.step_index)
        {
            return;
        }
        self.0.files_touched.push(FileTouchRecord {
            path,
            action: "modified".into(),
            repo: self.0.project_name.clone(),
            agent_name: "Coordinator".into(),
            step_index: step.step_index,
            timestamp: Utc::now().to_rfc3339(),
            added_lines: 0,
            removed_lines: 0,
            diff_preview: String::new(),
            source: source.into(),
        });
    }
    fn tool(&mut self, name: &str, id: &str, input: &Value, result: &str, success: bool) {
        let path = ["path", "filePath", "file_path"]
            .iter()
            .find_map(|k| input[*k].as_str());
        let step = self.step(false);
        step.tool_calls.push(ToolCallInfo {
            name: name.into(),
            args: serde_json::from_value(input.clone()).unwrap_or_default(),
            summary_label: name.into(),
            target_path: path.map(str::to_owned),
            repo_tag: String::new(),
            tool_use_id: id.into(),
            result_brief: crate::tool_brief::brief_tool_result(result),
            image_urls: Vec::new(),
        });
        if success && matches!(name, "edit" | "write" | "multiedit" | "apply_patch") {
            if let Some(path) = path {
                self.touched(path, "");
            }
        }
    }
}

fn failure(error: &Value) -> String {
    if error["type"].as_str() == Some("provider.transport") {
        // Lỗi đường truyền sau khi OpenCode đã tự thử lại (hết hạn chờ header, bị ngắt giữa chừng).
        return format!(
            "Provider OpenCode không phản hồi hoặc bị ngắt kết nối ({}). \
             Kiểm tra máy chủ hoặc URL của provider trong Cài đặt → opencode.",
            error["message"].as_str().unwrap_or("không rõ lý do")
        );
    }
    let mut msg = format!(
        "OpenCode {}: {}",
        error["type"].as_str().unwrap_or(""),
        error["message"].as_str().unwrap_or("Lượt thất bại")
    );
    if let Some(status) = error["status"].as_u64() {
        msg.push_str(&format!(" (HTTP {status})"));
    }
    if let Some(ms) = error["retryAfterMs"].as_u64() {
        msg.push_str(&format!(" Retry in {} seconds", ms.div_ceil(1000)));
    }
    msg
}

fn is_opencode_rate_limit(error: &Value, msg: &str) -> bool {
    error["status"].as_u64() == Some(429)
        || error["retryAfterMs"].as_u64().is_some()
        || retry::is_rate_limit_error(msg)
}

fn show_tool(ctx: &Context, cid: &str, id: &str, name: &str, input: &Value, output: Option<&str>) {
    let stream = ctx
        .state
        .active_streams
        .lock()
        .ok()
        .and_then(|m| m.get(cid).cloned());
    if let Some(s) = stream {
        let mut v = json!(s);
        v["conversationId"] = json!(thread::root_of(cid));
        v["toolCall"] = json!({"id":id,"name":name,"input":input,"output":output});
        ctx.state.emit_to_conversation(cid, "chat:stream", v);
    }
}

fn spawn(ctx: Context, a: Active, events: Events, history: History) {
    let state = ctx.state.clone();
    let cid = a.sid.clone();
    let task = tokio::spawn(run(ctx, a, events, history));
    tokio::spawn(async move {
        if task.await.is_err() {
            ACTIVE.lock().unwrap().remove(&cid);
            mark_stream_crashed(&state, &cid);
        }
    });
}

async fn reconcile(ctx: &Context, a: &Active, st: &mut TurnState) -> Result<Option<Event>, String> {
    let base = format!("/api/session/{}", a.sid);
    let info = a.client.get(&base).await?;
    let data = &info["data"];
    if data["time"]["busy"].as_i64().unwrap_or(0) > data["time"]["idle"].as_i64().unwrap_or(0) {
        let mut permissions = a.client.get(&format!("{base}/permission")).await?;
        let mut forms = a.client.get(&format!("{base}/form")).await?;
        if let Some(active) = ACTIVE.lock().unwrap().get_mut(&a.sid) {
            if let Value::Array(items) = permissions["data"].take() {
                active.permissions = items;
            }
            if let Value::Array(items) = forms["data"].take() {
                active.forms = items;
            }
        }
        surface(ctx, &a.sid);
        return Ok(None);
    }
    let messages = a
        .client
        .get(&format!("{base}/message?limit=100&order=desc"))
        .await?;
    let Some(rows) = messages["data"].as_array() else {
        return Ok(None);
    };
    let Some(last) = rows.first().filter(|m| m["type"] == "idle") else {
        return Ok(None);
    };
    let started = chrono::DateTime::parse_from_rfc3339(&ctx.started_at)
        .map(|d| d.timestamp_millis())
        .unwrap_or(0);
    if last["time"]["created"].as_i64().unwrap_or_default() < started {
        return Ok(None);
    }
    let mut parts = Vec::new();
    for m in rows.iter().skip(1).take_while(|m| m["type"] != "idle") {
        if m["type"] == "assistant" {
            for p in m["content"].as_array().into_iter().flatten().rev() {
                if p["type"] == "text" {
                    if let Some(t) = p["text"].as_str() {
                        parts.push(t);
                    }
                }
            }
        }
    }
    if !parts.is_empty() {
        parts.reverse();
        st.committed = parts.join("\n\n");
    }
    Ok(match last["outcome"].as_str() {
        Some("succeeded") => Some(Event::Done),
        Some("interrupted") => Some(Event::Interrupted),
        Some("failed") => Some(Event::Failed(last["error"].clone())),
        _ => None,
    })
}

const RECONCILE_SILENCE: Duration = Duration::from_secs(30);

async fn run(ctx: Context, a: Active, mut events: Events, mut history: History) {
    let cid = a.sid.as_str();
    let mut st = claude_session::fresh_state(cid.to_string(), None);
    let mut tools: HashMap<String, (String, Value)> = HashMap::new();
    let mut bash = false;
    let mut separator = false;
    let mut interrupted = false;
    let mut reconnect = false;
    loop {
        let ev = if reconnect {
            reconnect = false;
            match reconcile(&ctx, &a, &mut st).await {
                Ok(Some(e)) => e,
                Ok(None) => continue,
                Err(e) => {
                    st.result_error = Some(e);
                    break;
                }
            }
        } else {
            match tokio::time::timeout(RECONCILE_SILENCE, events.next(cid)).await {
                Ok(Some(e)) => e,
                Ok(None) => match Events::connect(&a.client).await {
                    Ok(next) => {
                        events = next;
                        reconnect = true;
                        continue;
                    }
                    Err(e) => {
                        st.result_error = Some(e);
                        break;
                    }
                },
                Err(_) => match reconcile(&ctx, &a, &mut st).await {
                    Ok(Some(e)) => e,
                    Ok(None) | Err(_) => continue,
                },
            }
        };
        let step = match ev {
            Event::Text(t) => {
                if separator && !st.committed.is_empty() {
                    st.committed.push_str("\n\n");
                }
                separator = false;
                st.committed.push_str(&t);
                "agent_response"
            }
            Event::Thinking(t) => {
                st.thinking_text.push_str(&t);
                "thinking"
            }
            Event::Status(s) => s,
            Event::ToolName(id, name) => {
                tools.insert(id, (name, Value::Null));
                continue;
            }
            Event::ToolCall(d) => {
                let id = d["id"].as_str().unwrap_or_default();
                let fallback = d["name"].as_str().unwrap_or("tool");
                let (name, input) = tools
                    .entry(id.into())
                    .or_insert_with(|| (fallback.into(), Value::Null));
                *input = d["input"].clone();
                bash |= matches!(name.as_str(), "bash" | "shell");
                ctx.emit(
                    cid,
                    st.committed.clone(),
                    "tool_call",
                    st.thinking_text.clone(),
                );
                show_tool(&ctx, cid, id, name, input, None);
                continue;
            }
            Event::ToolResult(d, ok) => {
                let id = d["id"].as_str().unwrap_or_default();
                if let Some((name, input)) = tools.remove(id) {
                    let output = if ok {
                        d["content"]
                            .as_array()
                            .into_iter()
                            .flatten()
                            .filter_map(|p| p["text"].as_str())
                            .collect::<Vec<_>>()
                            .join("\n")
                    } else {
                        failure(&d["error"])
                    };
                    history.tool(&name, id, &input, &output, ok);
                    ctx.emit(
                        cid,
                        st.committed.clone(),
                        "tool_result",
                        st.thinking_text.clone(),
                    );
                    show_tool(&ctx, cid, id, &name, &input, Some(&output));
                }
                continue;
            }
            Event::Step(d) => {
                for path in d["files"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(Value::as_str)
                {
                    history.touched(path, if bash { "bash" } else { "" });
                }
                bash = false;
                let t = &d["tokens"];
                let input = t["input"].as_u64().unwrap_or_default();
                let cache = t["cache"]["read"].as_u64().unwrap_or_default();
                history.0.context_tokens =
                    input + cache + t["cache"]["write"].as_u64().unwrap_or_default();
                history.0.total_input_tokens += input;
                history.0.total_cache_tokens += cache;
                history.0.total_output_tokens += t["output"].as_u64().unwrap_or_default();
                separator = true;
                continue;
            }
            Event::Permission(p) => {
                let Some(id) = p["id"].as_str().filter(|s| valid_id(s)) else {
                    continue;
                };
                if let Some(active) = ACTIVE.lock().unwrap().get_mut(cid) {
                    if !active.permissions.iter().any(|x| x["id"] == id) {
                        active.permissions.push(p.clone());
                    }
                }
                if !full() || answer_permission(cid, id, true, "").await.is_err() {
                    surface(&ctx, cid);
                }
                continue;
            }
            Event::Form(f) => {
                let id = f["id"].as_str().unwrap_or_default();
                let added = if let Some(active) = ACTIVE.lock().unwrap().get_mut(cid) {
                    if !id.is_empty() && active.forms.iter().any(|x| x["id"] == id) {
                        false
                    } else {
                        active.forms.push(f.clone());
                        true
                    }
                } else {
                    false
                };
                if added {
                    st.committed.push_str(&format!("\n\n❓ {}", label(&f)));
                    for field in f["fields"].as_array().into_iter().flatten() {
                        st.committed.push_str(&format!("\n{}", label(field)));
                        for opt in field["options"].as_array().into_iter().flatten() {
                            st.committed.push_str(&format!("\n- {}", label(opt)));
                        }
                    }
                }
                ctx.emit(
                    cid,
                    st.committed.clone(),
                    "agent_response",
                    st.thinking_text.clone(),
                );
                surface(&ctx, cid);
                continue;
            }
            Event::Replied(id) => {
                if let Some(active) = ACTIVE.lock().unwrap().get_mut(cid) {
                    active.forms.retain(|p| p["id"] != id);
                    active.permissions.retain(|p| p["id"] != id);
                }
                surface(&ctx, cid);
                continue;
            }
            Event::Done => {
                let _gate = enter(cid).await;
                if current(cid).is_some_and(|a| !a.steers.is_empty()) {
                    if let Ok(info) = a.client.get(&format!("/api/session/{cid}")).await {
                        let time = &info["data"]["time"];
                        if time["busy"].as_i64().unwrap_or(0) > time["idle"].as_i64().unwrap_or(0) {
                            continue;
                        }
                    }
                }
                if ctx.prompt.trim() == "/compact" && st.committed.is_empty() {
                    st.committed = "Đã nén ngữ cảnh.".into();
                }
                break;
            }
            Event::Interrupted => {
                interrupted = true;
                break;
            }
            Event::Failed(e) => {
                if current(cid).is_some_and(|a| a.stopping) {
                    interrupted = true;
                    break;
                }
                let msg = failure(&e);
                st.rate_limited |= is_opencode_rate_limit(&e, &msg);
                st.result_error = Some(msg);
                break;
            }
        };
        ctx.emit(cid, st.committed.clone(), step, st.thinking_text.clone());
    }
    let _guard = enter(cid).await;
    let usage = a
        .client
        .get(&format!("/api/experimental/session/{cid}/context/usage"))
        .await
        .unwrap_or_default();
    let window = &usage["data"]["window"];
    let limit = window["limit"].as_u64().unwrap_or_default();
    history.0.context_tokens = window["measured"]
        .as_u64()
        .unwrap_or(history.0.context_tokens);
    let saved_ctx = store::StoredConversationContext {
        context_tokens: history.0.context_tokens,
        max_context_tokens: limit,
        model_id: ctx.model.clone(),
        conversation_updated_at: Utc::now().to_rfc3339(),
        source: "opencode-api".into(),
    };
    let cid_for_db = cid.to_owned();
    let model_for_db = ctx.model.clone();
    let _ = tokio::task::spawn_blocking(move || {
        store::save_conversation_context(&cid_for_db, &saved_ctx);
        if limit > 0 {
            store::upsert_context_limit(&model_for_db, limit, "opencode-api");
        }
    })
    .await;
    ACTIVE.lock().unwrap().remove(cid);
    if interrupted {
        if let Some(stream) = ctx.state.active_streams.lock().unwrap().get_mut(cid) {
            stream.active_step_type = "stopped".into();
            stream.is_running = false;
        }
    }
    let ok = !interrupted && st.result_error.is_none();
    history.0.is_interrupted = !ok;
    history.0.interrupted_reason = st.result_error.clone();
    history.0.status = if ok { "completed" } else { "interrupted" }.into();
    let step = history.step(false);
    step.content = st.committed.clone();
    step.thinking = st.thinking_text.clone();
    history.save_async().await;
    let plan = (ok && a.plan && !st.committed.is_empty()).then(|| PermissionRequest {
        request_id: format!("oc-plan-{}", uuid::Uuid::new_v4()),
        tool_name: "ExitPlanMode".into(),
        input: json!({"plan":st.committed}),
        created_at: Utc::now().to_rfc3339(),
    });
    finish_turn(&ctx, st, ok, String::new(), ctx.provider);
    if let Some(plan) = plan {
        set_stream_permission(&ctx.state, cid, Some(plan));
        ctx.state.emit_latest_opencode(cid);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn opencode_permission_mapping() {
        assert_eq!(rules(false, false)[0]["effect"], "ask");
        assert_eq!(rules(false, false)[1]["action"], "question");
        assert_eq!(rules(false, false)[1]["effect"], "allow");
        assert_eq!(rules(true, false)[0]["effect"], "allow");
        assert_eq!(rules(true, true)[2]["effect"], "deny");
        assert_eq!(rules(false, true).as_array().unwrap().len(), 5);
        assert_eq!(decision(true, ""), json!({"decision":"once"}));
        assert_eq!(
            decision(false, "lý do"),
            json!({"decision":"reject","message":"lý do"})
        );
    }
    #[test]
    fn opencode_form_answers() {
        let f = json!({"fields":[
            {"type":"multiselect","key":"q","label":"Chọn","options":[{"label":"Một","value":"1"}]},
            {"type":"integer","key":"n","label":"Số"},
            {"type":"boolean","key":"ok","label":"Đồng ý"}
        ]});
        assert_eq!(
            form_answer(&f, "- Chọn: Một\n- Số: 42\n- Đồng ý: có").unwrap(),
            json!({"answer":{"q":["1"],"n":42,"ok":true}})
        );
        let bad = json!({"fields":[{"type":"integer","key":"n"}]});
        assert!(form_answer(&bad, "abc").is_err());
    }
    #[test]
    fn opencode_rate_limit_errors_detected() {
        let err_429 = json!({"type":"provider.rate-limit","message":"Slow down","status":429,"retryAfterMs":15000});
        let msg = failure(&err_429);
        assert!(msg.contains("HTTP 429"));
        assert!(msg.contains("Retry in 15 seconds"));
        assert!(is_opencode_rate_limit(&err_429, &msg));
        assert!(retry::is_rate_limit_error(&msg));

        let transport = failure(
            &json!({"type":"provider.transport","message":"Timed out waiting for response headers"}),
        );
        assert!(
            transport.starts_with("Provider OpenCode không phản hồi"),
            "{transport}"
        );
        assert!(transport.contains("Timed out waiting"), "{transport}");
        let err_retry_only =
            json!({"type":"provider.busy","message":"Try later","retryAfterMs":5000});
        let msg2 = failure(&err_retry_only);
        assert!(is_opencode_rate_limit(&err_retry_only, &msg2));

        let err_no_route = json!({"type":"provider.no-route","message":"Model unavailable: x/y"});
        let msg3 = failure(&err_no_route);
        assert!(!is_opencode_rate_limit(&err_no_route, &msg3));
    }
    #[test]
    fn opencode_same_directory_normalizes_trailing_slash() {
        assert!(same_directory("/tmp/a", "/tmp/a/"));
        assert!(!same_directory("/tmp/a", "/tmp/b"));
    }
}
