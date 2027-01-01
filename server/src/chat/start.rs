use super::agy_cascade;
use super::claude_session;
use super::codex_session;
use super::*;
use crate::models::ChatImage;
use attachments::{PreparedFile, PreparedImage};
use tokio::io::AsyncWriteExt;

/// Câu mặc định khi người dùng chỉ gửi ảnh mà không gõ chữ (để lượt chat luôn có nội dung trong lịch sử)
const DEFAULT_IMAGE_PROMPT: &str = "Hãy mô tả các ảnh đính kèm.";
/// Câu mặc định khi người dùng chỉ gửi tệp (không phải ảnh)
const DEFAULT_FILE_PROMPT: &str = "Hãy đọc các tệp đính kèm.";
/// Câu mặc định khi chỉ có ảnh và tệp, không có chữ
const DEFAULT_MIXED_PROMPT: &str = "Hãy mô tả các ảnh và đọc các tệp đính kèm.";

/// Câu mặc định cho tin không có chữ, theo loại đính kèm
fn default_attachment_prompt(images: &[PreparedImage], files: &[PreparedFile]) -> &'static str {
    match (images.is_empty(), files.is_empty()) {
        (false, false) => DEFAULT_MIXED_PROMPT,
        (true, false) => DEFAULT_FILE_PROMPT,
        _ => DEFAULT_IMAGE_PROMPT,
    }
}
/// Lượt chat agy đi qua hub (RPC Cascade) khi hub đang chạy, không chọn agent riêng. Lệnh shell của lượt hub
/// chạy không sandbox (`send_cascade_config`). Đặt `false` để quay về `agy acp --dangerously-skip-permissions`.
const AGY_CHAT_VIA_HUB: bool = true;

/// Tài khoản do client chọn khi bắt đầu conversation (`agyAccountId` / `cliAccountId` hoặc hậu tố `@id`).
/// Rỗng hoặc thiếu = không yêu cầu gì (conversation cũ giữ tài khoản đã gắn, conversation mới dùng Main).
fn requested_agy_account(req: &ChatSendRequest) -> Option<String> {
    req.agy_account_id
        .as_deref()
        .map(str::trim)
        .filter(|id| !id.is_empty())
        .map(str::to_string)
}

/// Kiểm tra tài khoản Claude/Codex sandbox tồn tại trong DB và đã đăng nhập trước khi khởi chạy lượt.
/// Main (`None`) trả `Ok(None)` ngay. Thiếu tài khoản hoặc chưa đăng nhập trả lỗi tiếng Việt, KHÔNG rơi về Main.
async fn verify_cli_account_ready(
    kind: crate::cli_sandbox::CliKind,
    account: Option<String>,
) -> Result<Option<String>, String> {
    let Some(id) = account else {
        return Ok(None);
    };
    let lookup_id = id.clone();
    let label = tokio::task::spawn_blocking(move || {
        crate::infra::store::get_cli_sandbox_account(kind.provider_key(), &lookup_id)
            .map_err(|e| {
                format!(
                    "Không kiểm tra được tài khoản {} sandbox '{lookup_id}': {e}",
                    cli_provider_display_name(kind)
                )
            })
            .and_then(|row| match row {
                Some(r) => Ok(if r.label.trim().is_empty() {
                    lookup_id.clone()
                } else {
                    r.label
                }),
                None => Err(cli_account_not_found_error(kind, &lookup_id)),
            })
    })
    .await
    .map_err(|e| format!("Lỗi nội bộ khi kiểm tra tài khoản sandbox: {e}"))??;

    let logged_in = match kind {
        crate::cli_sandbox::CliKind::Claude => {
            let check_id = id.clone();
            tokio::task::spawn_blocking(move || {
                crate::claude_auth::cli_auth_status_for(Some(&check_id)).map(|info| info.logged_in)
            })
            .await
            .map_err(|e| format!("Lỗi nội bộ khi kiểm tra đăng nhập Claude sandbox: {e}"))??
        }
        crate::cli_sandbox::CliKind::Codex => {
            if crate::codex::is_account_running(Some(&id))
                && crate::codex_auth::current_for(Some(&id)).logged_in
            {
                true
            } else {
                let ev = crate::codex_auth::status_for(Some(&id)).await;
                if ev.logged_in {
                    true
                } else if ev.phase == "failed" && !ev.error.is_empty() {
                    return Err(ev.error);
                } else {
                    false
                }
            }
        }
    };
    if !logged_in {
        return Err(cli_account_not_logged_in_error(kind, &label));
    }
    Ok(Some(id))
}

/// Lỗi khi thiếu công cụ (agy, claude): trả về ngay, client hiển thị và hướng dẫn chọn đường dẫn
fn tool_missing_response(req: &ChatSendRequest, error: String) -> ChatSendResponse {
    ChatSendResponse {
        ok: false,
        conversation_id: req.conversation_id.clone(),
        project_path: req.project_path.clone(),
        error,
        source: String::new(),
        delivery: String::new(),
    }
}

/// Kiểm tra và lưu đính kèm (ảnh và tệp) ngoài luồng async (giải mã/thu nhỏ ảnh, ghi tệp tốn thời gian)
async fn prepare_attachments_blocking(
    items: Vec<ChatImage>,
) -> Result<(Vec<PreparedImage>, Vec<PreparedFile>), String> {
    if items.is_empty() {
        return Ok((Vec::new(), Vec::new()));
    }
    match tokio::task::spawn_blocking(move || attachments::prepare_attachments(&items)).await {
        Ok(result) => result,
        Err(e) => Err(format!("Lỗi xử lý đính kèm: {e}")),
    }
}

/// Script đồng bộ session của Antigravity IDE, nhúng vào binary: không phụ thuộc vị trí repo khi cài .deb
const SYNC_IDE_SCRIPT: &str = include_str!("../../scripts/sync_antigravity_ide.py");

/// Xếp tin vào hàng follow-up khi lượt của cuộc hội thoại đang chạy và không chèn được vào lượt đó.
/// Tin được gửi thành lượt mới khi lượt hiện tại kết thúc (`queue::drain_follow_up`).
fn enqueue_follow_up(
    req: ChatSendRequest,
    cid: &str,
    project_path: &str,
    provider: Provider,
) -> ChatSendResponse {
    let waiting = queue::push_follow_up(cid, req);
    eprintln!("[CHAT_QUEUE] conv='{cid}' xếp hàng follow-up (đang chờ {waiting})");
    ChatSendResponse {
        ok: true,
        conversation_id: cid.to_string(),
        project_path: project_path.to_string(),
        error: String::new(),
        source: provider_source(provider).to_string(),
        delivery: queue::DELIVERY_FOLLOW_UP.to_string(),
    }
}

/// Chạy script đồng bộ session của Antigravity IDE (chỉ dùng cho provider agy).
/// Script đưa vào `python3 -` qua stdin. Không có python3 thì bỏ qua (tùy chọn).
pub(super) fn spawn_agy_sync(cid: String, delay_ms: u64) {
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(delay_ms)).await;
        let Some(python) = crate::infra::tools::resolve("python3") else {
            return;
        };
        let Ok(mut child) = Command::new(python)
            .arg("-")
            .arg(&cid)
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .kill_on_drop(true)
            .spawn()
        else {
            return;
        };
        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(SYNC_IDE_SCRIPT.as_bytes()).await;
        }
        let _ = child.wait().await;
    });
}

/// Gửi một lượt chat tới backend tương ứng với model đã chọn:
/// - `claude-cli:<alias>` → Claude Code CLI, tiếp tục session bằng `--resume`
/// - `agy:<model>` → Antigravity CLI (`agy`)
/// Xử lý `control_request` của Claude CLI. Với `AskUserQuestion` thì ghi nhận câu hỏi và chờ người dùng
/// trả lời qua tin nhắn tiếp theo (xem `claude_channel::try_answer`). Các tool khác cần quyền bị từ chối:
/// máy chủ không có người duyệt, và tiến trình không được treo chờ.
/// Trả về `true` khi yêu cầu là câu hỏi của người dùng (đang chờ đáp án).
/// Quyết định có tự cho phép quyền dùng tool này không: chỉ khi toàn quyền, và không phải duyệt kế hoạch
/// (`ExitPlanMode` là tương tác với người, không phải quyền). Hàm thuần, có test.
pub(super) fn auto_allows_tool(tool: &str, full_access: bool) -> bool {
    full_access && tool != PLAN_TOOL
}

pub(super) async fn handle_claude_control(
    state: &AppState,
    stdin: &SharedStdin,
    cid: &str,
    map: &Value,
) -> bool {
    let request_id = map
        .get("request_id")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let request = map.get("request").cloned().unwrap_or(Value::Null);
    if request.get("subtype").and_then(|v| v.as_str()) != Some("can_use_tool") {
        let mut line = json!({
            "type": "control_response",
            "response": {"subtype": "error", "request_id": request_id, "error": "Máy chủ không hỗ trợ yêu cầu này"},
        })
        .to_string();
        line.push('\n');
        let _ = write_line(stdin, &line).await;
        return false;
    }
    let tool = request
        .get("tool_name")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let input = request.get("input").cloned().unwrap_or(Value::Null);
    if tool == ASK_USER_TOOL && !cid.is_empty() {
        // Đăng ký lại kênh trước khi đặt câu hỏi: lượt dùng lại tiến trình (hoặc sau khi dừng)
        // có thể đã xóa kênh, khi đó set_pending bỏ qua và câu hỏi không hiện trên app lẫn Telegram.
        let had_channel = crate::chat::claude_channel::exists(state, cid);
        eprintln!(
            "[CLAUDE_CHANNEL] AskUserQuestion conv='{cid}' request={request_id} kênh_có_sẵn={had_channel}"
        );
        crate::chat::claude_channel::register(state, cid, stdin);
        set_pending(state, cid, &request_id, &input);
        return true;
    }
    // Toàn quyền: quyền dùng tool được cho phép ngay, không chờ người dùng (như extension Claude Code khi bypass).
    // Chỉ áp dụng cho quyền dùng tool. `ExitPlanMode` (duyệt kế hoạch) vẫn chờ người dùng như trước.
    if auto_allows_tool(tool, claude_full_access()) {
        eprintln!("[CLAUDE_PERMISSION] conv='{cid}' tool={tool} request={request_id} toàn quyền: cho phép ngay");
        let line = crate::chat::claude_channel::allow_line(&request_id, &input);
        if let Err(e) = write_line(stdin, &line).await {
            eprintln!("[CLAUDE_PERMISSION] conv='{cid}' tool={tool} không gửi được cho phép: {e}");
        }
        return false;
    }
    // Tool khác cần quyền: hỏi người dùng cho phép hoặc từ chối, như extension Claude Code. Chưa có kênh
    // của conversation thì không có chỗ để hỏi, nên từ chối.
    let registered =
        !cid.is_empty() && set_permission_pending(state, cid, &request_id, tool, &input);
    eprintln!(
        "[CLAUDE_PERMISSION] conv='{cid}' tool={tool} request={request_id} đã_ghi_nhận={registered}"
    );
    if registered {
        return false;
    }
    let message = "Máy chủ không cho phép tool này trong lượt chat.";
    let _ = write_line(stdin, &deny_line(&request_id, message)).await;
    false
}

/// Lỗi trả về khi cùng mã tin nhắn được dùng cho nội dung khác
pub const ERR_CLIENT_ID_CONFLICT: &str =
    "Mã tin nhắn này đã được dùng cho một nội dung khác. Hãy gửi tin mới với mã mới.";
/// Lỗi khi không ghi được khóa chống gửi lặp: chưa có lượt nào chạy
pub const ERR_CLAIM_UNAVAILABLE: &str =
    "Không ghi được khóa chống gửi lặp nên tin chưa được gửi. Thử lại sau.";
/// Lỗi khi không xác định được lượt đã chạy hay chưa: không tự chạy lại
pub const ERR_OUTCOME_UNKNOWN: &str =
    "Chưa xác định được trạng thái gửi. Hãy kiểm tra lại, không gửi lại tự động.";
/// Tiền tố của lỗi từ một bước gửi có thể đã được provider nhận (hết thời gian, mất kết nối giữa chừng).
/// Gặp tiền tố này thì không thử đường khác (tránh chạy hai lần) và mã tin nhắn chuyển sang `unknown`.
pub(crate) const AMBIGUOUS_SEND_TAG: &str = "\u{1}unknown-outcome\u{1}";

/// Bỏ tiền tố `AMBIGUOUS_SEND_TAG` khỏi lỗi hiển thị
pub(crate) fn strip_ambiguous_tag(error: &str) -> &str {
    error.strip_prefix(AMBIGUOUS_SEND_TAG).unwrap_or(error)
}

/// Lỗi từ một bước gửi có thể đã được provider nhận
pub(crate) fn ambiguous_error(message: impl AsRef<str>) -> String {
    format!("{AMBIGUOUS_SEND_TAG}{}", message.as_ref())
}

/// Dấu nhận biết nội dung của một lượt gửi (sha256) và dấu của riêng phần chữ (để gắn mã với bước người dùng).
/// Gồm đích (conversation), chữ, model, agent, PM mode và ảnh; không gồm đường dẫn project (server có thể
/// điền khi trống) và `clientMessageId`.
pub(crate) fn send_fingerprint(
    conversation_id: &str,
    prompt: &str,
    model: &str,
    agent_name: &str,
    pm_mode: bool,
    images: &[ChatImage],
) -> (String, String) {
    use sha2::{Digest, Sha256};
    let mut hasher = Sha256::new();
    for part in [
        conversation_id.trim(),
        prompt.trim(),
        model.trim(),
        agent_name.trim(),
    ] {
        hasher.update((part.len() as u64).to_le_bytes());
        hasher.update(part.as_bytes());
    }
    hasher.update([u8::from(pm_mode)]);
    hasher.update((images.len() as u64).to_le_bytes());
    for image in images {
        hasher.update(Sha256::digest(image.data_base64.as_bytes()));
    }
    let digest = hex::encode(Sha256::digest(prompt.trim().as_bytes()));
    (hex::encode(hasher.finalize()), digest)
}

/// Như `send_fingerprint`, tính ngoài luồng async khi có ảnh (băm nhiều MB)
pub(crate) async fn send_fingerprint_async(
    conversation_id: &str,
    prompt: &str,
    model: &str,
    agent_name: &str,
    pm_mode: bool,
    images: &[ChatImage],
) -> (String, String) {
    if images.is_empty() {
        return send_fingerprint(conversation_id, prompt, model, agent_name, pm_mode, &[]);
    }
    let (conversation_id, prompt, model, agent_name, images) = (
        conversation_id.to_string(),
        prompt.to_string(),
        model.to_string(),
        agent_name.to_string(),
        images.to_vec(),
    );
    tokio::task::spawn_blocking(move || {
        send_fingerprint(
            &conversation_id,
            &prompt,
            &model,
            &agent_name,
            pm_mode,
            &images,
        )
    })
    .await
    .unwrap_or_default()
}

fn send_failure(conversation_id: &str, project_path: &str, error: &str) -> ChatSendResponse {
    ChatSendResponse {
        ok: false,
        conversation_id: conversation_id.to_string(),
        project_path: project_path.to_string(),
        error: error.to_string(),
        source: String::new(),
        delivery: String::new(),
    }
}

/// Đăng ký mã tin nhắn trước khi khởi chạy. `Ok(())`: được phép chạy. `Err(res)`: trả `res` ngay và KHÔNG chạy
/// (trùng mã, xung đột nội dung, chưa rõ kết quả lần trước, hoặc không ghi được DB).
pub(crate) async fn claim_send(
    client_id: &str,
    conversation_id: &str,
    project_path: &str,
    fingerprint: String,
    prompt_digest: String,
) -> Result<(), ChatSendResponse> {
    use crate::infra::store::{self, ClaimRequest};
    let id = client_id.to_string();
    let conv = conversation_id.to_string();
    let claim = tokio::task::spawn_blocking(move || {
        store::claim_client_message(&ClaimRequest {
            client_id: &id,
            conversation_id: &conv,
            fingerprint: &fingerprint,
            prompt_digest: &prompt_digest,
        })
    })
    .await
    .unwrap_or_else(|e| Err(format!("lỗi nội bộ: {e}")));
    claim_to_result(client_id, conversation_id, project_path, claim)
}

/// Đổi kết quả đăng ký thành quyết định: `Ok(())` được chạy, `Err(res)` trả `res` và không chạy. Hàm thuần.
pub(crate) fn claim_to_result(
    client_id: &str,
    conversation_id: &str,
    project_path: &str,
    claim: Result<crate::infra::store::ClaimOutcome, String>,
) -> Result<(), ChatSendResponse> {
    use crate::infra::store::{self, ClaimOutcome};
    match claim {
        Err(e) => {
            eprintln!("[CHAT_SEND] không đăng ký được mã tin nhắn {client_id}: {e}");
            Err(send_failure(
                conversation_id,
                project_path,
                ERR_CLAIM_UNAVAILABLE,
            ))
        }
        Ok(ClaimOutcome::Fresh | ClaimOutcome::Retry) => Ok(()),
        Ok(ClaimOutcome::Conflict(_)) => {
            eprintln!("[CHAT_SEND] mã tin nhắn {client_id} bị dùng cho nội dung khác");
            Err(send_failure(
                conversation_id,
                project_path,
                ERR_CLIENT_ID_CONFLICT,
            ))
        }
        Ok(ClaimOutcome::Existing(row)) => {
            eprintln!(
                "[CHAT_SEND] tin nhắn {client_id} đã được nhận trước đó ({}), không chạy lượt mới",
                row.effective_status(store::process_boot_id())
            );
            Err(replay_response(conversation_id, project_path, &row))
        }
    }
}

/// Phản hồi cho lần gửi lại một mã đã có: trả kết quả đã lưu, không khởi chạy gì
fn replay_response(
    conversation_id: &str,
    project_path: &str,
    row: &crate::infra::store::ClientMessageRecord,
) -> ChatSendResponse {
    use crate::infra::store::{process_boot_id, CLIENT_MSG_ACCEPTED, CLIENT_MSG_PENDING};
    let status = row.effective_status(process_boot_id());
    let known = status == CLIENT_MSG_ACCEPTED || status == CLIENT_MSG_PENDING;
    ChatSendResponse {
        ok: known,
        conversation_id: if row.conversation_id.is_empty() {
            conversation_id.to_string()
        } else {
            row.conversation_id.clone()
        },
        project_path: if row.project_path.is_empty() {
            project_path.to_string()
        } else {
            row.project_path.clone()
        },
        error: if known {
            String::new()
        } else {
            ERR_OUTCOME_UNKNOWN.to_string()
        },
        source: row.source.clone(),
        delivery: row.delivery.clone(),
    }
}

/// Kết quả khởi chạy cần ghi vào mã tin nhắn
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum SendSettlement {
    Accepted,
    Failed,
    Unknown,
}

/// Phân loại kết quả khởi chạy. Lỗi mang `AMBIGUOUS_SEND_TAG` là chưa rõ lượt đã chạy chưa (không được chạy lại).
pub(crate) fn classify_send(res: &ChatSendResponse) -> SendSettlement {
    if res.error.starts_with(AMBIGUOUS_SEND_TAG) {
        SendSettlement::Unknown
    } else if res.ok {
        SendSettlement::Accepted
    } else {
        SendSettlement::Failed
    }
}

/// Chốt kết quả khởi chạy vào mã tin nhắn và trả phản hồi (đã bỏ tiền tố lỗi nội bộ) cho người gọi
pub(crate) fn settle_send(client_id: &str, mut res: ChatSendResponse) -> ChatSendResponse {
    use crate::infra::store;
    match classify_send(&res) {
        SendSettlement::Unknown => {
            res.error = strip_ambiguous_tag(&res.error).to_string();
            store::client_message_unknown(client_id, &res.error);
        }
        SendSettlement::Accepted => store::client_message_accepted(
            client_id,
            &res.conversation_id,
            &res.source,
            &res.delivery,
            &res.project_path,
        ),
        SendSettlement::Failed => store::client_message_failed(client_id, &res.error),
    }
    res
}

async fn start_chat_turn_internal(
    state: AppState,
    req: ChatSendRequest,
    attempt: u32,
    delegated_root: Option<String>,
) -> ChatSendResponse {
    // Lượt tự gửi lại (attempt > 0) và tin không có mã không qua khử trùng
    let client_id = req
        .client_message_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .filter(|_| attempt == 0)
        .map(str::to_string);
    let Some(client_id) = client_id else {
        return launch_turn(state, req, attempt, delegated_root).await;
    };
    // Lượt bàn giao nội bộ (`handoff:`) đã được khử trùng theo mã gốc ở `handoff`; nội dung của nó (có phần
    // tóm tắt ngữ cảnh) đổi theo từng lần gửi nên không so nội dung ở đây
    let (fingerprint, prompt_digest) = if client_id.starts_with(super::handoff::CLIENT_PREFIX) {
        let (_, digest) = send_fingerprint(&req.conversation_id, &req.prompt, "", "", false, &[]);
        (String::new(), digest)
    } else {
        send_fingerprint_async(
            &req.conversation_id,
            &req.prompt,
            &req.model,
            &req.agent_name,
            req.pm_mode,
            &req.images,
        )
        .await
    };
    if let Err(res) = claim_send(
        &client_id,
        req.conversation_id.trim(),
        req.project_path.trim(),
        fingerprint,
        prompt_digest,
    )
    .await
    {
        return res;
    }
    // Chạy trong task riêng: nếu người gọi bỏ chờ (HTTP bị ngắt, hết thời gian) thì việc khởi chạy vẫn chạy
    // tới cùng và chốt kết quả vào mã tin nhắn, thay vì bị hủy giữa chừng và để lại trạng thái chưa rõ
    let conversation_id = req.conversation_id.trim().to_string();
    let project_path = req.project_path.trim().to_string();
    let id = client_id.clone();
    let task = tokio::spawn(async move {
        let res = launch_turn(state, req, attempt, delegated_root).await;
        settle_send(&id, res)
    });
    match task.await {
        Ok(res) => res,
        Err(e) => {
            eprintln!("[CHAT_SEND] lượt gửi {client_id} bị lỗi nội bộ: {e}");
            crate::infra::store::client_message_unknown(
                &client_id,
                "lỗi nội bộ khi khởi chạy lượt",
            );
            send_failure(&conversation_id, &project_path, ERR_OUTCOME_UNKNOWN)
        }
    }
}

pub async fn start_chat_turn(state: AppState, req: ChatSendRequest) -> ChatSendResponse {
    start_chat_turn_internal(state, req, 0, None).await
}

/// Gửi lượt cho một sub-agent được giao việc (`delegated_tasks`), gắn `delegated_root` ngay khi
/// biết `cid` để không bao giờ rò rỉ ra sidebar.
pub(crate) async fn start_chat_turn_delegated(
    state: AppState,
    req: ChatSendRequest,
    delegated_root: String,
) -> ChatSendResponse {
    start_chat_turn_internal(state, req, 0, Some(delegated_root)).await
}

/// Gửi một lượt chat. `attempt` = 0 khi người dùng gửi; > 0 khi hệ thống tự gửi lại sau rate limit.
pub async fn start_chat_turn_attempt(
    state: AppState,
    req: ChatSendRequest,
    attempt: u32,
) -> ChatSendResponse {
    start_chat_turn_internal(state, req, attempt, None).await
}

/// Gửi tin đã được nhận từ trước (hàng follow-up): không đăng ký lại mã tin nhắn, vì mã đó đã ở trạng thái
/// `accepted` và đăng ký lại sẽ bị coi là gửi trùng.
pub(super) async fn start_chat_turn_queued(
    state: AppState,
    req: ChatSendRequest,
) -> ChatSendResponse {
    launch_turn(state, req, 0, None).await
}

async fn launch_turn(
    state: AppState,
    mut req: ChatSendRequest,
    attempt: u32,
    delegated_root: Option<String>,
) -> ChatSendResponse {
    // Model của điều phối có dạng `<provider>:<model>@<tài khoản>`: tách tài khoản ra khỏi tên model
    super::provider::normalize_account_model(&mut req);
    let mut request_snapshot = req.clone();
    let trimmed_prompt = req.prompt.trim().to_string();
    let images_in = std::mem::take(&mut req.images);
    if trimmed_prompt.is_empty() && images_in.is_empty() {
        return ChatSendResponse {
            ok: false,
            conversation_id: req.conversation_id,
            project_path: req.project_path,
            error: "Nội dung tin nhắn trống".to_string(),
            source: String::new(),
            delivery: String::new(),
        };
    }
    // Chuẩn bị đính kèm trước khi hủy lịch tự gửi lại: gửi lỗi thì lịch đang chờ vẫn giữ nguyên
    let (images, files) = match prepare_attachments_blocking(images_in).await {
        Ok(v) => v,
        Err(error) => {
            return ChatSendResponse {
                ok: false,
                conversation_id: req.conversation_id,
                project_path: req.project_path,
                error,
                source: String::new(),
                delivery: String::new(),
            };
        }
    };
    let user_text = if trimmed_prompt.is_empty() {
        default_attachment_prompt(&images, &files).to_string()
    } else {
        trimmed_prompt
    };
    // Lệnh `/mcp__<server>__<tool>` từ menu "/" của app: đổi thành yêu cầu rõ ràng để model dùng đúng tool
    let user_text = crate::mcp::expand_mcp_command(&user_text).unwrap_or(user_text);

    let effective_cwd = req.project_path.trim().to_string();
    if effective_cwd.is_empty() || !Path::new(&effective_cwd).exists() {
        return ChatSendResponse {
            ok: false,
            conversation_id: req.conversation_id,
            project_path: req.project_path,
            error: "Chưa chọn project hợp lệ cho lượt chat".to_string(),
            source: String::new(),
            delivery: String::new(),
        };
    }

    let clean_conv_id = req.conversation_id.trim().to_string();
    if req.model.trim().starts_with(OPENCODE_PREFIX) {
        let ctx = TurnCtx {
            state,
            pid: 0,
            cwd: effective_cwd,
            prompt: user_text,
            started_at: Utc::now().to_rfc3339(),
            model: req.model.trim().to_string(),
            request: request_snapshot,
            attempt,
            provider: TurnProvider::OpenCode,
            autonomous: false,
            delegated_root,
        };
        return opencode_session::send(ctx, images, files).await;
    }
    let (provider, model) = resolve_model(&req.model);
    // Claude: khi người dùng gửi phản hồi mới kiểm tra luồng stream — nếu luồng còn chạy và đang chờ
    // đáp án (AskUserQuestion) thì ghi đáp án vào luồng đó; nếu luồng đã dừng thì rơi xuống gửi như
    // một lượt user send chat mới (--resume).
    if provider == Provider::ClaudeCli && !clean_conv_id.is_empty() {
        // Đang chờ duyệt kế hoạch mà người dùng nhắn tin mới: hủy kế hoạch trước (stream đã `done` nên
        // `try_answer` bên dưới sẽ xóa kênh và tin mới bị ghi vào CLI đang chặn ở `can_use_tool`)
        cancel_plan_for_new_message(&state, &clean_conv_id).await;
        if try_answer(&state, &clean_conv_id, &user_text).await {
            return ChatSendResponse {
                ok: true,
                conversation_id: clean_conv_id,
                project_path: effective_cwd,
                error: String::new(),
                source: provider_source(provider).to_string(),
                delivery: String::new(),
            };
        }
    }
    // Codex: tin trả lời câu hỏi đang chờ (`requestUserInput`) của lượt đang chạy
    if provider == Provider::Codex
        && !clean_conv_id.is_empty()
        && codex_session::try_answer(&state, &clean_conv_id, &user_text)
    {
        return ChatSendResponse {
            ok: true,
            conversation_id: clean_conv_id,
            project_path: effective_cwd,
            error: String::new(),
            source: provider_source(provider).to_string(),
            delivery: String::new(),
        };
    }
    // Người dùng gửi tay thì lịch tự gửi lại đang chờ của conversation này không còn cần nữa
    if attempt == 0 && !clean_conv_id.is_empty() {
        crate::chat::retry::cancel(&state, &clean_conv_id);
    }
    let is_resume =
        !clean_conv_id.is_empty() && clean_conv_id != "new" && !clean_conv_id.starts_with("sim-");
    let resume_id = if is_resume {
        Some(clean_conv_id.as_str())
    } else {
        None
    };

    // Tài khoản agy của lượt: conversation cũ dùng tài khoản đã gắn (không đổi được giữa chừng), conversation
    // mới có thể chọn tài khoản sandbox lúc bắt đầu (`agyAccountId`). Main = không gắn gì, hành vi như cũ.
    let agy_account = if provider == Provider::Agy {
        let linked = if is_resume {
            crate::infra::store::get_conversation_agy_account(&clean_conv_id)
        } else {
            None
        };
        match resolve_turn_account(
            linked.as_deref(),
            requested_agy_account(&req).as_deref(),
            is_resume,
        ) {
            Ok(account) => account,
            Err(e) => return tool_missing_response(&req, e),
        }
    } else {
        crate::agy_account::AccountKey::Main
    };

    // Tài khoản CLI sandbox của lượt Claude/Codex: conversation cũ giữ tài khoản đã gắn trong
    // `conversation_cli_account`; mới dùng hậu tố `@id` hoặc `cliAccountId` (thiếu = Main).
    // Tài khoản không tồn tại hoặc chưa đăng nhập báo lỗi tiếng Việt, KHÔNG rơi về Main.
    let cli_account: Option<String> = match cli_kind_of(provider) {
        Some(kind) => {
            let linked = if is_resume {
                linked_cli_account_of(kind, &clean_conv_id)
            } else {
                None
            };
            let resolved = match resolve_turn_account_for(
                provider,
                linked.as_deref(),
                requested_agy_account(&req).as_deref(),
                is_resume,
            ) {
                Ok(account) => account,
                Err(e) => return tool_missing_response(&req, e),
            };
            match verify_cli_account_ready(kind, resolved).await {
                Ok(account) => account,
                Err(e) => return tool_missing_response(&req, e),
            }
        }
        None => None,
    };
    if let Some(acc) = cli_account.as_ref() {
        if request_snapshot
            .agy_account_id
            .as_deref()
            .map(str::trim)
            .is_none_or(str::is_empty)
        {
            request_snapshot.agy_account_id = Some(acc.clone());
        }
    }

    // Khối `[Tệp đính kèm]` (đường dẫn tuyệt đối trên máy chạy lượt) đi vào prompt của mọi provider:
    // Claude (text của dòng user), agy (ACP và hub), Codex (text của lượt, kể cả steer)
    let prompt_with_files = format!("{user_text}{}", attachments::file_block(&files));
    // Với cuộc hội thoại Claude mới ở PM Mode, cấp trước UUID (--session-id) để ngữ cảnh PM
    // ngay ở lượt đầu đã có `parentConversationId` thật (tránh model gửi kế hoạch với id "new").
    let pre_claude_sid = if provider == Provider::ClaudeCli && !is_resume && req.pm_mode {
        Some(uuid::Uuid::new_v4().to_string())
    } else {
        None
    };
    // Codex ở PM Mode, cuộc hội thoại mới: tạo thread trước trên đúng tài khoản để ngữ cảnh PM có id thật
    let pre_codex_tid = if provider == Provider::Codex && !is_resume && req.pm_mode {
        match codex_session::create_thread_for_account(
            &effective_cwd,
            &req.model,
            cli_account.clone(),
        )
        .await
        {
            Ok(tid) => {
                link_conversation_cli_account(
                    crate::cli_sandbox::CliKind::Codex,
                    cli_account.as_deref(),
                    &tid,
                );
                Some(tid)
            }
            Err(e) => {
                eprintln!("[CODEX] không tạo được thread PM trước lượt: {e}");
                None
            }
        }
    } else {
        None
    };
    let pm_conv_id = pre_claude_sid
        .as_deref()
        .or(pre_codex_tid.as_deref())
        .unwrap_or(&clean_conv_id);
    let (prompt_for_cli, pm_commit) = crate::delegation::maybe_inject_pm_context(
        pm_conv_id,
        &effective_cwd,
        &prompt_with_files,
        req.pm_mode,
        provider_source(provider),
    );

    // `stdin_payload`: nội dung gửi qua stdin (Claude stream-json khi có ảnh); None = không dùng stdin
    // Nội dung gửi qua ACP cho lượt agy (đã ghép ghi chú project và đường dẫn ảnh)
    let mut agy_prompt: Option<String> = None;
    let (bin, args, stdin_payload) = match provider {
        Provider::ClaudeCli => {
            let (plan_mode, body) = strip_plan_command(&prompt_for_cli);
            if body.is_empty() {
                return ChatSendResponse {
                    ok: false,
                    conversation_id: req.conversation_id,
                    project_path: req.project_path,
                    error: "Nhập nội dung kế hoạch sau /plan".to_string(),
                    source: String::new(),
                    delivery: String::new(),
                };
            }
            // Nội dung luôn gửi qua stdin (stream-json): stdin giữ mở để nhận đáp án cho câu hỏi
            let payload = Some(attachments::claude_stream_input_line(body, &images));
            let bin = match crate::claude::code::claude_bin() {
                Ok(bin) => bin,
                Err(e) => return tool_missing_response(&req, e),
            };
            let mut built_args = claude_args(
                &model,
                resume_id,
                &effective_cwd,
                plan_mode,
                claude_full_access(),
            );
            if let Some(sid) = pre_claude_sid.as_deref() {
                built_args.push("--session-id".to_string());
                built_args.push(sid.to_string());
            }
            (bin, built_args, payload)
        }
        Provider::Agy => {
            let bin = match agy_bin() {
                Ok(bin) => bin,
                Err(e) => return tool_missing_response(&req, e),
            };
            agy_prompt = Some(attachments::agy_prompt(&prompt_for_cli, &images));
            // Luôn toàn quyền: `agy acp --dangerously-skip-permissions` (agy không hỏi từng lệnh)
            (bin, agy_acp_args(req.agent_name.trim(), true), None)
        }
        // Codex đi qua `codex_session` (app-server), không có tiến trình theo lượt
        Provider::Codex => (String::new(), Vec::new(), None),
    };

    eprintln!(
        "[CHAT_SEND] provider={:?} bin={} conv='{}' model='{}' cwd='{}' images={} files={} prompt='{}'",
        provider,
        bin,
        clean_conv_id,
        model,
        effective_cwd,
        images.len(),
        files.len(),
        user_text
    );

    // Mã tin nhắn của app đã được đăng ký (khử trùng) ở `start_chat_turn_internal` trước khi vào đây;
    // ở đây chỉ còn dùng làm `clientUserMessageId` của Codex.
    let client_id = req
        .client_message_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);

    // Lượt của cuộc hội thoại đang chạy: tin mới đi theo một trong hai hàng đợi (xem `chat::queue`).
    // agy qua hub: chèn vào lượt hiện tại (hàng steer). agy qua ACP: xếp hàng follow-up, vì mở tiến trình
    // thứ hai sẽ chạy song song trên cùng cuộc hội thoại. Claude: chèn qua stdin ở nhánh `Busy` bên dưới,
    // còn không có tiến trình sống thì xếp hàng follow-up (nhánh `Spawn`).
    let streams = state
        .active_streams
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();
    // Chỉ tin luồng đang chạy trong bộ nhớ (không đọc `running_turns`: dòng sót sau lỗi sẽ khiến hàng follow-up không bao giờ được gửi)
    let running = is_resume
        && streams
            .values()
            .any(|s| s.is_running && s.conversation_id == clean_conv_id);
    if running && provider == Provider::Agy {
        let hub_client = if AGY_CHAT_VIA_HUB
            && matches!(req.agent_name.trim(), "" | "Coordinator" | "default")
        {
            agy_cascade::live_client(&clean_conv_id)
        } else {
            None
        };
        if let Some(client) = hub_client {
            let steer_text = agy_prompt.clone().unwrap_or_default();
            match agy_cascade::steer(client, clean_conv_id.clone(), steer_text, model.clone()).await
            {
                Ok(()) => {
                    eprintln!("[CHAT_QUEUE] conv='{clean_conv_id}' chèn tin nhắn vào lượt hub đang chạy (steer)");
                    return ChatSendResponse {
                        ok: true,
                        conversation_id: clean_conv_id,
                        project_path: effective_cwd,
                        error: String::new(),
                        source: provider_source(provider).to_string(),
                        delivery: queue::DELIVERY_STEER.to_string(),
                    };
                }
                Err(e) if e.starts_with(AMBIGUOUS_SEND_TAG) => {
                    // Tin có thể đã tới hub: xếp hàng follow-up sẽ gửi lần hai
                    eprintln!(
                        "[CHAT_QUEUE] conv='{clean_conv_id}' chưa rõ tin đã vào hub chưa: {}",
                        strip_ambiguous_tag(&e)
                    );
                    return ChatSendResponse {
                        ok: false,
                        conversation_id: clean_conv_id,
                        project_path: effective_cwd,
                        error: e,
                        source: provider_source(provider).to_string(),
                        delivery: String::new(),
                    };
                }
                Err(e) => {
                    eprintln!("[CHAT_QUEUE] conv='{clean_conv_id}' không chèn được vào hub, xếp hàng: {e}");
                }
            }
        }
        return enqueue_follow_up(request_snapshot, &clean_conv_id, &effective_cwd, provider);
    }

    // Codex: lượt đang chạy nhận tin bằng `turn/steer` (không chèn được thì xếp hàng follow-up).
    // Không có lượt đang chạy: cuộc mới mở thread bằng `thread/start`, cuộc cũ tiếp tục bằng `thread/resume`,
    // rồi `turn/start` cho lượt này.
    if provider == Provider::Codex {
        if running {
            match codex_session::steer(&clean_conv_id, &prompt_for_cli, &images).await {
                Ok(()) => {
                    eprintln!(
                        "[CHAT_QUEUE] conv='{clean_conv_id}' chèn tin nhắn vào lượt Codex đang chạy (steer)"
                    );
                    if let Some(c) = pm_commit.clone() {
                        crate::delegation::commit_pm_context(c, &clean_conv_id);
                    }
                    return ChatSendResponse {
                        ok: true,
                        conversation_id: clean_conv_id,
                        project_path: effective_cwd,
                        error: String::new(),
                        source: provider_source(provider).to_string(),
                        delivery: queue::DELIVERY_STEER.to_string(),
                    };
                }
                Err(e) if e.starts_with(AMBIGUOUS_SEND_TAG) => {
                    eprintln!(
                        "[CHAT_QUEUE] conv='{clean_conv_id}' chưa rõ tin đã vào lượt Codex chưa: {}",
                        strip_ambiguous_tag(&e)
                    );
                    return ChatSendResponse {
                        ok: false,
                        conversation_id: clean_conv_id,
                        project_path: effective_cwd,
                        error: e,
                        source: provider_source(provider).to_string(),
                        delivery: String::new(),
                    };
                }
                Err(e) => {
                    eprintln!(
                        "[CHAT_QUEUE] conv='{clean_conv_id}' không chèn được vào lượt Codex, xếp hàng: {e}"
                    );
                }
            }
            return enqueue_follow_up(request_snapshot, &clean_conv_id, &effective_cwd, provider);
        }
        let ctx = TurnCtx {
            state: state.clone(),
            pid: 0,
            cwd: effective_cwd.clone(),
            prompt: user_text.clone(),
            started_at: Utc::now().to_rfc3339(),
            model: model.clone(),
            request: request_snapshot,
            attempt,
            provider,
            autonomous: false,
            delegated_root: delegated_root.clone(),
        };
        // Thread đã tạo trước (PM Mode) thì tiếp tục đúng thread đó
        let pre_created = pre_codex_tid.is_some();
        let resume = pre_codex_tid.or_else(|| resume_id.map(String::from));
        return match codex_session::start_turn_for_account(
            ctx,
            resume,
            pre_created,
            prompt_for_cli.clone(),
            images,
            client_id.clone(),
            cli_account.clone(),
        )
        .await
        {
            Ok(cid) => {
                link_conversation_cli_account(
                    crate::cli_sandbox::CliKind::Codex,
                    cli_account.as_deref(),
                    &cid,
                );
                request_turn_quota_refresh(&state, provider, None, cli_account.as_deref());
                if let Some(c) = pm_commit.clone() {
                    crate::delegation::commit_pm_context(c, &cid);
                }
                ChatSendResponse {
                    ok: true,
                    conversation_id: cid,
                    project_path: effective_cwd,
                    error: String::new(),
                    source: provider_source(provider).to_string(),
                    delivery: String::new(),
                }
            }
            Err(error) => ChatSendResponse {
                ok: false,
                conversation_id: clean_conv_id,
                project_path: effective_cwd,
                error,
                source: provider_source(provider).to_string(),
                delivery: String::new(),
            },
        };
    }

    // Claude: tiến trình của cuộc hội thoại còn sống và đúng cấu hình + đúng tài khoản thì ghi lượt mới vào stdin
    if provider == Provider::ClaudeCli && is_resume {
        let spec = claude_session::spec_of_for(&args, cli_account.as_deref());
        match claude_session::lookup_for(
            &clean_conv_id,
            &spec,
            &effective_cwd,
            cli_account.as_deref(),
        )
        .await
        {
            claude_session::Lookup::Busy(session) => {
                // Lượt đang chạy: xếp hàng tin nhắn vào tiến trình (như extension), không báo lỗi
                let payload = stdin_payload.clone().unwrap_or_default();
                if let Err(error) = session.queue_payload(&payload).await {
                    return ChatSendResponse {
                        ok: false,
                        conversation_id: clean_conv_id,
                        project_path: effective_cwd,
                        error,
                        source: provider_source(provider).to_string(),
                        delivery: String::new(),
                    };
                }
                eprintln!(
                    "[CLAUDE_SESSION] conv='{clean_conv_id}' chèn tin nhắn vào lượt đang chạy (steer)"
                );
                if let Some(c) = pm_commit.clone() {
                    crate::delegation::commit_pm_context(c, &clean_conv_id);
                }
                return ChatSendResponse {
                    ok: true,
                    conversation_id: clean_conv_id,
                    project_path: effective_cwd,
                    error: String::new(),
                    source: provider_source(provider).to_string(),
                    delivery: queue::DELIVERY_STEER.to_string(),
                };
            }
            claude_session::Lookup::Reuse(session) => {
                let payload = stdin_payload.clone().unwrap_or_default();
                let ctx = TurnCtx {
                    state: state.clone(),
                    pid: session.pid(),
                    cwd: effective_cwd.clone(),
                    prompt: user_text.clone(),
                    started_at: Utc::now().to_rfc3339(),
                    model: model.clone(),
                    request: request_snapshot,
                    attempt,
                    provider,
                    autonomous: false,
                    delegated_root: delegated_root.clone(),
                };
                ctx.register(&clean_conv_id);
                ctx.emit(&clean_conv_id, String::new(), "starting", String::new());
                request_turn_quota_refresh(&state, provider, None, cli_account.as_deref());
                let st = claude_session::fresh_state(clean_conv_id.clone(), None);
                if let Err(error) = session.start_turn(ctx, st, &payload).await {
                    return ChatSendResponse {
                        ok: false,
                        conversation_id: clean_conv_id,
                        project_path: effective_cwd,
                        error,
                        source: provider_source(provider).to_string(),
                        delivery: String::new(),
                    };
                }
                if let Some(c) = pm_commit.clone() {
                    crate::delegation::commit_pm_context(c, &clean_conv_id);
                }
                return ChatSendResponse {
                    ok: true,
                    conversation_id: clean_conv_id,
                    project_path: effective_cwd,
                    error: String::new(),
                    source: provider_source(provider).to_string(),
                    delivery: String::new(),
                };
            }
            claude_session::Lookup::Spawn => {
                // Lượt đang chạy nhưng không có tiến trình sống để chèn: không mở tiến trình thứ hai
                // cho cùng cuộc hội thoại, xếp hàng follow-up thay vào đó
                if running {
                    return enqueue_follow_up(
                        request_snapshot,
                        &clean_conv_id,
                        &effective_cwd,
                        provider,
                    );
                }
            }
        }
    }

    // Claude: spawn tiến trình sống qua `claude_session::spawn` (Main dùng systemd-run/host, sandbox bọc bwrap)
    if provider == Provider::ClaudeCli {
        let spawned = match claude_session::spawn(&bin, &args, &effective_cwd, cli_account.clone())
        {
            Ok(s) => s,
            Err(error) => {
                return ChatSendResponse {
                    ok: false,
                    conversation_id: clean_conv_id,
                    project_path: effective_cwd,
                    error,
                    source: provider_source(provider).to_string(),
                    delivery: String::new(),
                };
            }
        };
        let pid = spawned.child.id().unwrap_or(0);
        if let Some(sid) = pre_claude_sid.as_deref() {
            link_conversation_cli_account(
                crate::cli_sandbox::CliKind::Claude,
                cli_account.as_deref(),
                sid,
            );
        }
        let ctx = TurnCtx {
            state: state.clone(),
            pid,
            cwd: effective_cwd.clone(),
            prompt: user_text.clone(),
            started_at: Utc::now().to_rfc3339(),
            model: model.clone(),
            request: request_snapshot,
            attempt,
            provider,
            autonomous: false,
            delegated_root,
        };
        request_turn_quota_refresh(&state, provider, None, cli_account.as_deref());
        if !clean_conv_id.is_empty() {
            ctx.register(&clean_conv_id);
            ctx.emit(&clean_conv_id, String::new(), "starting", String::new());
        }
        let (tx, mut rx) = oneshot::channel::<String>();
        let claude_spec = claude_session::spec_of_for(&args, cli_account.as_deref());
        let claude_cwd = effective_cwd.clone();
        let claude_account = cli_account.clone();
        let initial_cid = clean_conv_id.clone();
        let payload = stdin_payload.unwrap_or_default();
        tokio::spawn(async move {
            let st = claude_session::fresh_state(initial_cid, Some(tx));
            claude_session::adopt_for(
                ctx,
                st,
                spawned,
                claude_spec,
                claude_cwd,
                claude_account,
                &payload,
            )
            .await;
        });

        // Conversation mới của tài khoản sandbox: gắn tài khoản ngay khi có session id (kể cả khi init chậm > 4s)
        let needs_link = !is_resume && cli_account.is_some();
        let resolved_id = match timeout(Duration::from_secs(4), &mut rx).await {
            Ok(Ok(cid)) => {
                if needs_link {
                    link_conversation_cli_account(
                        crate::cli_sandbox::CliKind::Claude,
                        cli_account.as_deref(),
                        &cid,
                    );
                }
                cid
            }
            Err(_) if needs_link => {
                let late_account = cli_account.clone();
                tokio::spawn(async move {
                    if let Ok(cid) = rx.await {
                        link_conversation_cli_account(
                            crate::cli_sandbox::CliKind::Claude,
                            late_account.as_deref(),
                            &cid,
                        );
                    }
                });
                pre_claude_sid.unwrap_or(clean_conv_id)
            }
            _ => pre_claude_sid.unwrap_or(clean_conv_id),
        };
        if let Some(c) = pm_commit {
            crate::delegation::commit_pm_context(c, &resolved_id);
        }
        return ChatSendResponse {
            ok: true,
            conversation_id: resolved_id,
            project_path: effective_cwd,
            error: String::new(),
            source: provider_source(provider).to_string(),
            delivery: String::new(),
        };
    }

    // agy: lượt đi qua hub (RPC Cascade) khi `AGY_CHAT_VIA_HUB` bật, không chọn agent riêng và hub đang chạy.
    // Đang tắt: mọi lượt agy đi qua ACP (`agy acp --dangerously-skip-permissions`).
    let agent_is_default = matches!(req.agent_name.trim(), "" | "Coordinator" | "default");
    if AGY_CHAT_VIA_HUB && provider == Provider::Agy && agent_is_default {
        // Hub của đúng tài khoản. Tài khoản sandbox chưa đăng nhập hoặc hub không chạy: báo lỗi, không rơi về Main
        let hub_client = match chat_hub_client_of(&agy_account) {
            Ok(client) => client,
            Err(e) => return tool_missing_response(&req, e),
        };
        if let Some(client) = hub_client {
            let request = agy_cascade::Request {
                conversation_id: clean_conv_id.clone(),
                project_uri: format!("file://{effective_cwd}"),
                model_id: model.clone(),
                text: agy_prompt.clone().unwrap_or_default(),
            };
            match agy_cascade::start(client.clone(), request).await {
                Ok(started) => {
                    let cid = started.cascade_id.clone();
                    link_conversation_account(&agy_account, &cid);
                    let ctx = TurnCtx {
                        state: state.clone(),
                        pid: 0,
                        cwd: effective_cwd.clone(),
                        prompt: user_text.clone(),
                        started_at: Utc::now().to_rfc3339(),
                        model: model.clone(),
                        request: request_snapshot,
                        attempt,
                        provider,
                        autonomous: false,
                        delegated_root: delegated_root.clone(),
                    };
                    ctx.register(&cid);
                    ctx.emit(&cid, String::new(), "starting", String::new());
                    crate::agy_account::request_refresh_for(&agy_account);
                    spawn_agy_sync(cid.clone(), 2200);
                    if let Some(c) = pm_commit.clone() {
                        crate::delegation::commit_pm_context(c, &cid);
                    }
                    let st = claude_session::fresh_state(cid.clone(), None);
                    agy_cascade::spawn_run(ctx, st, client, cid.clone(), started.cursor);
                    return ChatSendResponse {
                        ok: true,
                        conversation_id: cid,
                        project_path: effective_cwd,
                        error: String::new(),
                        source: provider_source(provider).to_string(),
                        delivery: String::new(),
                    };
                }
                Err(e) if e.starts_with(AMBIGUOUS_SEND_TAG) => {
                    // Tin có thể đã tới hub: chạy thêm lượt ACP sẽ làm hai lần
                    eprintln!(
                        "[AGY_CASCADE] chưa rõ tin đã vào hub chưa, không chuyển sang ACP: {}",
                        strip_ambiguous_tag(&e)
                    );
                    return ChatSendResponse {
                        ok: false,
                        conversation_id: clean_conv_id,
                        project_path: effective_cwd,
                        error: e,
                        source: provider_source(provider).to_string(),
                        delivery: String::new(),
                    };
                }
                Err(e) => {
                    eprintln!(
                        "[AGY_CASCADE] không dùng được hub cho lượt này, chuyển sang ACP: {e}"
                    );
                }
            }
        }
    }

    // systemd-run (nếu dò được bằng which): chạy agent trong scope riêng, tách khỏi tiến trình server
    // Lượt agy của tài khoản sandbox: bọc bwrap (HOME riêng, project bind rw cùng đường dẫn), không qua systemd-run
    let sandbox_cmd = match (&agy_account, provider) {
        (crate::agy_account::AccountKey::Sandbox(id), Provider::Agy) => {
            match acp::sandbox_acp_command(id, &bin, &args, &effective_cwd) {
                Ok(c) => Some(c),
                Err(e) => return tool_missing_response(&req, e),
            }
        }
        _ => None,
    };
    let mut cmd = match sandbox_cmd {
        Some(c) => c,
        None => match crate::infra::tools::resolve("systemd-run") {
            Some(systemd_run) => {
                let mut c = Command::new(systemd_run);
                c.arg("--user")
                    .arg("--scope")
                    .arg("--quiet")
                    .arg(&bin)
                    .args(&args);
                c
            }
            None => {
                let mut c = Command::new(&bin);
                c.args(&args);
                c
            }
        },
    };

    if provider == Provider::ClaudeCli {
        // Bản CLI hiện tại không có TodoWrite; chỉ khi bật biến này mới có TaskCreate/TaskUpdate (checklist)
        cmd.env("CLAUDE_CODE_ENABLE_TODO_TOOLS", "1");
        // Lệnh foreground chờ được lâu trong cùng lượt (mặc định CLI chuyển nền sau 120 giây)
        let bash_ms = claude_bash_timeout_ms().to_string();
        cmd.env("BASH_DEFAULT_TIMEOUT_MS", &bash_ms);
        cmd.env("BASH_MAX_TIMEOUT_MS", &bash_ms);
    }
    let mut child = match cmd
        .current_dir(&effective_cwd)
        .stdin(if stdin_payload.is_some() || provider == Provider::Agy {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        // Nhóm tiến trình riêng (pgid = pid): dừng lượt gửi tín hiệu cho cả nhóm (agy có tiến trình con)
        .process_group(0)
        .spawn()
    {
        Ok(c) => c,
        Err(e) => {
            let label = match provider {
                Provider::ClaudeCli => "Claude Code CLI",
                Provider::Agy => "agy CLI",
                Provider::Codex => "Codex CLI",
            };
            return ChatSendResponse {
                ok: false,
                conversation_id: clean_conv_id,
                project_path: effective_cwd,
                error: format!("Không thể khởi chạy {} ({}): {}", label, bin, e),
                source: provider_source(provider).to_string(),
                delivery: String::new(),
            };
        }
    };

    let pid = child.id().unwrap_or(0);
    let ctx = TurnCtx {
        state: state.clone(),
        pid,
        cwd: effective_cwd.clone(),
        prompt: user_text.clone(),
        started_at: Utc::now().to_rfc3339(),
        model: model.clone(),
        request: request_snapshot,
        attempt,
        provider,
        autonomous: false,
        delegated_root,
    };

    // Quota agy lấy khi bắt đầu lượt (không chờ): watcher lấy từ API/hub rồi đẩy `quotas:update`
    if provider == Provider::Agy {
        // Làm mới quota của đúng tài khoản chạy lượt (Main hoặc sandbox)
        crate::agy_account::request_refresh_for(&agy_account);
    }
    if !clean_conv_id.is_empty() {
        ctx.register(&clean_conv_id);
        ctx.emit(&clean_conv_id, String::new(), "starting", String::new());
        if provider == Provider::Agy {
            spawn_agy_sync(clean_conv_id.clone(), 2200);
        }
    }

    let (tx, rx) = oneshot::channel::<String>();
    let mut stdin_pipe = child.stdin.take();
    let stdout = child.stdout.take();
    let stderr = child.stderr.take();
    let initial_cid = clean_conv_id.clone();
    let agy_turn = agy_prompt.map(|prompt| AcpTurn {
        cwd: effective_cwd.clone(),
        conversation_id: resume_id.map(String::from),
        model: model.clone(),
        prompt,
    });

    let claude_spec = claude_session::spec_of(&args);
    let claude_cwd = effective_cwd.clone();
    tokio::spawn(async move {
        let mut st = TurnState {
            tracked_id: initial_cid,
            committed: String::new(),
            live: String::new(),
            thinking_text: String::new(),
            current_block_type: String::new(),
            result_error: None,
            rate_limited: false,
            init_tx: Some(tx),
            text_step: None,
            thoughts: Vec::new(),
            asked_question: false,
            result_seen: false,
            background_tasks: Vec::new(),
        };

        if provider == Provider::ClaudeCli {
            // Claude: tiến trình sống qua nhiều lượt, luồng đọc do `claude_session` đảm nhận
            match (stdin_pipe.take(), stdout) {
                (Some(stdin), Some(out)) => {
                    let spawned = claude_session::Spawned {
                        child,
                        stdin,
                        stdout: out,
                        stderr,
                    };
                    let payload = stdin_payload.unwrap_or_default();
                    claude_session::adopt(ctx, st, spawned, claude_spec, claude_cwd, &payload)
                        .await;
                }
                _ => {
                    st.result_error = Some("Không mở được kênh đọc/ghi tới Claude".to_string());
                    finish_turn(&ctx, st, false, String::new(), provider);
                }
            }
            return;
        }

        match (provider, agy_turn, stdout) {
            // agy: lượt đi qua ACP để công cụ hỏi (`ask_question`) chờ người dùng trả lời
            (Provider::Agy, Some(turn), Some(out)) => {
                let mut lines = BufReader::new(out).lines();
                if let Some(pipe) = stdin_pipe.as_mut() {
                    if let Err(e) = run_agy_acp_turn(&ctx, &mut st, pipe, &mut lines, &turn).await {
                        eprintln!("[AGY_ACP] conv='{}' lỗi: {e}", st.tracked_id);
                        st.result_error = Some(e);
                    }
                } else {
                    st.result_error = Some("Không mở được kênh ghi tới agy".to_string());
                }
                // Đóng stdin để `agy acp` kết thúc sau lượt
                drop(stdin_pipe.take());
            }
            _ => {}
        }

        // Giữ các dòng stderr cuối (thông báo lỗi của CLI có thể nhiều dòng)
        let mut stderr_lines: Vec<String> = Vec::new();
        if let Some(err_pipe) = stderr {
            let mut err_reader = BufReader::new(err_pipe).lines();
            while let Ok(Some(line)) = err_reader.next_line().await {
                if !line.trim().is_empty() {
                    stderr_lines.push(line.trim().to_string());
                }
            }
        }
        let stderr_start = stderr_lines.len().saturating_sub(20);
        let stderr_msg = stderr_lines[stderr_start..].join("\n");

        // Chờ CLI tự thoát. Lượt đã xong và stdin đã đóng nên tiến trình phải thoát; nếu không thoát trong 15 giây
        // thì dừng hẳn để stream không treo ở trạng thái đang chạy (dừng thủ công vẫn dùng được như trước).
        let status = match timeout(Duration::from_secs(15), child.wait()).await {
            Ok(status) => status,
            Err(_) => {
                eprintln!(
                    "[CHAT] conv='{}' tiến trình không thoát sau lượt, dừng",
                    st.tracked_id
                );
                let _ = child.start_kill();
                child.wait().await
            }
        };
        if provider == Provider::Agy {
            eprintln!(
                "[AGY_ACP] conv='{}' thoát: {:?}, stderr: {}",
                st.tracked_id,
                status,
                stderr_msg.chars().take(300).collect::<String>()
            );
        }
        // Claude có kết quả thì thành công theo kết quả đó; tiến trình có thể bị dừng sau khi đã xong lượt
        let exit_ok = status.map(|s| s.success()).unwrap_or(false);
        let is_ok = (exit_ok || st.result_seen) && st.result_error.is_none();
        finish_turn(&ctx, st, is_ok, stderr_msg, provider);
    });

    // Conversation mới của tài khoản sandbox: gắn tài khoản ngay khi có id (chờ thêm nếu init chậm hơn 4 giây)
    let needs_link = !is_resume && !agy_account.is_main();
    let mut rx = rx;
    let resolved_id = match timeout(Duration::from_secs(4), &mut rx).await {
        Ok(Ok(cid)) => {
            if needs_link {
                link_conversation_account(&agy_account, &cid);
            }
            cid
        }
        Err(_) if needs_link => {
            let late_account = agy_account.clone();
            tokio::spawn(async move {
                if let Ok(cid) = rx.await {
                    link_conversation_account(&late_account, &cid);
                }
            });
            clean_conv_id
        }
        _ => clean_conv_id,
    };
    if let Some(c) = pm_commit {
        crate::delegation::commit_pm_context(c, &resolved_id);
    }

    ChatSendResponse {
        ok: true,
        conversation_id: resolved_id,
        project_path: effective_cwd,
        error: String::new(),
        source: provider_source(provider).to_string(),
        delivery: String::new(),
    }
}

#[cfg(test)]
mod tool_permission_tests {
    use super::*;

    #[test]
    fn full_access_auto_allows_tools_but_never_plan_approval() {
        assert!(auto_allows_tool("Bash", true));
        assert!(auto_allows_tool("Write", true));
        assert!(auto_allows_tool("mcp__x__y", true));
        // Ask mode: không tự duyệt, giữ hành vi hỏi người dùng
        assert!(!auto_allows_tool("Bash", false));
        // Duyệt kế hoạch là tương tác với người, không bao giờ tự duyệt
        assert!(!auto_allows_tool(PLAN_TOOL, true));
        assert!(!auto_allows_tool(PLAN_TOOL, false));
    }
}

#[cfg(test)]
mod send_dedup_tests {
    use super::*;
    use crate::infra::store::{
        ClaimOutcome, ClientMessageRecord, CLIENT_MSG_ACCEPTED, CLIENT_MSG_FAILED,
        CLIENT_MSG_PENDING, CLIENT_MSG_UNKNOWN,
    };

    fn row(status: &str, boot: &str) -> ClientMessageRecord {
        ClientMessageRecord {
            client_id: "m1".into(),
            conversation_id: "c1".into(),
            status: status.into(),
            boot_id: boot.into(),
            source: "claude-cli".into(),
            delivery: "steer".into(),
            project_path: "/p".into(),
            ..Default::default()
        }
    }

    fn decide(claim: Result<ClaimOutcome, String>) -> Result<(), ChatSendResponse> {
        claim_to_result("m1", "", "/p", claim)
    }

    #[test]
    fn fresh_and_retry_may_run() {
        assert!(decide(Ok(ClaimOutcome::Fresh)).is_ok());
        assert!(decide(Ok(ClaimOutcome::Retry)).is_ok());
    }

    #[test]
    fn database_error_blocks_the_launch_with_its_own_error() {
        let res = decide(Err("disk full".into())).unwrap_err();
        assert!(!res.ok);
        assert_eq!(res.error, ERR_CLAIM_UNAVAILABLE);
    }

    #[test]
    fn conflict_is_reported_and_never_runs() {
        let res = decide(Ok(ClaimOutcome::Conflict(row(CLIENT_MSG_ACCEPTED, "")))).unwrap_err();
        assert!(!res.ok);
        assert_eq!(res.error, ERR_CLIENT_ID_CONFLICT);
    }

    #[test]
    fn duplicate_replays_the_stored_result_without_running() {
        let boot = crate::infra::store::process_boot_id();
        let res = decide(Ok(ClaimOutcome::Existing(row(CLIENT_MSG_ACCEPTED, boot)))).unwrap_err();
        assert!(res.ok);
        assert_eq!(
            (
                res.conversation_id.as_str(),
                res.source.as_str(),
                res.delivery.as_str()
            ),
            ("c1", "claude-cli", "steer")
        );
        // Lần đầu vẫn đang khởi chạy trong tiến trình này: báo đã nhận, không chạy lần hai
        let res = decide(Ok(ClaimOutcome::Existing(row(CLIENT_MSG_PENDING, boot)))).unwrap_err();
        assert!(res.ok && res.error.is_empty());
    }

    #[test]
    fn unknown_outcome_is_never_replayed_as_success() {
        let boot = crate::infra::store::process_boot_id();
        for existing in [
            row(CLIENT_MSG_UNKNOWN, boot),
            // `pending` của lần chạy server trước: không ai chốt nữa
            row(CLIENT_MSG_PENDING, "boot-khác"),
        ] {
            let res = decide(Ok(ClaimOutcome::Existing(existing))).unwrap_err();
            assert!(!res.ok);
            assert_eq!(res.error, ERR_OUTCOME_UNKNOWN);
        }
        // Dòng failed không bao giờ tới đây (claim chuyển nó thành Retry), nhưng nếu tới thì không thành công
        let res = decide(Ok(ClaimOutcome::Existing(row(CLIENT_MSG_FAILED, "")))).unwrap_err();
        assert!(!res.ok);
    }

    #[test]
    fn settlement_follows_the_outcome() {
        let mut res = ChatSendResponse {
            ok: true,
            conversation_id: String::new(),
            project_path: String::new(),
            error: String::new(),
            source: String::new(),
            delivery: String::new(),
        };
        // Đã nhận nhưng ID đến trễ vẫn là đã nhận
        assert_eq!(classify_send(&res), SendSettlement::Accepted);
        res.ok = false;
        res.error = "không mở được project".into();
        assert_eq!(classify_send(&res), SendSettlement::Failed);
        res.error = ambiguous_error("hết thời gian chờ");
        assert_eq!(classify_send(&res), SendSettlement::Unknown);
        assert_eq!(strip_ambiguous_tag(&res.error), "hết thời gian chờ");
    }

    #[test]
    fn fingerprint_ignores_whitespace_but_not_content_or_target() {
        let f = |conv: &str, prompt: &str, model: &str| {
            send_fingerprint(conv, prompt, model, "", false, &[]).0
        };
        assert_eq!(f("c1", "xin chào", "m"), f(" c1 ", "  xin chào\n", "m"));
        assert_ne!(f("c1", "xin chào", "m"), f("c1", "xin chào!", "m"));
        assert_ne!(f("c1", "xin chào", "m"), f("c2", "xin chào", "m"));
        assert_ne!(f("c1", "xin chào", "m"), f("c1", "xin chào", "n"));
        // Ranh giới trường không bị nhập nhằng: ("ab","c") khác ("a","bc")
        assert_ne!(f("ab", "c", "m"), f("a", "bc", "m"));
        let image = |data: &str| ChatImage {
            name: "x".into(),
            mime_type: String::new(),
            data_base64: data.into(),
        };
        let only_image = |data: &str| send_fingerprint("c", "", "m", "", false, &[image(data)]).0;
        assert_ne!(only_image("AAAA"), only_image("BBBB"));
        assert_ne!(
            only_image("AAAA"),
            send_fingerprint("c", "", "m", "", false, &[]).0
        );
    }
}

#[cfg(test)]
mod requested_account_tests {
    use super::*;

    fn req(account: Option<&str>) -> ChatSendRequest {
        serde_json::from_value(serde_json::json!({ "agyAccountId": account })).unwrap()
    }

    #[test]
    fn missing_or_blank_means_no_request() {
        assert_eq!(requested_agy_account(&req(None)), None);
        assert_eq!(requested_agy_account(&req(Some(""))), None);
        assert_eq!(requested_agy_account(&req(Some("  "))), None);
    }

    #[test]
    fn id_is_trimmed_and_returned() {
        assert_eq!(
            requested_agy_account(&req(Some(" work-1 "))).as_deref(),
            Some("work-1")
        );
    }
}
