use super::agy_cascade;
use super::claude_session;
use super::codex_session;
use super::*;
use crate::models::ChatImage;
use attachments::PreparedImage;
use tokio::io::AsyncWriteExt;

/// Câu mặc định khi người dùng chỉ gửi ảnh mà không gõ chữ (để lượt chat luôn có nội dung trong lịch sử)
const DEFAULT_IMAGE_PROMPT: &str = "Hãy mô tả các ảnh đính kèm.";
/// Lượt chat agy đi qua hub (RPC Cascade) khi hub đang chạy, không chọn agent riêng. Lệnh shell của lượt hub
/// chạy không sandbox (`send_cascade_config`). Đặt `false` để quay về `agy acp --dangerously-skip-permissions`.
const AGY_CHAT_VIA_HUB: bool = true;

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

/// Kiểm tra và lưu ảnh đính kèm ngoài luồng async (giải mã/thu nhỏ ảnh tốn CPU)
async fn prepare_images_blocking(images: Vec<ChatImage>) -> Result<Vec<PreparedImage>, String> {
    if images.is_empty() {
        return Ok(Vec::new());
    }
    match tokio::task::spawn_blocking(move || attachments::prepare_images(&images)).await {
        Ok(result) => result,
        Err(e) => Err(format!("Lỗi xử lý ảnh đính kèm: {e}")),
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
    client_id: Option<&str>,
    attempt: u32,
    provider: Provider,
) -> ChatSendResponse {
    let waiting = queue::push_follow_up(cid, req);
    eprintln!("[CHAT_QUEUE] conv='{cid}' xếp hàng follow-up (đang chờ {waiting})");
    if let (Some(id), 0) = (client_id, attempt) {
        crate::infra::store::set_client_message_conversation(id, cid);
    }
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

async fn start_chat_turn_internal(
    state: AppState,
    mut req: ChatSendRequest,
    attempt: u32,
    delegated_root: Option<String>,
) -> ChatSendResponse {
    // Project ở máy khác: mount về đây và chạy agent trên điểm mount. Làm trước khi chụp snapshot
    // để lượt tự gửi lại (retry) dùng luôn điểm mount, không mount lại theo đường dẫn của máy gửi.
    // Project gốc của máy gửi (trước khi đổi thành điểm mount): dùng để nhóm conversation đúng project
    let origin_project = req
        .remote_project
        .as_ref()
        .map(|r| r.project_path.trim().to_string())
        .unwrap_or_default();
    if let Some(remote) = req.remote_project.take() {
        match crate::fsmount::resolve_chat_project(&remote).await {
            Ok(mounted) => {
                req.project_path = mounted.mount_point.to_string_lossy().into_owned();
            }
            Err(error) => {
                return ChatSendResponse {
                    ok: false,
                    conversation_id: req.conversation_id,
                    project_path: remote.project_path,
                    error,
                    source: String::new(),
                    delivery: String::new(),
                };
            }
        }
    }
    let request_snapshot = req.clone();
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
    // Chuẩn bị ảnh trước khi hủy lịch tự gửi lại: gửi lỗi thì lịch đang chờ vẫn giữ nguyên
    let images = match prepare_images_blocking(images_in).await {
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
        DEFAULT_IMAGE_PROMPT.to_string()
    } else {
        trimmed_prompt
    };
    // Lệnh `/mcp__<server>__<tool>` từ menu "/" của app: đổi thành yêu cầu rõ ràng để model dùng đúng tool
    let user_text = crate::mcp::expand_mcp_command(&user_text).unwrap_or(user_text);

    let (provider, model) = resolve_model(&req.model);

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
    // Claude: khi người dùng gửi phản hồi mới kiểm tra luồng stream — nếu luồng còn chạy và đang chờ
    // đáp án (AskUserQuestion) thì ghi đáp án vào luồng đó; nếu luồng đã dừng thì rơi xuống gửi như
    // một lượt user send chat mới (--resume).
    if provider == Provider::ClaudeCli && !clean_conv_id.is_empty() {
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

    // Nếu conversation vừa chạy trên máy phụ rồi chuyển lại về máy chính: chèn phần ngữ cảnh mới.
    // Mốc đồng bộ chỉ được ghi sau khi tiến trình khởi chạy (`peer_commits`), nên lượt lỗi hoặc gửi lại lấy lại delta.
    let mut peer_commits: Vec<(String, i64)> = Vec::new();
    let prompt_with_peer = if is_resume && origin_project.is_empty() {
        match crate::bridge::take_peer_delta_for_local(&clean_conv_id).await {
            Some(delta) if !delta.text.is_empty() => {
                peer_commits = delta.commits;
                format!("{}{user_text}", delta.text)
            }
            _ => user_text.clone(),
        }
    } else {
        user_text.clone()
    };
    // Với cuộc hội thoại Claude mới ở PM Mode, cấp trước UUID (--session-id) để ngữ cảnh PM
    // ngay ở lượt đầu đã có `parentConversationId` thật (tránh model gửi kế hoạch với id "new").
    let pre_claude_sid = if provider == Provider::ClaudeCli && !is_resume && req.pm_mode {
        Some(uuid::Uuid::new_v4().to_string())
    } else {
        None
    };
    // Codex ở PM Mode, cuộc hội thoại mới: tạo thread trước để ngữ cảnh PM có id thật (giống Claude)
    let pre_codex_tid = if provider == Provider::Codex && !is_resume && req.pm_mode {
        match codex_session::create_thread(&effective_cwd, &req.model).await {
            Ok(tid) => Some(tid),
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
        &prompt_with_peer,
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
            // Project trên mount: nhắc agent dùng thư mục mount, vì conversation cũ có thể nhớ đường dẫn khác
            let agy_text = if crate::fsmount::is_mount_path(&effective_cwd) {
                format!(
                    "{prompt_for_cli}{}",
                    attachments::agy_workdir_note(&effective_cwd)
                )
            } else {
                prompt_for_cli.clone()
            };
            let bin = match agy_bin() {
                Ok(bin) => bin,
                Err(e) => return tool_missing_response(&req, e),
            };
            agy_prompt = Some(attachments::agy_prompt(&agy_text, &images));
            // Luôn toàn quyền: `agy acp --dangerously-skip-permissions` (agy không hỏi từng lệnh)
            (bin, agy_acp_args(req.agent_name.trim(), true), None)
        }
        // Codex đi qua `codex_session` (app-server), không có tiến trình theo lượt
        Provider::Codex => (String::new(), Vec::new(), None),
    };

    eprintln!(
        "[CHAT_SEND] provider={:?} bin={} conv='{}' model='{}' cwd='{}' images={} prompt='{}'",
        provider,
        bin,
        clean_conv_id,
        model,
        effective_cwd,
        images.len(),
        user_text
    );

    // Mã tin nhắn của app: gửi lại cùng mã (lần trước không nhận được phản hồi) thì không chạy lượt thứ hai.
    // Chỉ nhận mã khi lượt đã qua kiểm tra đầu vào; lượt thử lại tự động (attempt > 0) không nhận lại.
    let client_id = req
        .client_message_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    if let (Some(id), 0) = (client_id.as_deref(), attempt) {
        if !crate::infra::store::claim_client_message(id, &clean_conv_id) {
            let cid = crate::infra::store::client_message_conversation(id);
            eprintln!(
                "[CHAT_SEND] tin nhắn {id} đã được nhận trước đó (gửi lại), không chạy lượt mới"
            );
            return ChatSendResponse {
                ok: true,
                conversation_id: if cid.is_empty() { clean_conv_id } else { cid },
                project_path: effective_cwd,
                error: String::new(),
                source: provider_source(provider).to_string(),
                delivery: String::new(),
            };
        }
    }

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
                    if let (Some(id), 0) = (client_id.as_deref(), attempt) {
                        crate::infra::store::set_client_message_conversation(id, &clean_conv_id);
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
                Err(e) => {
                    eprintln!("[CHAT_QUEUE] conv='{clean_conv_id}' không chèn được vào hub, xếp hàng: {e}");
                }
            }
        }
        return enqueue_follow_up(
            request_snapshot,
            &clean_conv_id,
            &effective_cwd,
            client_id.as_deref(),
            attempt,
            provider,
        );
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
                    if !peer_commits.is_empty() {
                        crate::bridge::commit_peer_delta(&clean_conv_id, &peer_commits);
                    }
                    if let Some(c) = pm_commit.clone() {
                        crate::delegation::commit_pm_context(c, &clean_conv_id);
                    }
                    if let (Some(id), 0) = (client_id.as_deref(), attempt) {
                        crate::infra::store::set_client_message_conversation(id, &clean_conv_id);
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
                Err(e) => {
                    eprintln!(
                        "[CHAT_QUEUE] conv='{clean_conv_id}' không chèn được vào lượt Codex, xếp hàng: {e}"
                    );
                }
            }
            return enqueue_follow_up(
                request_snapshot,
                &clean_conv_id,
                &effective_cwd,
                client_id.as_deref(),
                attempt,
                provider,
            );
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
            origin_project,
            autonomous: false,
            delegated_root: delegated_root.clone(),
        };
        // Thread đã tạo trước (PM Mode) thì tiếp tục đúng thread đó
        let pre_created = pre_codex_tid.is_some();
        let resume = pre_codex_tid.or_else(|| resume_id.map(String::from));
        return match codex_session::start_turn(
            ctx,
            resume,
            pre_created,
            prompt_for_cli.clone(),
            images,
            client_id.clone(),
        )
        .await
        {
            Ok(cid) => {
                if !peer_commits.is_empty() {
                    crate::bridge::commit_peer_delta(&cid, &peer_commits);
                }
                if let Some(c) = pm_commit.clone() {
                    crate::delegation::commit_pm_context(c, &cid);
                }
                if let (Some(id), 0) = (client_id.as_deref(), attempt) {
                    crate::infra::store::set_client_message_conversation(id, &cid);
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
            Err(error) => {
                if let (Some(id), 0) = (client_id.as_deref(), attempt) {
                    crate::infra::store::release_client_message(id);
                }
                ChatSendResponse {
                    ok: false,
                    conversation_id: clean_conv_id,
                    project_path: effective_cwd,
                    error,
                    source: provider_source(provider).to_string(),
                    delivery: String::new(),
                }
            }
        };
    }

    // Claude: tiến trình của cuộc hội thoại còn sống và đúng cấu hình thì ghi lượt mới vào stdin, không spawn lại
    if provider == Provider::ClaudeCli && is_resume {
        let spec = claude_session::spec_of(&args);
        match claude_session::lookup(&clean_conv_id, &spec, &effective_cwd).await {
            claude_session::Lookup::Busy(session) => {
                // Lượt đang chạy: xếp hàng tin nhắn vào tiến trình (như extension), không báo lỗi
                let payload = stdin_payload.clone().unwrap_or_default();
                if let Err(error) = session.queue_payload(&payload).await {
                    if let (Some(id), 0) = (client_id.as_deref(), attempt) {
                        crate::infra::store::release_client_message(id);
                    }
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
                if !peer_commits.is_empty() {
                    crate::bridge::commit_peer_delta(&clean_conv_id, &peer_commits);
                }
                if let Some(c) = pm_commit.clone() {
                    crate::delegation::commit_pm_context(c, &clean_conv_id);
                }
                if let (Some(id), 0) = (client_id.as_deref(), attempt) {
                    crate::infra::store::set_client_message_conversation(id, &clean_conv_id);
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
                    origin_project,
                    autonomous: false,
                    delegated_root: delegated_root.clone(),
                };
                ctx.register(&clean_conv_id);
                ctx.emit(&clean_conv_id, String::new(), "starting", String::new());
                let st = claude_session::fresh_state(clean_conv_id.clone(), None);
                if let Err(error) = session.start_turn(ctx, st, &payload).await {
                    if let (Some(id), 0) = (client_id.as_deref(), attempt) {
                        crate::infra::store::release_client_message(id);
                    }
                    return ChatSendResponse {
                        ok: false,
                        conversation_id: clean_conv_id,
                        project_path: effective_cwd,
                        error,
                        source: provider_source(provider).to_string(),
                        delivery: String::new(),
                    };
                }
                if !peer_commits.is_empty() {
                    crate::bridge::commit_peer_delta(&clean_conv_id, &peer_commits);
                }
                if let Some(c) = pm_commit.clone() {
                    crate::delegation::commit_pm_context(c, &clean_conv_id);
                }
                if let (Some(id), 0) = (client_id.as_deref(), attempt) {
                    crate::infra::store::set_client_message_conversation(id, &clean_conv_id);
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
                        client_id.as_deref(),
                        attempt,
                        provider,
                    );
                }
            }
        }
    }

    // agy: lượt đi qua hub (RPC Cascade) khi `AGY_CHAT_VIA_HUB` bật, không chọn agent riêng và hub đang chạy.
    // Đang tắt: mọi lượt agy đi qua ACP (`agy acp --dangerously-skip-permissions`).
    let agent_is_default = matches!(req.agent_name.trim(), "" | "Coordinator" | "default");
    if AGY_CHAT_VIA_HUB && provider == Provider::Agy && agent_is_default {
        if let Some(client) = crate::agy_account::chat_hub_client() {
            let request = agy_cascade::Request {
                conversation_id: clean_conv_id.clone(),
                project_uri: format!("file://{effective_cwd}"),
                model_id: model.clone(),
                text: agy_prompt.clone().unwrap_or_default(),
            };
            match agy_cascade::start(client.clone(), request).await {
                Ok(started) => {
                    let cid = started.cascade_id.clone();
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
                        origin_project,
                        autonomous: false,
                        delegated_root: delegated_root.clone(),
                    };
                    ctx.register(&cid);
                    ctx.emit(&cid, String::new(), "starting", String::new());
                    crate::agy_account::request_refresh();
                    spawn_agy_sync(cid.clone(), 2200);
                    if !peer_commits.is_empty() {
                        crate::bridge::commit_peer_delta(&cid, &peer_commits);
                    }
                    if let Some(c) = pm_commit.clone() {
                        crate::delegation::commit_pm_context(c, &cid);
                    }
                    if let (Some(id), 0) = (client_id.as_deref(), attempt) {
                        crate::infra::store::set_client_message_conversation(id, &cid);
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
                Err(e) => {
                    eprintln!(
                        "[AGY_CASCADE] không dùng được hub cho lượt này, chuyển sang ACP: {e}"
                    );
                }
            }
        }
    }

    // systemd-run (nếu dò được bằng which): chạy agent trong scope riêng, tách khỏi tiến trình server
    let mut cmd = match crate::infra::tools::resolve("systemd-run") {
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
            if let (Some(id), 0) = (client_id.as_deref(), attempt) {
                crate::infra::store::release_client_message(id);
            }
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
    // Tiến trình đã khởi chạy thành công: delta đã vào lượt này, ghi mốc đồng bộ
    if !peer_commits.is_empty() {
        crate::bridge::commit_peer_delta(&clean_conv_id, &peer_commits);
    }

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
        origin_project,
        autonomous: false,
        delegated_root,
    };

    // Quota agy lấy khi bắt đầu lượt (không chờ): watcher lấy từ API/hub rồi đẩy `quotas:update`
    if provider == Provider::Agy {
        crate::agy_account::request_refresh();
    }
    // Claude và Codex: ghi quota của đúng provider vừa được gửi tới (chạy nền, không chặn lượt)
    crate::scanner::quota_refresh::request(&state, provider);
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

    let resolved_id = match timeout(Duration::from_secs(4), rx).await {
        Ok(Ok(cid)) => cid,
        _ => clean_conv_id,
    };
    if let Some(c) = pm_commit {
        crate::delegation::commit_pm_context(c, &resolved_id);
    }
    if let (Some(id), 0) = (client_id.as_deref(), attempt) {
        if !resolved_id.is_empty() {
            crate::infra::store::set_client_message_conversation(id, &resolved_id);
        }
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
