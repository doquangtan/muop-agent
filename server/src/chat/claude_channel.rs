//! Kênh hỏi đáp với tiến trình Claude Code đang chạy.
//!
//! Claude Code chạy ở chế độ stream-json với `--permission-prompt-tool stdio`. Khi cần hỏi người dùng
//! (tool `AskUserQuestion`), CLI gửi `control_request` (`can_use_tool`) trên stdout và CHỜ
//! `control_response` trên stdin, nên lượt đứng yên cho tới khi có đáp án (đã kiểm chứng: trả lời sau
//! 20 giây vẫn được dùng trong cùng lượt).
//!
//! Server giữ stdin của từng tiến trình theo conversation. Tin nhắn tiếp theo của conversation có câu hỏi
//! đang chờ được ghi thành `control_response` vào đúng tiến trình đó, không khởi tạo lượt mới.

use super::*;
use crate::models::PermissionRequest;
use chrono::Utc;
use std::sync::Arc;
use tokio::io::AsyncWriteExt;
use tokio::process::ChildStdin;

/// Tên tool hỏi người dùng của Claude Code
pub(crate) const ASK_USER_TOOL: &str = "AskUserQuestion";

/// Tool Claude gọi khi trình kế hoạch xong (plan mode). Extension Claude Code hỏi duyệt qua `can_use_tool`
/// này: cho phép = duyệt và chuyển sang chế độ mặc định; từ chối = ở lại plan mode, kèm góp ý nếu có.
pub(crate) const PLAN_TOOL: &str = "ExitPlanMode";

/// Lý do gửi cho Claude khi người dùng chọn ở lại plan mode (khớp chuỗi của extension Claude Code)
pub(crate) const PLAN_STAY_MESSAGE: &str = "User chose to stay in plan mode and continue planning";

/// Lý do gửi cho Claude khi người dùng hủy kế hoạch
pub(crate) const PLAN_CANCEL_MESSAGE: &str = "User cancelled this plan. Do not make any changes.";

/// Lý do gửi cho Claude khi người dùng nhắn tin mới thay vì trả lời kế hoạch
pub(crate) const PLAN_REPLACED_MESSAGE: &str =
    "User sent a new message instead of answering this plan. Do not proceed with the plan.";

/// Thời gian tối đa chờ lượt bị ngắt (do hủy kế hoạch) kết thúc trước khi gửi tin mới
const PLAN_CANCEL_WAIT: Duration = Duration::from_secs(8);

/// Quyết định của người dùng cho một kế hoạch đang chờ duyệt (`ExitPlanMode`)
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum PlanAnswer {
    /// Duyệt: chạy kế hoạch ngay, chuyển sang chế độ mặc định trong phiên
    Approve,
    /// Ở lại plan mode và góp ý (chuỗi rỗng = không góp ý, lượt bị ngắt như extension)
    Stay(String),
    /// Hủy kế hoạch, ngắt lượt
    Cancel,
}

/// Stdin của một tiến trình Claude, dùng chung giữa luồng đọc lượt và luồng nhận đáp án
/// `None` khi đã đóng (CLI nhận EOF). tokio không đóng pipe khi gọi `shutdown()`, nên phải drop `ChildStdin`.
pub(crate) type SharedStdin = Arc<tokio::sync::Mutex<Option<ChildStdin>>>;

/// Yêu cầu hỏi đang chờ đáp án
#[derive(Clone)]
pub(crate) struct PendingAsk {
    pub request_id: String,
    /// `input` gốc của tool (có `questions`), gửi lại trong `updatedInput`
    pub input: Value,
}

/// Yêu cầu quyền dùng tool đang chờ người dùng cho phép hoặc từ chối
#[derive(Clone)]
pub(crate) struct PendingPermission {
    pub request_id: String,
    pub tool_name: String,
    /// `input` gốc của tool, gửi lại trong `updatedInput` khi cho phép
    pub input: Value,
}

#[derive(Clone)]
pub(crate) struct ClaudeChannel {
    pub stdin: SharedStdin,
    pub pending: Option<PendingAsk>,
    pub permission: Option<PendingPermission>,
}

/// Các kênh đang mở, theo conversation id
pub(crate) type ClaudeChannels = Arc<std::sync::Mutex<HashMap<String, ClaudeChannel>>>;

/// Kênh của conversation có đang được đăng ký không
pub(crate) fn exists(state: &AppState, cid: &str) -> bool {
    state
        .claude_channels
        .lock()
        .is_ok_and(|map| map.contains_key(cid))
}

/// Đăng ký (hoặc giữ) kênh của conversation. Gọi khi biết conversation id của lượt.
pub(crate) fn register(state: &AppState, cid: &str, stdin: &SharedStdin) {
    if let Ok(mut map) = state.claude_channels.lock() {
        map.entry(cid.to_string())
            .and_modify(|c| c.stdin = stdin.clone())
            .or_insert_with(|| ClaudeChannel {
                stdin: stdin.clone(),
                pending: None,
                permission: None,
            });
    }
}

/// Gỡ kênh khi lượt kết thúc. Chỉ gỡ nếu kênh vẫn là của tiến trình này (lượt mới có thể đã thay thế).
#[track_caller]
pub(crate) fn unregister(state: &AppState, cid: &str, stdin: &SharedStdin) {
    let removed = match state.claude_channels.lock() {
        Ok(mut map) => {
            if map.get(cid).is_some_and(|c| Arc::ptr_eq(&c.stdin, stdin)) {
                eprintln!(
                    "[CLAUDE_CHANNEL] xóa kênh conv='{cid}' (unregister) tại {}",
                    std::panic::Location::caller()
                );
                map.remove(cid);
                true
            } else {
                false
            }
        }
        Err(_) => false,
    };
    // Tiến trình đã gỡ thì không còn ai trả lời được yêu cầu quyền/kế hoạch đang chờ: bỏ thẻ khỏi stream,
    // nếu không thẻ cũ vẫn hiện mãi và bấm duyệt chỉ nhận lỗi "không có kế hoạch đang chờ duyệt".
    if removed {
        set_stream_permission(state, cid, None);
    }
}

/// Xóa kênh của conversation (khi dừng lượt hoặc luồng stream không còn chạy)
#[track_caller]
pub(crate) fn clear_channel(state: &AppState, cid: &str) {
    if let Ok(mut map) = state.claude_channels.lock() {
        if map.contains_key(cid) {
            eprintln!(
                "[CLAUDE_CHANNEL] xóa kênh conv='{cid}' (clear) tại {}",
                std::panic::Location::caller()
            );
        }
        map.remove(cid);
    }
}

/// Luồng stream của conversation có đang chạy trên server không
fn is_stream_running(state: &AppState, cid: &str) -> bool {
    state
        .active_streams
        .lock()
        .ok()
        .is_some_and(|streams| streams.get(cid).is_some_and(|s| s.is_running))
}

/// Ghi nhận câu hỏi đang chờ đáp án của conversation
pub(crate) fn set_pending(state: &AppState, cid: &str, request_id: &str, input: &Value) {
    let registered = match state.claude_channels.lock() {
        Ok(mut map) => match map.get_mut(cid) {
            Some(channel) => {
                channel.pending = Some(PendingAsk {
                    request_id: request_id.to_string(),
                    input: input.clone(),
                });
                true
            }
            None => false,
        },
        Err(_) => false,
    };
    if registered {
        set_awaiting_answer(state, cid, true);
        // Chat Telegram của conversation (nếu có) hiện câu hỏi bằng nút bấm
        crate::telegram::question::on_claude_asked(state.clone(), cid.to_string(), input.clone());
    }
}

/// Bật/tắt cờ `awaiting_answer` trên stream của lượt rồi phát lại cho client, để thẻ câu hỏi
/// đúng trạng thái ngay cả khi văn bản stream không đổi
fn set_awaiting_answer(state: &AppState, cid: &str, awaiting: bool) {
    let updated = match state.active_streams.lock() {
        Ok(mut streams) => match streams.get_mut(cid) {
            Some(stream) => {
                stream.awaiting_answer = awaiting;
                true
            }
            None => false,
        },
        Err(_) => false,
    };
    if updated {
        state.broadcast_stream_throttled(cid);
    }
}

/// Lấy (và xóa) câu hỏi đang chờ của conversation, kèm stdin của tiến trình
fn take_pending(state: &AppState, cid: &str) -> Option<(SharedStdin, PendingAsk)> {
    let mut map = state.claude_channels.lock().ok()?;
    let channel = map.get_mut(cid)?;
    let pending = channel.pending.take()?;
    Some((channel.stdin.clone(), pending))
}

/// Danh sách nội dung câu hỏi trong `input` của tool `AskUserQuestion`
pub(crate) fn question_texts(input: &Value) -> Vec<String> {
    input
        .get("questions")
        .and_then(|v| v.as_array())
        .map(|qs| {
            qs.iter()
                .filter_map(|q| q.get("question").and_then(|v| v.as_str()))
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect()
        })
        .unwrap_or_default()
}

/// Đáp án cho từng câu hỏi. Tin nhắn có dòng `- <câu hỏi>: <đáp án>` (định dạng app gửi) thì lấy đúng
/// đáp án của từng câu; không có thì toàn bộ tin nhắn là đáp án của mọi câu.
pub(crate) fn answers_for(text: &str, questions: &[String]) -> Vec<(String, String)> {
    let lines: Vec<&str> = text.lines().map(str::trim).collect();
    questions
        .iter()
        .map(|q| {
            let prefix = format!("- {q}: ");
            let structured = lines
                .iter()
                .find_map(|l| l.strip_prefix(prefix.as_str()))
                .map(|a| a.trim().to_string())
                .filter(|a| !a.is_empty());
            (
                q.clone(),
                structured.unwrap_or_else(|| text.trim().to_string()),
            )
        })
        .collect()
}

/// Dòng JSON `control_response` cho một yêu cầu hỏi, kèm đáp án trong `updatedInput.answers`
pub(crate) fn answer_line(request_id: &str, input: &Value, answers: &[(String, String)]) -> String {
    let mut updated = input.clone();
    let map: serde_json::Map<String, Value> = answers
        .iter()
        .map(|(q, a)| (q.clone(), Value::String(a.clone())))
        .collect();
    if let Some(obj) = updated.as_object_mut() {
        obj.insert("answers".to_string(), Value::Object(map));
    }
    response_line(
        request_id,
        json!({ "behavior": "allow", "updatedInput": updated }),
    )
}

/// Dòng JSON `control_response` cho phép dùng tool, giữ nguyên `input` gốc
pub(crate) fn allow_line(request_id: &str, input: &Value) -> String {
    response_line(
        request_id,
        json!({ "behavior": "allow", "updatedInput": input }),
    )
}

/// Dòng JSON `control_response` duyệt kế hoạch (`ExitPlanMode`): giữ `input` gốc và đổi phiên sang chế độ
/// mặc định, như extension Claude Code (`updatedPermissions` với `setMode`, `destination: session`).
pub(crate) fn plan_allow_line(request_id: &str, input: &Value) -> String {
    response_line(
        request_id,
        json!({
            "behavior": "allow",
            "updatedInput": input,
            "updatedPermissions": [
                {"type": "setMode", "mode": "default", "destination": "session"}
            ],
        }),
    )
}

/// Dòng JSON `control_response` từ chối một yêu cầu quyền (tool không được hỏi từ máy chủ)
pub(crate) fn deny_line(request_id: &str, message: &str) -> String {
    response_line(
        request_id,
        json!({ "behavior": "deny", "message": message }),
    )
}

/// Như [`deny_line`] nhưng kèm `interrupt: true`: CLI ngắt hẳn lượt đang chờ thay vì để model nói tiếp sau khi bị từ chối
pub(crate) fn deny_interrupt_line(request_id: &str, message: &str) -> String {
    response_line(
        request_id,
        json!({ "behavior": "deny", "message": message, "interrupt": true }),
    )
}

fn response_line(request_id: &str, response: Value) -> String {
    let mut line = json!({
        "type": "control_response",
        "response": {
            "subtype": "success",
            "request_id": request_id,
            "response": response,
        },
    })
    .to_string();
    line.push('\n');
    line
}

/// Đặt (hoặc xóa) yêu cầu quyền đang chờ trên luồng stream của conversation, rồi phát lại cho client
pub(crate) fn set_stream_permission(
    state: &AppState,
    cid: &str,
    request: Option<PermissionRequest>,
) {
    let updated = match state.active_streams.lock() {
        Ok(mut streams) => match streams.get_mut(cid) {
            Some(stream) => {
                stream.permission_request = request;
                true
            }
            None => false,
        },
        Err(_) => false,
    };
    if updated {
        state.broadcast_stream_throttled(cid);
    }
}

/// Lượt có yêu cầu quyền (kế hoạch hoặc quyền dùng tool) đang chờ người dùng
pub(crate) fn has_permission_pending(state: &AppState, cid: &str) -> bool {
    state
        .claude_channels
        .lock()
        .ok()
        .and_then(|m| m.get(cid).map(|c| c.permission.is_some()))
        .unwrap_or(false)
}

/// Đặt lại thẻ duyệt kế hoạch trên stream sau khi lượt đã dừng (dừng lượt xóa yêu cầu quyền khỏi stream)
pub(crate) fn restore_plan_card(state: &AppState, cid: &str) {
    let pending = state
        .claude_channels
        .lock()
        .ok()
        .and_then(|m| m.get(cid).and_then(|c| c.permission.clone()));
    if let Some(p) = pending.filter(|p| p.tool_name == PLAN_TOOL) {
        set_stream_permission(
            state,
            cid,
            Some(PermissionRequest {
                request_id: p.request_id,
                tool_name: p.tool_name,
                input: p.input,
                created_at: Utc::now().to_rfc3339(),
            }),
        );
    }
}

/// Trả lại yêu cầu quyền đã lấy ra khỏi kênh khi không ghi được quyết định vào tiến trình, rồi đặt lại thẻ trên stream
fn restore_pending_permission(state: &AppState, cid: &str, pending: PendingPermission) {
    let restored = match state.claude_channels.lock() {
        Ok(mut map) => match map.get_mut(cid) {
            Some(channel) if channel.permission.is_none() => {
                channel.permission = Some(pending);
                true
            }
            _ => false,
        },
        Err(_) => false,
    };
    if restored {
        restore_plan_card(state, cid);
    }
}

/// Dừng lượt khi đang chờ duyệt quyền: từ chối yêu cầu đó để tiến trình Claude không treo mãi
pub(crate) fn deny_pending_on_stop(state: &AppState, cid: &str) {
    let rid = state.claude_channels.lock().ok().and_then(|m| {
        m.get(cid)
            .and_then(|c| c.permission.as_ref().map(|p| p.request_id.clone()))
    });
    if let Some(rid) = rid {
        let state = state.clone();
        let cid = cid.to_string();
        tokio::spawn(async move {
            let _ = answer_permission(&state, &cid, &rid, false, "Lượt đã được dừng.").await;
        });
    }
}

/// Ghi nhận yêu cầu quyền dùng tool của conversation: hiện trên luồng stream để người dùng quyết định.
/// Trả `false` khi conversation chưa có kênh (khi đó người gọi từ chối ngay). Không có hạn chờ.
pub(crate) fn set_permission_pending(
    state: &AppState,
    cid: &str,
    request_id: &str,
    tool_name: &str,
    input: &Value,
) -> bool {
    let registered = match state.claude_channels.lock() {
        Ok(mut map) => match map.get_mut(cid) {
            Some(channel) => {
                channel.permission = Some(PendingPermission {
                    request_id: request_id.to_string(),
                    tool_name: tool_name.to_string(),
                    input: input.clone(),
                });
                true
            }
            None => false,
        },
        Err(_) => false,
    };
    if !registered {
        return false;
    }
    set_stream_permission(
        state,
        cid,
        Some(PermissionRequest {
            request_id: request_id.to_string(),
            tool_name: tool_name.to_string(),
            input: input.clone(),
            created_at: Utc::now().to_rfc3339(),
        }),
    );
    // Không có hạn chờ: cả kế hoạch (ExitPlanMode) lẫn quyền dùng tool đều chờ người dùng quyết định
    // bao lâu cũng được, như extension Claude Code. Lượt bị dừng thì `deny_pending_on_stop` từ chối yêu cầu.
    true
}

/// Trả lời yêu cầu quyền đang chờ: cho phép (giữ `input` gốc) hoặc từ chối kèm lý do gửi cho Claude.
/// Lỗi khi không có yêu cầu đang chờ đúng mã (đã trả lời, đã dừng, hoặc hết thời gian).
pub(crate) async fn answer_permission(
    state: &AppState,
    cid: &str,
    request_id: &str,
    allow: bool,
    message: &str,
) -> Result<(), String> {
    // Yêu cầu của agy (ACP) trước: không đi qua kênh của Claude
    if let Some(result) = super::acp::answer_acp_permission(state, cid, request_id, allow, message)
    {
        return result;
    }
    let (stdin, pending) =
        {
            let mut map = state
                .claude_channels
                .lock()
                .map_err(|_| "không khóa được kênh Claude".to_string())?;
            let channel = map.get_mut(cid).ok_or(
                "Không có yêu cầu quyền đang chờ (có thể đã hết thời gian hoặc lượt đã dừng)",
            )?;
            match channel.permission.take() {
                Some(p) if p.request_id == request_id => (channel.stdin.clone(), p),
                Some(other) => {
                    channel.permission = Some(other);
                    return Err("Yêu cầu quyền này không còn đang chờ".to_string());
                }
                None => return Err(
                    "Không có yêu cầu quyền đang chờ (có thể đã hết thời gian hoặc lượt đã dừng)"
                        .to_string(),
                ),
            }
        };
    set_stream_permission(state, cid, None);
    let line = match (allow, pending.tool_name == PLAN_TOOL) {
        (true, true) => plan_allow_line(&pending.request_id, &pending.input),
        (true, false) => allow_line(&pending.request_id, &pending.input),
        (false, _) => deny_line(&pending.request_id, message),
    };
    write_line(&stdin, &line).await
}

/// Trả lời yêu cầu duyệt kế hoạch (`ExitPlanMode`) đang chờ, trong cùng tiến trình và cùng lượt.
/// Không mở lượt mới: Claude tiếp tục ngay sau quyết định (khác với đường `--resume` của
/// `/api/claude/respond`, chỉ dùng khi tiến trình đã thoát).
pub(crate) async fn answer_plan(
    state: &AppState,
    cid: &str,
    request_id: &str,
    answer: PlanAnswer,
) -> Result<(), String> {
    let (stdin, pending) =
        {
            let mut map = state
                .claude_channels
                .lock()
                .map_err(|_| "không khóa được kênh Claude".to_string())?;
            let channel = map.get_mut(cid).ok_or(
                "Không có kế hoạch đang chờ duyệt (có thể đã hết thời gian hoặc lượt đã dừng)",
            )?;
            match channel.permission.take() {
                Some(p) if p.request_id == request_id && p.tool_name == PLAN_TOOL => {
                    (channel.stdin.clone(), p)
                }
                Some(other) => {
                    let same_request = other.request_id == request_id;
                    channel.permission = Some(other);
                    return Err(if same_request {
                        "Yêu cầu này không phải kế hoạch đang chờ duyệt".to_string()
                    } else {
                        "Mã kế hoạch không khớp với kế hoạch đang chờ duyệt. Hãy tải lại trang."
                            .to_string()
                    });
                }
                None => return Err(
                    "Không có kế hoạch đang chờ duyệt (có thể đã hết thời gian hoặc lượt đã dừng)"
                        .to_string(),
                ),
            }
        };
    // Duyệt hoặc góp ý thì CLI còn làm tiếp trong cùng tiến trình: mở lại lượt để nhận các sự kiện đó.
    // Hủy thì không mở lại (lượt kết thúc theo CLI, không có gì để hiện).
    let reopen = !matches!(answer, PlanAnswer::Cancel);
    let (line, interrupt) = match answer {
        PlanAnswer::Approve => (plan_allow_line(&pending.request_id, &pending.input), false),
        PlanAnswer::Stay(feedback) => {
            let feedback = feedback.trim();
            if feedback.is_empty() {
                // Không góp ý: ngắt lượt, như extension
                (deny_line(&pending.request_id, PLAN_STAY_MESSAGE), true)
            } else {
                let message = format!("{PLAN_STAY_MESSAGE}\n\nComments on the plan:\n{feedback}");
                (deny_line(&pending.request_id, &message), false)
            }
        }
        PlanAnswer::Cancel => (deny_line(&pending.request_id, PLAN_CANCEL_MESSAGE), true),
    };
    if let Err(e) = write_line(&stdin, &line).await {
        // Không gửi được quyết định (luồng đã đóng): trả yêu cầu lại kênh và thẻ trên stream để người dùng
        // thấy kế hoạch vẫn đang chờ thay vì bị mất lặng lẽ.
        restore_pending_permission(state, cid, pending);
        return Err(e);
    }
    set_stream_permission(state, cid, None);
    if reopen {
        super::claude_session::reopen_after_plan(cid);
    }
    if interrupt {
        super::claude_session::interrupt(cid);
    }
    Ok(())
}

/// Người dùng nhắn tin mới trong khi kế hoạch (`ExitPlanMode`) đang chờ duyệt: hủy kế hoạch để CLI hết bị chặn
/// ở `can_use_tool` và nhận được tin mới. Từ chối kèm `interrupt` (CLI ghi `[Request interrupted by user for tool
/// use]` vào transcript rồi kết thúc lượt), mở lại lượt để theo dõi `result` của lượt bị ngắt, và chờ lượt đó xong
/// ([`PLAN_CANCEL_WAIT`]) để tin mới bắt đầu thành một lượt riêng. Hết hạn chờ thì tin mới vẫn được xếp hàng vào
/// tiến trình (không dừng gì cả).
///
/// `true` khi đã hủy một kế hoạch đang chờ. `false` khi không có kế hoạch chờ, hoặc không ghi được vào tiến trình
/// (thẻ duyệt được trả lại stream, người gọi tiếp tục như cũ).
pub(crate) async fn cancel_plan_for_new_message(state: &AppState, cid: &str) -> bool {
    let (stdin, pending) = {
        let Ok(mut map) = state.claude_channels.lock() else {
            return false;
        };
        let Some(channel) = map.get_mut(cid) else {
            return false;
        };
        match channel.permission.take() {
            Some(p) if p.tool_name == PLAN_TOOL => (channel.stdin.clone(), p),
            Some(other) => {
                channel.permission = Some(other);
                return false;
            }
            None => return false,
        }
    };
    let line = deny_interrupt_line(&pending.request_id, PLAN_REPLACED_MESSAGE);
    if let Err(e) = write_line(&stdin, &line).await {
        eprintln!("[CLAUDE_CHANNEL] conv='{cid}' không hủy được kế hoạch đang chờ: {e}");
        restore_pending_permission(state, cid, pending);
        return false;
    }
    set_stream_permission(state, cid, None);
    eprintln!(
        "[CLAUDE_CHANNEL] conv='{cid}' tin mới đến khi kế hoạch đang chờ: hủy kế hoạch rồi gửi tin"
    );
    super::claude_session::reopen_after_plan(cid);
    super::claude_session::wait_idle(cid, PLAN_CANCEL_WAIT).await;
    true
}

/// Đóng stdin của tiến trình để CLI thấy EOF và tự thoát khi hết việc.
pub(crate) async fn close_stdin(stdin: &SharedStdin) {
    stdin.lock().await.take();
}

/// Ghi một dòng vào stdin của tiến trình
pub(crate) async fn write_line(stdin: &SharedStdin, line: &str) -> Result<(), String> {
    let mut guard = stdin.lock().await;
    let pipe = guard
        .as_mut()
        .ok_or_else(|| "Không gửi được đáp án tới Claude: luồng đã đóng".to_string())?;
    pipe.write_all(line.as_bytes())
        .await
        .map_err(|e| format!("Không gửi được đáp án tới Claude: {e}"))?;
    pipe.flush()
        .await
        .map_err(|e| format!("Không gửi được đáp án tới Claude: {e}"))
}

/// Nếu luồng stream của conversation đang chạy và có câu hỏi chờ đáp án, ghi `text` làm đáp án
/// vào tiến trình đang chờ.
///
/// - `true`: đã gửi đáp án vào luồng đang chạy; lượt hiện tại tiếp tục.
/// - `false`: luồng đã dừng, không có câu hỏi chờ, hoặc tiến trình đã thoát (pipe đóng) —
///   người gọi tiếp tục gửi như một lượt user send chat mới (`--resume`).
pub(crate) async fn try_answer(state: &AppState, cid: &str, text: &str) -> bool {
    // Chỉ khi người dùng phản hồi mới kiểm tra điều kiện luồng stream:
    // nếu luồng đã dừng thì dọn kênh cũ và rơi xuống gửi lượt chat mới.
    if !is_stream_running(state, cid) {
        clear_channel(state, cid);
        return false;
    }
    let Some((stdin, pending)) = take_pending(state, cid) else {
        return false;
    };
    // Đã có đáp án: lượt tiếp tục, tắt cờ chờ đáp án ngay
    set_awaiting_answer(state, cid, false);
    let questions = question_texts(&pending.input);
    let answers = answers_for(text, &questions);
    let line = answer_line(&pending.request_id, &pending.input, &answers);
    match write_line(&stdin, &line).await {
        Ok(()) => true,
        Err(e) => {
            // Tiến trình đã thoát / luồng đã dừng: bỏ kênh và rơi xuống gửi lượt chat mới
            eprintln!(
                "[CLAUDE_CHANNEL] conv='{cid}' không ghi được đáp án vào luồng ({e}), chuyển sang gửi lượt chat mới"
            );
            unregister(state, cid, &stdin);
            false
        }
    }
}

/// Từ chối câu hỏi đang chờ của conversation để tool không treo. Trả về `true` nếu có câu hỏi đang chờ.
pub(crate) async fn cancel_pending(state: &AppState, cid: &str, reason: &str) -> bool {
    let Some((stdin, pending)) = take_pending(state, cid) else {
        return false;
    };
    set_awaiting_answer(state, cid, false);
    let line = deny_line(&pending.request_id, reason);
    if let Err(e) = write_line(&stdin, &line).await {
        eprintln!("[CLAUDE_CHANNEL] conv='{cid}' không từ chối được câu hỏi: {e}");
    }
    // Ngắt lượt để model không hỏi lại; tiến trình vẫn giữ để lượt sau dùng lại
    super::claude_session::interrupt(cid);
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::process::Child;

    fn input() -> Value {
        json!({
            "questions": [
                {"question": "Màu nào?", "options": [{"label": "Đỏ"}, {"label": "Xanh"}]},
                {"question": "Size?", "options": [{"label": "S"}]}
            ]
        })
    }

    #[test]
    fn question_texts_reads_each_question() {
        assert_eq!(
            question_texts(&input()),
            vec!["Màu nào?".to_string(), "Size?".to_string()]
        );
        assert!(question_texts(&json!({})).is_empty());
    }

    #[test]
    fn structured_answer_is_split_per_question() {
        let text = "Trả lời câu hỏi:\n- Màu nào?: Xanh\n- Size?: S, M";
        let qs = question_texts(&input());
        assert_eq!(
            answers_for(text, &qs),
            vec![
                ("Màu nào?".to_string(), "Xanh".to_string()),
                ("Size?".to_string(), "S, M".to_string()),
            ]
        );
    }

    #[test]
    fn free_text_answers_every_question() {
        let qs = question_texts(&input());
        let answers = answers_for("Đỏ", &qs);
        assert_eq!(answers[0].1, "Đỏ");
        assert_eq!(answers[1].1, "Đỏ");
    }

    #[test]
    fn answer_line_puts_answers_in_updated_input() {
        let line = answer_line(
            "req-1",
            &input(),
            &[("Màu nào?".to_string(), "Xanh".to_string())],
        );
        let v: Value = serde_json::from_str(line.trim()).unwrap();
        assert_eq!(v["type"], "control_response");
        assert_eq!(v["response"]["request_id"], "req-1");
        assert_eq!(v["response"]["response"]["behavior"], "allow");
        assert_eq!(
            v["response"]["response"]["updatedInput"]["answers"]["Màu nào?"],
            "Xanh"
        );
        // Giữ nguyên các trường gốc của tool
        assert!(v["response"]["response"]["updatedInput"]["questions"].is_array());
    }

    #[test]
    fn deny_line_is_a_denial_with_message() {
        let line = deny_line("req-2", "không hỗ trợ");
        let v: Value = serde_json::from_str(line.trim()).unwrap();
        assert_eq!(v["response"]["response"]["behavior"], "deny");
        assert_eq!(v["response"]["response"]["message"], "không hỗ trợ");
    }

    fn test_state(cid: &str, is_running: bool) -> AppState {
        let (_layer, io) = socketioxide::SocketIo::new_layer();
        let state = AppState::new(io);
        if let Ok(mut streams) = state.active_streams.lock() {
            streams.insert(
                cid.to_string(),
                ChatTurnStreamState {
                    conversation_id: cid.to_string(),
                    project_path: String::new(),
                    user_prompt: String::new(),
                    streaming_text: String::new(),
                    is_running,
                    active_step_type: if is_running { "tool_use" } else { "stopped" }.to_string(),
                    started_at: String::new(),
                    error: String::new(),
                    thinking_text: String::new(),
                    thinking_tokens: 0,
                    awaiting_answer: is_running,
                    verification_url: String::new(),
                    permission_request: None,
                    background_tasks: Vec::new(),
                    ..Default::default()
                },
            );
        }
        state
    }

    #[tokio::test]
    async fn try_answer_writes_control_response_when_stream_running() {
        use tokio::io::AsyncReadExt;

        let cid = "cid-running";
        let state = test_state(cid, true);
        let mut child = Command::new("cat")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .expect("spawn cat");
        let stdin: SharedStdin =
            Arc::new(tokio::sync::Mutex::new(Some(child.stdin.take().unwrap())));
        let mut stdout = child.stdout.take().unwrap();

        register(&state, cid, &stdin);
        set_pending(&state, cid, "req-10", &input());

        let answered = try_answer(
            &state,
            cid,
            "Trả lời câu hỏi:\n- Màu nào?: Xanh\n- Size?: S",
        )
        .await;
        assert!(answered);

        // Đóng stdin để `cat` kết thúc và đọc lại dòng control_response đã ghi
        drop(stdin);
        clear_channel(&state, cid);
        let mut written = String::new();
        stdout.read_to_string(&mut written).await.unwrap();
        let _ = child.wait().await;

        let v: Value = serde_json::from_str(written.trim()).expect("valid json");
        assert_eq!(v["type"], "control_response");
        assert_eq!(v["response"]["request_id"], "req-10");
        assert_eq!(
            v["response"]["response"]["updatedInput"]["answers"]["Màu nào?"],
            "Xanh"
        );
        let awaiting = state
            .active_streams
            .lock()
            .unwrap()
            .get(cid)
            .unwrap()
            .awaiting_answer;
        assert!(!awaiting);
    }

    #[tokio::test]
    async fn try_answer_falls_back_when_stream_stopped() {
        let cid = "cid-stopped";
        let state = test_state(cid, false);
        let mut child = Command::new("cat")
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .spawn()
            .expect("spawn cat");
        let stdin: SharedStdin =
            Arc::new(tokio::sync::Mutex::new(Some(child.stdin.take().unwrap())));

        register(&state, cid, &stdin);
        set_pending(&state, cid, "req-11", &input());

        let answered = try_answer(&state, cid, "Xanh").await;
        assert!(
            !answered,
            "luồng đã dừng phải trả về false để gửi lượt chat mới"
        );
        assert!(
            state.claude_channels.lock().unwrap().get(cid).is_none(),
            "kênh cũ phải được dọn sạch"
        );
        drop(stdin);
        let _ = child.wait().await;
    }

    #[tokio::test]
    async fn try_answer_falls_back_when_process_already_exited() {
        let cid = "cid-dead";
        let state = test_state(cid, true);
        let mut child = Command::new("true")
            .stdin(Stdio::piped())
            .spawn()
            .expect("spawn true");
        let stdin: SharedStdin =
            Arc::new(tokio::sync::Mutex::new(Some(child.stdin.take().unwrap())));
        // Đợi tiến trình thoát hẳn để pipe stdin bị đóng
        let _ = child.wait().await;

        register(&state, cid, &stdin);
        set_pending(&state, cid, "req-12", &input());

        let answered = try_answer(&state, cid, "Xanh").await;
        assert!(
            !answered,
            "tiến trình đã chết phải rơi xuống gửi lượt chat mới"
        );
        assert!(state.claude_channels.lock().unwrap().get(cid).is_none());
    }

    #[tokio::test]
    async fn permission_allow_keeps_original_input_and_clears_request() {
        use tokio::io::AsyncReadExt;

        let cid = "cid-perm";
        let state = test_state(cid, true);
        let mut child = Command::new("cat")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .expect("spawn cat");
        let stdin: SharedStdin =
            Arc::new(tokio::sync::Mutex::new(Some(child.stdin.take().unwrap())));
        let mut stdout = child.stdout.take().unwrap();
        register(&state, cid, &stdin);

        let input = json!({"command": "echo hi"});
        assert!(set_permission_pending(
            &state, cid, "perm-1", "Bash", &input
        ));
        let shown = state
            .active_streams
            .lock()
            .unwrap()
            .get(cid)
            .unwrap()
            .permission_request
            .clone()
            .expect("yêu cầu quyền phải hiện trên luồng");
        assert_eq!(shown.tool_name, "Bash");

        answer_permission(&state, cid, "perm-1", true, "")
            .await
            .expect("cho phép");
        assert!(
            answer_permission(&state, cid, "perm-1", true, "")
                .await
                .is_err(),
            "trả lời lần hai phải báo lỗi"
        );

        drop(stdin);
        clear_channel(&state, cid);
        let mut written = String::new();
        stdout.read_to_string(&mut written).await.unwrap();
        let _ = child.wait().await;
        let v: Value = serde_json::from_str(written.trim()).expect("json");
        assert_eq!(v["response"]["request_id"], "perm-1");
        assert_eq!(v["response"]["response"]["behavior"], "allow");
        assert_eq!(
            v["response"]["response"]["updatedInput"]["command"],
            "echo hi"
        );
        assert!(state
            .active_streams
            .lock()
            .unwrap()
            .get(cid)
            .unwrap()
            .permission_request
            .is_none());
    }

    #[test]
    fn plan_allow_line_switches_session_to_default_mode() {
        let line = plan_allow_line("plan-1", &json!({"plan": "# Kế hoạch"}));
        let v: Value = serde_json::from_str(line.trim()).unwrap();
        assert_eq!(v["response"]["response"]["behavior"], "allow");
        assert_eq!(
            v["response"]["response"]["updatedInput"]["plan"],
            "# Kế hoạch"
        );
        let perm = &v["response"]["response"]["updatedPermissions"][0];
        assert_eq!(perm["type"], "setMode");
        assert_eq!(perm["mode"], "default");
        assert_eq!(perm["destination"], "session");
    }

    fn stream_has_permission(state: &AppState, cid: &str) -> bool {
        state
            .active_streams
            .lock()
            .map(|s| s.get(cid).is_some_and(|x| x.permission_request.is_some()))
            .unwrap_or(false)
    }

    #[tokio::test]
    async fn unregister_clears_stream_permission_card() {
        // Tiến trình thoát khi đang chờ duyệt: gỡ kênh thì thẻ duyệt cũ không được còn trên stream
        let cid = "cid-unreg";
        let state = test_state(cid, false);
        let mut child = Command::new("cat")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .expect("spawn cat");
        let stdin: SharedStdin =
            Arc::new(tokio::sync::Mutex::new(Some(child.stdin.take().unwrap())));
        register(&state, cid, &stdin);
        assert!(set_permission_pending(
            &state,
            cid,
            "plan-unreg",
            PLAN_TOOL,
            &json!({"plan": "# Kế hoạch"}),
        ));
        assert!(stream_has_permission(&state, cid));

        unregister(&state, cid, &stdin);

        assert!(!has_permission_pending(&state, cid));
        assert!(!stream_has_permission(&state, cid));
        let _ = child.kill().await;
    }

    #[tokio::test]
    async fn approve_write_failure_keeps_plan_pending_for_retry() {
        // Luồng đã đóng nên ghi quyết định thất bại: kế hoạch vẫn phải chờ duyệt, không bị mất
        let cid = "cid-restore";
        let state = test_state(cid, true);
        let stdin: SharedStdin = Arc::new(tokio::sync::Mutex::new(None));
        register(&state, cid, &stdin);
        assert!(set_permission_pending(
            &state,
            cid,
            "plan-restore",
            PLAN_TOOL,
            &json!({"plan": "# Kế hoạch"}),
        ));

        let result = answer_plan(&state, cid, "plan-restore", PlanAnswer::Approve).await;

        assert!(result.is_err());
        assert!(has_permission_pending(&state, cid));
        assert!(stream_has_permission(&state, cid));
    }

    /// Kênh có một yêu cầu `ExitPlanMode` đang chờ, stdin là `cat` để đọc lại dòng đã ghi
    async fn plan_channel(cid: &str, rid: &str) -> (AppState, Child, SharedStdin) {
        let state = test_state(cid, true);
        let mut child = Command::new("cat")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .expect("spawn cat");
        let stdin: SharedStdin =
            Arc::new(tokio::sync::Mutex::new(Some(child.stdin.take().unwrap())));
        register(&state, cid, &stdin);
        assert!(set_permission_pending(
            &state,
            cid,
            rid,
            PLAN_TOOL,
            &json!({"plan": "# Kế hoạch\n- bước 1"}),
        ));
        (state, child, stdin)
    }

    /// Gỡ kênh (giữ thêm bản stdin trong map sẽ làm `cat` không bao giờ thoát), rồi đọc dòng đã ghi.
    /// Có timeout để test lỗi không treo.
    async fn read_written(
        state: &AppState,
        cid: &str,
        mut child: Child,
        stdin: SharedStdin,
    ) -> Value {
        use tokio::io::AsyncReadExt;
        let mut stdout = child.stdout.take().unwrap();
        clear_channel(state, cid);
        drop(stdin);
        let mut written = String::new();
        tokio::time::timeout(
            std::time::Duration::from_secs(5),
            stdout.read_to_string(&mut written),
        )
        .await
        .expect("cat phải thoát sau khi đóng stdin")
        .unwrap();
        let _ = child.wait().await;
        serde_json::from_str(written.lines().next().unwrap()).expect("json")
    }

    #[tokio::test]
    async fn plan_approve_allows_in_same_process() {
        let cid = "cid-plan-ok";
        let (state, child, stdin) = plan_channel(cid, "plan-ok").await;
        answer_plan(&state, cid, "plan-ok", PlanAnswer::Approve)
            .await
            .expect("duyệt");
        assert!(
            answer_plan(&state, cid, "plan-ok", PlanAnswer::Approve)
                .await
                .is_err(),
            "trả lời lần hai phải báo lỗi"
        );
        let v = read_written(&state, cid, child, stdin).await;
        assert_eq!(v["response"]["request_id"], "plan-ok");
        assert_eq!(v["response"]["response"]["behavior"], "allow");
        assert_eq!(
            v["response"]["response"]["updatedPermissions"][0]["mode"],
            "default"
        );
        assert!(state
            .active_streams
            .lock()
            .unwrap()
            .get(cid)
            .unwrap()
            .permission_request
            .is_none());
    }

    #[tokio::test]
    async fn plan_feedback_keeps_planning_with_comments() {
        let cid = "cid-plan-fb";
        let (state, child, stdin) = plan_channel(cid, "plan-fb").await;
        answer_plan(
            &state,
            cid,
            "plan-fb",
            PlanAnswer::Stay("  Thêm bước kiểm thử  ".to_string()),
        )
        .await
        .expect("góp ý");
        let v = read_written(&state, cid, child, stdin).await;
        assert_eq!(v["response"]["response"]["behavior"], "deny");
        let message = v["response"]["response"]["message"].as_str().unwrap();
        assert!(message.starts_with(PLAN_STAY_MESSAGE));
        assert!(message.ends_with("Comments on the plan:\nThêm bước kiểm thử"));
    }

    #[tokio::test]
    async fn plan_request_for_other_tool_is_not_answered_as_plan() {
        let cid = "cid-plan-other";
        let state = test_state(cid, true);
        let mut child = Command::new("cat")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .expect("spawn cat");
        let stdin: SharedStdin =
            Arc::new(tokio::sync::Mutex::new(Some(child.stdin.take().unwrap())));
        register(&state, cid, &stdin);
        assert!(set_permission_pending(
            &state,
            cid,
            "bash-1",
            "Bash",
            &json!({})
        ));
        assert!(answer_plan(&state, cid, "bash-1", PlanAnswer::Approve)
            .await
            .is_err());
        // Yêu cầu Bash vẫn đang chờ, trả lời bằng đường quyền thường được
        answer_permission(&state, cid, "bash-1", true, "")
            .await
            .expect("quyền thường vẫn trả lời được");
        let _ = read_written(&state, cid, child, stdin).await;
    }

    #[tokio::test]
    async fn plan_cancel_denies_with_cancel_reason() {
        let cid = "cid-plan-cancel";
        let (state, child, stdin) = plan_channel(cid, "plan-cancel").await;
        answer_plan(&state, cid, "plan-cancel", PlanAnswer::Cancel)
            .await
            .expect("hủy");
        let v = read_written(&state, cid, child, stdin).await;
        assert_eq!(v["response"]["request_id"], "plan-cancel");
        assert_eq!(v["response"]["response"]["behavior"], "deny");
        assert_eq!(v["response"]["response"]["message"], PLAN_CANCEL_MESSAGE);
    }

    #[tokio::test]
    async fn new_message_cancels_pending_plan_with_interrupt() {
        let cid = "cid-plan-new-msg";
        let (state, child, stdin) = plan_channel(cid, "plan-new").await;
        assert!(cancel_plan_for_new_message(&state, cid).await);
        // Thẻ duyệt biến mất khỏi stream và kênh không còn yêu cầu chờ
        assert!(!has_permission_pending(&state, cid));
        let on_stream = state
            .active_streams
            .lock()
            .unwrap()
            .get(cid)
            .and_then(|s| s.permission_request.clone());
        assert!(on_stream.is_none());
        let v = read_written(&state, cid, child, stdin).await;
        assert_eq!(v["response"]["request_id"], "plan-new");
        assert_eq!(v["response"]["response"]["behavior"], "deny");
        assert_eq!(v["response"]["response"]["interrupt"], true);
        assert_eq!(v["response"]["response"]["message"], PLAN_REPLACED_MESSAGE);
    }

    #[tokio::test]
    async fn new_message_leaves_non_plan_permission_alone() {
        let cid = "cid-plan-new-bash";
        let (state, child, stdin) = plan_channel(cid, "plan-x").await;
        assert!(set_permission_pending(
            &state,
            cid,
            "bash-9",
            "Bash",
            &json!({})
        ));
        assert!(!cancel_plan_for_new_message(&state, cid).await);
        assert!(has_permission_pending(&state, cid));
        answer_permission(&state, cid, "bash-9", true, "")
            .await
            .expect("quyền thường vẫn trả lời được");
        let _ = read_written(&state, cid, child, stdin).await;
    }

    #[tokio::test]
    async fn new_message_without_pending_plan_is_noop() {
        let state = test_state("cid-none", false);
        assert!(!cancel_plan_for_new_message(&state, "cid-none").await);
    }

    #[tokio::test]
    async fn plan_stay_without_comments_denies_with_stay_reason_only() {
        let cid = "cid-plan-stay";
        let (state, child, stdin) = plan_channel(cid, "plan-stay").await;
        answer_plan(
            &state,
            cid,
            "plan-stay",
            PlanAnswer::Stay("   ".to_string()),
        )
        .await
        .expect("ở lại plan mode");
        let v = read_written(&state, cid, child, stdin).await;
        assert_eq!(v["response"]["response"]["behavior"], "deny");
        assert_eq!(v["response"]["response"]["message"], PLAN_STAY_MESSAGE);
    }

    #[tokio::test]
    async fn plan_wrong_request_id_keeps_pending_plan() {
        let cid = "cid-plan-wrong";
        let (state, child, stdin) = plan_channel(cid, "plan-real").await;
        let err = answer_plan(&state, cid, "plan-other", PlanAnswer::Approve)
            .await
            .expect_err("sai request id phải báo lỗi");
        assert!(err.contains("không khớp"), "lỗi: {err}");
        // Kế hoạch thật vẫn đang chờ: duyệt đúng id vẫn được
        answer_plan(&state, cid, "plan-real", PlanAnswer::Approve)
            .await
            .expect("duyệt đúng id sau khi sai id");
        let v = read_written(&state, cid, child, stdin).await;
        assert_eq!(v["response"]["request_id"], "plan-real");
        assert_eq!(v["response"]["response"]["behavior"], "allow");
    }

    #[tokio::test]
    async fn plan_answer_without_channel_is_an_error() {
        let state = test_state("cid-plan-none", true);
        let err = answer_plan(&state, "cid-plan-none", "plan-x", PlanAnswer::Approve)
            .await
            .expect_err("không có kênh phải báo lỗi");
        assert!(
            err.contains("Không có kế hoạch đang chờ duyệt"),
            "lỗi: {err}"
        );
    }

    #[tokio::test]
    async fn plan_answered_twice_second_is_rejected() {
        let cid = "cid-plan-twice";
        let (state, child, stdin) = plan_channel(cid, "plan-twice").await;
        answer_plan(&state, cid, "plan-twice", PlanAnswer::Cancel)
            .await
            .expect("lần đầu");
        assert!(
            answer_plan(&state, cid, "plan-twice", PlanAnswer::Approve)
                .await
                .is_err(),
            "lần hai phải báo lỗi, không ghi thêm dòng"
        );
        let v = read_written(&state, cid, child, stdin).await;
        assert_eq!(v["response"]["response"]["behavior"], "deny");
    }

    #[tokio::test]
    async fn permission_without_channel_is_not_pending() {
        let state = test_state("cid-none", true);
        assert!(!set_permission_pending(
            &state,
            "cid-none",
            "perm-9",
            "Bash",
            &json!({})
        ));
    }
}
