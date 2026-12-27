//! Lượt agy chạy qua ACP (`agy acp`) thay cho `agy -p`.
//!
//! Lý do: ở chế độ in (`-p`) và stream-json, công cụ `ask_question` bị tự trả lời "bỏ qua" ngay
//! (`skipped=true`, log `Auto-answering ask_question`), model đi tiếp với giả định của chính nó.
//! Qua ACP, câu hỏi giữ ở trạng thái chờ: lượt kết thúc (`end_turn`) với tool call `ask_question`
//! ở trạng thái `pending`, và tin nhắn kế tiếp của cùng conversation được model nhận làm câu trả lời.
//! Đã kiểm chứng: trả lời từ một tiến trình `agy acp` mới bằng `session/load` vẫn được model dùng.
//!
//! Adapter này dịch các `session/update` thành đúng các sự kiện stream-json mà `handle_agy_event`
//! đang xử lý, nên phần còn lại của lượt (kết thúc, lỗi, tự gửi lại, quota) không đổi.

use super::*;
use std::sync::Mutex as StdMutex;
use tokio::io::{AsyncWriteExt, Lines};
use tokio::process::{ChildStdin, ChildStdout};
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender};

/// Thời gian chờ mỗi bước bắt tay (khởi tạo, mở phiên, đổi model). Lượt chat (`session/prompt`) không giới hạn.
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(60);

/// Tên tool câu hỏi của agy: lượt có tool này được coi là đã hỏi, không phải "không có câu trả lời"
pub(crate) const ASK_QUESTION_TOOL: &str = "ask_question";

/// Dòng lệnh `agy acp` cho một lượt. `--agent` chỉ khi là agent khác mặc định.
pub(super) fn agy_acp_args(agent: &str, skip_permissions: bool) -> Vec<String> {
    let mut args = vec!["acp".to_string(), AGY_APP_DATA_ARG.to_string()];
    // Toàn quyền: agy tự duyệt mọi tool. Chế độ hỏi: để agy gửi session/request_permission cho người dùng
    if skip_permissions {
        args.push("--dangerously-skip-permissions".to_string());
    }
    if !agent.is_empty() && agent != "Coordinator" && agent != "default" {
        args.push("--agent".to_string());
        args.push(agent.to_string());
    }
    args
}

/// Một lượt agy: phiên cũ (`conversation_id`) hoặc phiên mới, model và nội dung đã ghép ảnh/ghi chú project.
pub(super) struct AcpTurn {
    pub cwd: String,
    pub conversation_id: Option<String>,
    pub model: String,
    pub prompt: String,
}

/// Sự kiện stream-json `step_update` cho một đoạn văn bản hoặc suy nghĩ của bước `step`
pub(super) fn step_update(cid: &str, step: u64, extra: Value) -> Value {
    let mut su = json!({
        "conversation_id": cid,
        "step_index": step,
        "state": "ACTIVE",
        "step_type": "agent_response",
    });
    if let (Some(obj), Some(extra)) = (su.as_object_mut(), extra.as_object()) {
        for (k, v) in extra {
            obj.insert(k.clone(), v.clone());
        }
    }
    json!({ "event": "step_update", "step_update": su })
}

/// Dịch một `session/update` thành sự kiện stream-json. Trả về (sự kiện, có phải bước tool mới không).
/// Suy nghĩ (`agent_thought_chunk`) không đưa vào stream: người dùng không đọc được và không thuộc lượt trả lời.
/// Bước tool mới làm tăng chỉ số bước văn bản để đoạn nói sau tool không dính vào đoạn trước.
pub(super) fn update_to_events(update: &Value, cid: &str, step: u64) -> (Vec<Value>, bool) {
    let kind = update
        .get("sessionUpdate")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let text = update
        .get("content")
        .and_then(|c| c.get("text"))
        .and_then(|v| v.as_str())
        .unwrap_or("");
    match kind {
        "agent_message_chunk" if !text.is_empty() => (
            vec![step_update(cid, step, json!({ "text_delta": text }))],
            false,
        ),
        "tool_call" => (Vec::new(), true),
        _ => (Vec::new(), false),
    }
}

/// Quyết định cho một yêu cầu quyền của agy: (id JSON-RPC của yêu cầu, optionId được chọn hoặc `None` = hủy)
type PermDecision = (Value, Option<String>);

/// Yêu cầu quyền agy đang chờ người dùng
struct AcpPending {
    rpc_id: Value,
    /// (optionId, kind) do agy đưa ra, ví dụ (`allow`, `allow_once`)
    options: Vec<(String, String)>,
    tx: UnboundedSender<PermDecision>,
}

/// Yêu cầu quyền đang chờ theo phiên (conversation id): (request_id hiển thị, yêu cầu)
fn acp_pending() -> &'static StdMutex<HashMap<String, (String, AcpPending)>> {
    static PENDING: std::sync::OnceLock<StdMutex<HashMap<String, (String, AcpPending)>>> =
        std::sync::OnceLock::new();
    PENDING.get_or_init(|| StdMutex::new(HashMap::new()))
}

/// Trả lời một yêu cầu quyền của agy (ACP). Trả `None` nếu không phải yêu cầu của agy (để người gọi thử đường khác).
pub(crate) fn answer_acp_permission(
    state: &AppState,
    cid: &str,
    request_id: &str,
    allow: bool,
    _message: &str,
) -> Option<Result<(), String>> {
    let entry = {
        let mut map = acp_pending().lock().ok()?;
        match map.get(cid) {
            Some((rid, _)) if rid == request_id => map.remove(cid),
            _ => None,
        }
    }?;
    let (_, pending) = entry;
    // Chọn option: cho phép → kind bắt đầu bằng allow; từ chối → reject; không có thì hủy
    let option = if allow {
        pending
            .options
            .iter()
            .find(|(_, k)| k.starts_with("allow"))
            .or_else(|| pending.options.first())
            .map(|(id, _)| id.clone())
    } else {
        pending
            .options
            .iter()
            .find(|(_, k)| k.starts_with("reject"))
            .map(|(id, _)| id.clone())
    };
    crate::chat::set_acp_stream_permission(state, cid, None);
    Some(
        pending
            .tx
            .send((pending.rpc_id, option))
            .map_err(|_| "Lượt agy đã kết thúc, không còn chờ quyết định".to_string()),
    )
}

/// Kết nối JSON-RPC tới một tiến trình `agy acp` (một yêu cầu tại một thời điểm)
struct AcpConn<'a> {
    stdin: &'a mut ChildStdin,
    lines: &'a mut Lines<tokio::io::BufReader<ChildStdout>>,
    /// Quyết định quyền từ người dùng (qua REST), được ghi vào stdin trong vòng đọc
    perm_tx: UnboundedSender<PermDecision>,
    perm_rx: UnboundedReceiver<PermDecision>,
    next_id: u64,
    /// Mã phiên (= conversation id), dùng cho sự kiện `step_update`
    cid: String,
    /// Chỉ số bước văn bản hiện tại (tăng mỗi khi agent gọi tool)
    step: u64,
    /// Chỉ nhận `session/update` khi lượt đã gửi `session/prompt`. Trước đó `session/load`
    /// phát lại lịch sử của các lượt trước, không được coi là nội dung của lượt này.
    accepting: bool,
}

/// Im lặng quá khoảng này (không có thông báo nào từ agy, và không đang chờ duyệt quyền) thì coi lượt bị treo
const ACP_IDLE_LIMIT: Duration = Duration::from_secs(30 * 60);
/// Chỉ đường ACP (agy dự phòng): hết thời gian chờ người dùng cho phép tool thì từ chối để lượt không treo mãi.
const ACP_PERMISSION_WAIT: Duration = Duration::from_secs(10 * 60);

/// Sự kiện chờ trong một lượt ACP: quyết định quyền từ người dùng, hoặc một dòng từ agy
enum AcpEvent {
    Decision(PermDecision),
    Line(std::io::Result<Option<String>>),
}

impl AcpConn<'_> {
    /// Lượt này đang có yêu cầu quyền chờ người duyệt (khi đó im lặng là bình thường)
    fn has_pending_permission(&self) -> bool {
        acp_pending()
            .lock()
            .map(|m| m.values().any(|(c, _)| *c == self.cid))
            .unwrap_or(false)
    }

    /// Ghi phản hồi cho một yêu cầu quyền: optionId đã chọn, hoặc hủy khi `None`
    async fn write_decision(
        &mut self,
        rpc_id: Value,
        option: Option<String>,
    ) -> Result<(), String> {
        let result = match option {
            Some(id) => json!({ "outcome": { "outcome": "selected", "optionId": id } }),
            None => json!({ "outcome": { "outcome": "cancelled" } }),
        };
        let mut line = json!({ "jsonrpc": "2.0", "id": rpc_id, "result": result }).to_string();
        line.push('\n');
        self.stdin
            .write_all(line.as_bytes())
            .await
            .map_err(|e| format!("Không gửi được quyết định tới agy: {e}"))?;
        self.stdin
            .flush()
            .await
            .map_err(|e| format!("Không gửi được quyết định tới agy: {e}"))
    }

    /// Đăng ký yêu cầu `session/request_permission` của agy: hiện trên luồng stream, chờ người dùng quyết định.
    /// Quá thời gian chờ thì từ chối.
    fn register_permission(&self, ctx: &TurnCtx, rpc_id: Value, params: &Value) {
        let cid = params
            .get("sessionId")
            .and_then(|v| v.as_str())
            .unwrap_or(&self.cid)
            .to_string();
        let tool_call = params.get("toolCall").cloned().unwrap_or(Value::Null);
        let options: Vec<(String, String)> = params
            .get("options")
            .and_then(|v| v.as_array())
            .map(|opts| {
                opts.iter()
                    .filter_map(|o| {
                        let id = o.get("optionId")?.as_str()?.to_string();
                        let kind = o
                            .get("kind")
                            .and_then(|k| k.as_str())
                            .unwrap_or("")
                            .to_string();
                        Some((id, kind))
                    })
                    .collect()
            })
            .unwrap_or_default();
        let raw_id = match &rpc_id {
            Value::String(s) => s.clone(),
            other => other.to_string(),
        };
        let request_id = format!("acp-{raw_id}");
        let tool_name = tool_call
            .get("title")
            .and_then(|v| v.as_str())
            .or_else(|| tool_call.get("kind").and_then(|v| v.as_str()))
            .unwrap_or("tool")
            .to_string();
        let input = tool_call.get("rawInput").cloned().unwrap_or(Value::Null);
        if let Ok(mut map) = acp_pending().lock() {
            map.insert(
                cid.clone(),
                (
                    request_id.clone(),
                    AcpPending {
                        rpc_id,
                        options,
                        tx: self.perm_tx.clone(),
                    },
                ),
            );
        }
        crate::chat::set_acp_stream_permission(
            &ctx.state,
            &cid,
            Some(crate::models::PermissionRequest {
                request_id: request_id.clone(),
                tool_name,
                input,
                created_at: Utc::now().to_rfc3339(),
            }),
        );
        // Hết thời gian chờ thì từ chối để lượt không treo mãi
        let state = ctx.state.clone();
        tokio::spawn(async move {
            tokio::time::sleep(ACP_PERMISSION_WAIT).await;
            if let Some(res) = answer_acp_permission(
                &state,
                &cid,
                &request_id,
                false,
                "Hết thời gian chờ người dùng cho phép dùng tool này.",
            ) {
                let _ = res;
            }
        });
    }

    /// Gửi một yêu cầu và xử lý thông báo đến trong lúc chờ phản hồi của nó.
    async fn request(
        &mut self,
        ctx: &TurnCtx,
        st: &mut TurnState,
        method: &str,
        params: Value,
        limit: Option<Duration>,
    ) -> Result<Value, String> {
        self.next_id += 1;
        let id = self.next_id;
        let mut line =
            json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params }).to_string();
        line.push('\n');
        self.stdin
            .write_all(line.as_bytes())
            .await
            .map_err(|e| format!("Không gửi được yêu cầu tới agy: {e}"))?;
        self.stdin
            .flush()
            .await
            .map_err(|e| format!("Không gửi được yêu cầu tới agy: {e}"))?;

        let wait = async {
            loop {
                // Vừa đọc stdout vừa nhận quyết định quyền: quyết định được ghi vào stdin ngay khi có.
                // Im lặng quá ACP_IDLE_LIMIT thì báo lỗi để lượt không treo mãi, trừ khi đang chờ người duyệt quyền.
                let event = tokio::time::timeout(ACP_IDLE_LIMIT, async {
                    tokio::select! {
                        biased;
                        Some(decision) = self.perm_rx.recv() => AcpEvent::Decision(decision),
                        line = self.lines.next_line() => AcpEvent::Line(line),
                    }
                })
                .await;
                let raw = match event {
                    Err(_) => {
                        if self.has_pending_permission() {
                            continue;
                        }
                        return Err(format!(
                            "agy im lặng quá {} phút, đã dừng lượt",
                            ACP_IDLE_LIMIT.as_secs() / 60
                        ));
                    }
                    Ok(AcpEvent::Decision((rpc_id, option))) => {
                        self.write_decision(rpc_id, option).await?;
                        continue;
                    }
                    Ok(AcpEvent::Line(line)) => {
                        line.map_err(|e| format!("Lỗi đọc phản hồi của agy: {e}"))?
                    }
                };
                let Some(raw) = raw else {
                    return Err("agy đã thoát trước khi trả lời".to_string());
                };
                let Ok(msg) = serde_json::from_str::<Value>(raw.trim()) else {
                    continue;
                };
                let msg_id = msg.get("id").cloned();
                let is_response = msg.get("result").is_some() || msg.get("error").is_some();
                if is_response && msg_id.as_ref().and_then(|v| v.as_u64()) == Some(id) {
                    if let Some(err) = msg.get("error") {
                        let text = err
                            .get("message")
                            .and_then(|v| v.as_str())
                            .unwrap_or("lỗi không rõ");
                        if let Some(data) = err.get("data").filter(|d| !d.is_null()) {
                            let extra = match data.as_str() {
                                Some(s) => s.to_string(),
                                None => data.to_string(),
                            };
                            if !extra.is_empty() && !text.contains(&extra) {
                                return Err(format!("{text} {extra}"));
                            }
                        }
                        return Err(text.to_string());
                    }
                    return Ok(msg.get("result").cloned().unwrap_or(Value::Null));
                }
                let Some(method) = msg.get("method").and_then(|v| v.as_str()) else {
                    continue;
                };
                match msg_id {
                    // Thông báo: chỉ xử lý `session/update`
                    None => {
                        if method == "session/update" && self.accepting {
                            let update = msg
                                .get("params")
                                .and_then(|p| p.get("update"))
                                .cloned()
                                .unwrap_or(Value::Null);
                            self.dispatch_update(ctx, st, &update);
                        }
                    }
                    // Agent hỏi quyền dùng tool: chờ người dùng quyết định qua thẻ duyệt
                    Some(req_id) if method == "session/request_permission" => {
                        self.register_permission(
                            ctx,
                            req_id,
                            msg.get("params").unwrap_or(&Value::Null),
                        );
                    }
                    // Agent gọi ngược về client (file, terminal): client không khai báo hỗ trợ nào
                    Some(req_id) => {
                        let reply = json!({
                            "jsonrpc": "2.0",
                            "id": req_id,
                            "error": { "code": -32601, "message": "Client không hỗ trợ phương thức này" },
                        });
                        let mut out = reply.to_string();
                        out.push('\n');
                        let _ = self.stdin.write_all(out.as_bytes()).await;
                        let _ = self.stdin.flush().await;
                    }
                }
            }
        };
        match limit {
            Some(d) => tokio::time::timeout(d, wait)
                .await
                .map_err(|_| format!("agy không trả lời `{method}` kịp"))?,
            None => wait.await,
        }
    }

    /// Đưa một `session/update` vào luồng sự kiện hiện có của lượt
    fn dispatch_update(&mut self, ctx: &TurnCtx, st: &mut TurnState, update: &Value) {
        if update.get("sessionUpdate").and_then(|v| v.as_str()) == Some("tool_call")
            && update.get("name").and_then(|v| v.as_str()) == Some(ASK_QUESTION_TOOL)
        {
            st.asked_question = true;
        }
        let (events, new_step) = update_to_events(update, &self.cid, self.step);
        if new_step {
            self.step += 1;
        }
        for ev in events {
            handle_agy_event(ctx, st, &ev);
        }
    }
}

/// Đặc tả bind của lượt `agy acp` trong sandbox: project của conversation đọc-ghi cùng đường dẫn, không
/// `--die-with-parent` để lượt sống qua restart server như lượt Main (dừng bằng `killpg`, nhận lại qua `running_turns`).
pub(super) fn sandbox_acp_spec(
    profile: &crate::agy_sandbox::SandboxProfile,
    agy: &str,
    cwd: &str,
) -> crate::agy_sandbox::BindSpec {
    let mut projects: Vec<std::path::PathBuf> = Vec::new();
    if let Some(ws) = crate::setup::workspace_root() {
        projects.push(ws);
    }
    let cwd_path = std::path::PathBuf::from(cwd);
    if !projects.iter().any(|p| cwd_path.starts_with(p)) {
        projects.push(cwd_path);
    }
    let mut spec = crate::agy_sandbox::BindSpec::for_host(profile, projects);
    spec.die_with_parent = false;
    let agy_path = std::path::PathBuf::from(agy);
    if agy_path.is_absolute() {
        if let Ok(real) = std::fs::canonicalize(&agy_path) {
            if real != agy_path {
                spec.ro_binds.push(real);
            }
        }
        spec.agy_bin = Some(agy_path);
    }
    spec
}

/// Lệnh `agy acp ...` của một lượt chạy trong sandbox bwrap của tài khoản `id` (HOME riêng, project bind rw).
/// Không đặt `MUOP_AGY_HOST` (lượt theo conversation phải sống qua restart, `cleanup_stale` chỉ dọn hub).
pub(super) fn sandbox_acp_command(
    id: &str,
    agy: &str,
    args: &[String],
    cwd: &str,
) -> Result<Command, String> {
    if !crate::agy_sandbox::is_supported() {
        return Err(crate::agy_sandbox::LINUX_ONLY_ERR.to_string());
    }
    let profile = crate::agy_sandbox::SandboxProfile::new(id)?;
    profile.ensure_dirs()?;
    let spec = sandbox_acp_spec(&profile, agy, cwd);
    let std_cmd = crate::agy_sandbox::wrap_command_with_spec(
        &profile,
        &spec,
        agy,
        args,
        cwd,
        [(crate::agy_auth::host::ACCOUNT_ENV, id)],
    )?;
    Ok(Command::from(std_cmd))
}

/// Chạy một lượt trên tiến trình `agy acp` vừa khởi động.
///
/// Thứ tự: `initialize` → `session/load` (hoặc `session/new`) → `session/set_model` → `session/prompt`.
/// Sự kiện được đưa vào `handle_agy_event` nên lượt kết thúc như trước. Lỗi giao thức hoặc model
/// không hợp lệ trả về `Err`, người gọi đặt vào `st.result_error`.
pub(super) async fn run_agy_acp_turn(
    ctx: &TurnCtx,
    st: &mut TurnState,
    stdin: &mut ChildStdin,
    lines: &mut Lines<tokio::io::BufReader<ChildStdout>>,
    turn: &AcpTurn,
) -> Result<(), String> {
    let (perm_tx, perm_rx) = tokio::sync::mpsc::unbounded_channel::<PermDecision>();
    let mut conn = AcpConn {
        stdin,
        lines,
        perm_tx,
        perm_rx,
        next_id: 0,
        cid: String::new(),
        step: 0,
        accepting: false,
    };
    conn.request(
        ctx,
        st,
        "initialize",
        json!({ "protocolVersion": 1, "clientCapabilities": {} }),
        Some(HANDSHAKE_TIMEOUT),
    )
    .await?;

    let started = match turn.conversation_id.as_deref() {
        Some(cid) => {
            conn.request(
                ctx,
                st,
                "session/load",
                json!({ "sessionId": cid, "cwd": turn.cwd, "mcpServers": [] }),
                Some(HANDSHAKE_TIMEOUT),
            )
            .await?
        }
        None => {
            conn.request(
                ctx,
                st,
                "session/new",
                json!({ "cwd": turn.cwd, "mcpServers": [] }),
                Some(HANDSHAKE_TIMEOUT),
            )
            .await?
        }
    };
    let sid = started
        .get("sessionId")
        .and_then(|v| v.as_str())
        .or(turn.conversation_id.as_deref())
        .unwrap_or("")
        .to_string();
    if sid.is_empty() {
        return Err("agy không trả về mã phiên".to_string());
    }
    conn.cid = sid.clone();
    handle_agy_event(ctx, st, &json!({ "event": "init", "conversation_id": sid }));

    if !turn.model.is_empty() {
        conn.request(
            ctx,
            st,
            "session/set_model",
            json!({ "sessionId": sid, "modelId": turn.model }),
            Some(HANDSHAKE_TIMEOUT),
        )
        .await
        .map_err(|e| format!("Không dùng được model {}: {e}", turn.model))?;
    }

    conn.accepting = true;
    conn.request(
        ctx,
        st,
        "session/prompt",
        json!({ "sessionId": sid, "prompt": [{ "type": "text", "text": turn.prompt }] }),
        None,
    )
    .await?;
    // Văn bản đã được ghép từ các `agent_message_chunk`; `result` chỉ đánh dấu kết thúc
    handle_agy_event(
        ctx,
        st,
        &json!({ "event": "result", "result": { "conversation_id": sid, "response": "" } }),
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sandbox_acp_spec_binds_project_rw_and_survives_restart() {
        let profile = crate::agy_sandbox::SandboxProfile::with_base_dir(
            "acc-1",
            std::path::PathBuf::from("/var/lib/muop/agy-sandboxes"),
            std::path::PathBuf::from("/home/tester"),
        )
        .unwrap();
        let spec = sandbox_acp_spec(&profile, "/opt/agy/bin/agy", "/work/proj-a");
        assert!(!spec.die_with_parent);
        assert!(spec
            .project_dirs
            .iter()
            .any(|p| p == std::path::Path::new("/work/proj-a")));
        assert_eq!(
            spec.agy_bin.as_deref(),
            Some(std::path::Path::new("/opt/agy/bin/agy"))
        );
        let argv = crate::agy_sandbox::build_argv(&profile, &spec);
        assert!(!argv.iter().any(|a| a == "--die-with-parent"));
        // Project bind cùng đường dẫn (nguồn = đích)
        let pos = argv
            .windows(3)
            .position(|w| w[0] == "--bind" && w[1] == "/work/proj-a" && w[2] == "/work/proj-a");
        assert!(pos.is_some(), "{argv:?}");
        // HOME riêng của tài khoản gắn vào HOME thật
        assert!(argv.windows(3).any(|w| w[0] == "--bind"
            && w[1] == "/var/lib/muop/agy-sandboxes/acc-1/home"
            && w[2] == "/home/tester"));
    }

    #[test]
    fn agy_acp_args_default_agent_has_no_flag() {
        assert_eq!(
            agy_acp_args("Coordinator", true),
            vec![
                "acp".to_string(),
                AGY_APP_DATA_ARG.to_string(),
                "--dangerously-skip-permissions".to_string(),
            ]
        );
        assert!(!agy_acp_args("default", true).contains(&"--agent".to_string()));
    }

    #[test]
    fn agy_acp_args_named_agent_adds_flag() {
        let args = agy_acp_args("Researcher", true);
        let pos = args
            .iter()
            .position(|a| a == "--agent")
            .expect("có --agent");
        assert_eq!(args[pos + 1], "Researcher");
    }

    #[test]
    fn text_chunk_becomes_text_delta_for_current_step() {
        let update = json!({
            "sessionUpdate": "agent_message_chunk",
            "content": { "type": "text", "text": "Xin chào" }
        });
        let (events, new_step) = update_to_events(&update, "cid-1", 3);
        assert!(!new_step);
        assert_eq!(events.len(), 1);
        assert_eq!(events[0]["event"], "step_update");
        assert_eq!(events[0]["step_update"]["text_delta"], "Xin chào");
        assert_eq!(events[0]["step_update"]["step_index"], 3);
        assert_eq!(events[0]["step_update"]["conversation_id"], "cid-1");
    }

    #[test]
    fn thought_chunk_is_not_shown() {
        let update = json!({
            "sessionUpdate": "agent_thought_chunk",
            "content": { "type": "text", "text": "Đang nghĩ" }
        });
        let (events, new_step) = update_to_events(&update, "cid-1", 0);
        assert!(events.is_empty());
        assert!(!new_step);
    }

    #[test]
    fn tool_call_starts_a_new_text_step() {
        let update = json!({
            "sessionUpdate": "tool_call",
            "name": "ask_question",
            "status": "in_progress"
        });
        let (events, new_step) = update_to_events(&update, "cid-1", 2);
        assert!(events.is_empty());
        assert!(new_step);
    }

    #[test]
    fn empty_or_unknown_updates_are_ignored() {
        let empty = json!({ "sessionUpdate": "agent_message_chunk", "content": { "text": "" } });
        assert!(update_to_events(&empty, "c", 0).0.is_empty());
        let usage = json!({ "sessionUpdate": "usage_update", "used": 10 });
        let (events, new_step) = update_to_events(&usage, "c", 0);
        assert!(events.is_empty());
        assert!(!new_step);
    }

    #[tokio::test]
    async fn acp_permission_answer_picks_allow_or_reject_option() {
        let (_layer, io) = socketioxide::SocketIo::new_layer();
        let state = AppState::new(io);
        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel::<PermDecision>();
        let opts = vec![
            ("allow".to_string(), "allow_once".to_string()),
            ("reject".to_string(), "reject_once".to_string()),
        ];
        acp_pending().lock().unwrap().insert(
            "cid-acp".to_string(),
            (
                "acp-7".to_string(),
                AcpPending {
                    rpc_id: json!(7),
                    options: opts.clone(),
                    tx: tx.clone(),
                },
            ),
        );
        let answered = answer_acp_permission(&state, "cid-acp", "acp-7", true, "");
        assert!(matches!(answered, Some(Ok(()))));
        let (rpc, option) = rx.recv().await.expect("quyết định");
        assert_eq!(rpc, json!(7));
        assert_eq!(option.as_deref(), Some("allow"));

        // Đã trả lời rồi: lần hai không còn yêu cầu nào để trả lời
        assert!(answer_acp_permission(&state, "cid-acp", "acp-7", true, "").is_none());

        // Từ chối chọn option reject
        acp_pending().lock().unwrap().insert(
            "cid-acp".to_string(),
            (
                "acp-8".to_string(),
                AcpPending {
                    rpc_id: json!("8"),
                    options: opts,
                    tx,
                },
            ),
        );
        assert!(matches!(
            answer_acp_permission(&state, "cid-acp", "acp-8", false, ""),
            Some(Ok(()))
        ));
        let (rpc, option) = rx.recv().await.expect("quyết định");
        assert_eq!(rpc, json!("8"));
        assert_eq!(option.as_deref(), Some("reject"));
    }
}
