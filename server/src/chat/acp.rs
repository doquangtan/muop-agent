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
use tokio::io::{AsyncWriteExt, Lines};
use tokio::process::{ChildStdin, ChildStdout};

/// Thời gian chờ mỗi bước bắt tay (khởi tạo, mở phiên, đổi model). Lượt chat (`session/prompt`) không giới hạn.
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(60);

/// Tên tool câu hỏi của agy: lượt có tool này được coi là đã hỏi, không phải "không có câu trả lời"
pub(crate) const ASK_QUESTION_TOOL: &str = "ask_question";

/// Dòng lệnh `agy acp` cho một lượt. `--agent` chỉ khi là agent khác mặc định.
pub(super) fn agy_acp_args(agent: &str) -> Vec<String> {
    let mut args = vec![
        "acp".to_string(),
        AGY_APP_DATA_ARG.to_string(),
        "--dangerously-skip-permissions".to_string(),
    ];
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
fn step_update(cid: &str, step: u64, extra: Value) -> Value {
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

/// Kết nối JSON-RPC tới một tiến trình `agy acp` (một yêu cầu tại một thời điểm)
struct AcpConn<'a> {
    stdin: &'a mut ChildStdin,
    lines: &'a mut Lines<tokio::io::BufReader<ChildStdout>>,
    next_id: u64,
    /// Mã phiên (= conversation id), dùng cho sự kiện `step_update`
    cid: String,
    /// Chỉ số bước văn bản hiện tại (tăng mỗi khi agent gọi tool)
    step: u64,
    /// Chỉ nhận `session/update` khi lượt đã gửi `session/prompt`. Trước đó `session/load`
    /// phát lại lịch sử của các lượt trước, không được coi là nội dung của lượt này.
    accepting: bool,
}

impl AcpConn<'_> {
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
                let raw = self
                    .lines
                    .next_line()
                    .await
                    .map_err(|e| format!("Lỗi đọc phản hồi của agy: {e}"))?;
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
                    // Agent gọi ngược về client (quyền, file, terminal): client không khai báo hỗ trợ nào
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
    let mut conn = AcpConn {
        stdin,
        lines,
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
    fn agy_acp_args_default_agent_has_no_flag() {
        assert_eq!(
            agy_acp_args("Coordinator"),
            vec![
                "acp".to_string(),
                AGY_APP_DATA_ARG.to_string(),
                "--dangerously-skip-permissions".to_string(),
            ]
        );
        assert!(!agy_acp_args("default").contains(&"--agent".to_string()));
    }

    #[test]
    fn agy_acp_args_named_agent_adds_flag() {
        let args = agy_acp_args("Researcher");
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
}
