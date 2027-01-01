use super::*;

/// Chọn tài khoản agy của lượt từ liên kết đã lưu (ưu tiên) hoặc tài khoản client yêu cầu.
/// Conversation mới có thể chưa kịp được gắn tài khoản khi lượt kết thúc nên cần dự phòng `requested`.
/// Trả `Err` khi id tài khoản không hợp lệ.
fn pick_finish_account(
    linked: Option<&str>,
    requested: Option<&str>,
) -> Result<crate::agy_account::AccountKey, String> {
    let linked = linked.map(str::trim).filter(|s| !s.is_empty());
    let requested = requested.map(str::trim).filter(|s| !s.is_empty());
    crate::agy_account::AccountKey::from_account_id(linked.or(requested))
}

/// Tài khoản agy của lượt vừa kết thúc; `None` khi không xác định được (không bao giờ tự rơi về Main).
fn finish_agy_account(
    cid: &str,
    requested: Option<&str>,
) -> Option<crate::agy_account::AccountKey> {
    let linked = crate::infra::store::get_conversation_agy_account(cid);
    match pick_finish_account(linked.as_deref(), requested) {
        Ok(account) => Some(account),
        Err(e) => {
            eprintln!(
                "[CHAT] không xác định được tài khoản agy của '{cid}' khi kết thúc lượt: {e}"
            );
            None
        }
    }
}

/// Chọn tài khoản CLI (Claude/Codex) của lượt từ liên kết đã lưu (ưu tiên) hoặc tài khoản client yêu cầu.
/// Trả `Ok(None)` = Main, `Ok(Some(id))` = sandbox, `Err` khi id không hợp lệ (không rơi về Main).
fn pick_finish_cli_account(
    linked: Option<&str>,
    requested: Option<&str>,
) -> Result<Option<String>, String> {
    let linked = linked.map(str::trim).filter(|s| !s.is_empty());
    let requested = requested.map(str::trim).filter(|s| !s.is_empty());
    normalize_cli_account(linked.or(requested))
}

/// Tài khoản CLI (Claude/Codex) của lượt vừa kết thúc:
/// - `Some(None)` = Main
/// - `Some(Some(id))` = Sandbox `id` (tự gắn lại liên kết `conversation_cli_account` phòng khi init chậm/hết hạn)
/// - `None` = không xác định được (id lỗi; không bao giờ tự rơi về Main)
fn finish_cli_account(
    kind: crate::cli_sandbox::CliKind,
    cid: &str,
    requested: Option<&str>,
) -> Option<Option<String>> {
    let linked = linked_cli_account_of(kind, cid);
    match pick_finish_cli_account(linked.as_deref(), requested) {
        Ok(account) => {
            if let Some(id) = account.as_deref() {
                link_conversation_cli_account(kind, Some(id), cid);
            }
            Some(account)
        }
        Err(e) => {
            eprintln!(
                "[CHAT] không xác định được tài khoản {} của '{cid}' khi kết thúc lượt: {e}",
                kind.provider_key()
            );
            None
        }
    }
}

/// Chốt trạng thái cuối của lượt chat, phát session mới và làm mới quota/limit
pub(super) fn finish_turn<P: Copy + Into<TurnProvider>>(
    ctx: &TurnCtx<P>,
    st: TurnState,
    is_ok: bool,
    stderr_msg: String,
    provider: P,
) {
    let provider = provider.into();
    let cli = match provider {
        TurnProvider::Cli(p) => Some(p),
        TurnProvider::OpenCode => None,
    };
    if st.tracked_id.is_empty() {
        return;
    }
    let state = &ctx.state;
    // Người dùng đã bấm dừng: lượt kết thúc ở trạng thái `stopped`, không phải lỗi và không tự gửi lại
    let stopped = was_stopped(state, &st.tracked_id);
    if let Ok(mut pids) = state.running_pids.lock() {
        pids.remove(&st.tracked_id);
    }
    crate::infra::store::delete_running_turn(&st.tracked_id);
    // `/compact` của agy: việc nén đã xong nếu transcript có CHECKPOINT sau lệnh compact,
    // dù lượt sau đó có thể lỗi định dạng function call.
    let compacted = !stopped
        && !is_ok
        && cli == Some(Provider::Agy)
        && ctx.prompt.trim() == "/compact"
        && agy_compact_checkpoint_written(&st.tracked_id);
    // agy: tiến trình thoát mã 0 nhưng lượt không có câu trả lời nào (thường do hết quota, lỗi không
    // được ghi vào transcript). Trước đây coi là thành công nên không hỏi/không hẹn gửi lại.
    // Claude: khi `rate_limit_event` báo rejected nhưng tiến trình thoát mã 0 và không có câu trả lời,
    // cũng coi là lỗi giới hạn để vào luồng gửi lại.
    let empty_answer =
        st.committed.trim().is_empty() && st.live.trim().is_empty() && !st.asked_question;
    let no_answer = !stopped
        && is_ok
        && !compacted
        && !ctx.autonomous
        && empty_answer
        && (cli == Some(Provider::Agy) || (cli == Some(Provider::ClaudeCli) && st.rate_limited));
    // Lỗi giới hạn in như văn bản trả lời (`error: ... RESOURCE_EXHAUSTED ...`, `AGY_ERROR: {...}`,
    // hoặc `You've hit your 5-hour limit...`), không qua result_error hay stderr: coi là lượt thất bại.
    let text_error = if let Some(provider) = cli.filter(|_| is_ok && !compacted && !stopped) {
        provider_text_error(provider, &st.committed)
            .or_else(|| provider_text_error(provider, &st.live))
    } else {
        None
    };
    let is_ok = !stopped && (is_ok || compacted) && !no_answer && text_error.is_none();
    let raw_for_verif = text_error
        .clone()
        .or_else(|| st.result_error.clone())
        .unwrap_or_else(|| stderr_msg.clone());
    // agy: nếu lượt thành công thì xóa cảnh báo cần xác minh (nếu có);
    // nếu lượt thất bại hoặc không có câu trả lời thì kiểm tra xem có phải `Verification Required` không.
    // Tài khoản agy của lượt: lượt sandbox chỉ đụng trạng thái xác minh/quota của chính tài khoản đó,
    // không bao giờ của Main. Không xác định được tài khoản (id lỗi) thì bỏ qua, không rơi về Main.
    let agy_account = if cli == Some(Provider::Agy) {
        finish_agy_account(&st.tracked_id, ctx.request.agy_account_id.as_deref())
    } else {
        None
    };
    // Tài khoản Claude/Codex của lượt: gắn lại liên kết nếu conversation mới init chậm/hết hạn,
    // và dùng để gán lỗi quota + làm mới quota đúng tài khoản (không chạm Main khi chạy sandbox).
    let cli_account = cli.and_then(cli_kind_of).and_then(|kind| {
        finish_cli_account(kind, &st.tracked_id, ctx.request.agy_account_id.as_deref())
    });
    let verification = match (&agy_account, stopped) {
        (Some(account), false) => {
            if is_ok {
                crate::agy_account::clear_verification_required_for(account);
                None
            } else {
                crate::agy_account::detect_for_chat_turn_for(
                    account,
                    &st.tracked_id,
                    &ctx.started_at,
                    &raw_for_verif,
                )
            }
        }
        _ => None,
    };
    let verification_url = verification
        .as_ref()
        .map(|v| v.url.clone())
        .unwrap_or_default();
    let is_verification_err = verification.is_some();
    let error = if is_ok || stopped {
        String::new()
    } else if let Some(v) = verification.as_ref() {
        v.display_message()
    } else if let Some(e) = text_error {
        e
    } else {
        let raw = st.result_error.clone().unwrap_or(stderr_msg);
        if no_answer || (raw.trim().is_empty() && st.rate_limited) {
            match cli {
                None => no_answer_reason_for("OpenCode", &[]),
                Some(Provider::Agy) => agy_no_answer_reason(),
                Some(Provider::ClaudeCli) => claude_no_answer_reason_for(cli_account.as_ref()),
                Some(Provider::Codex) => codex_no_answer_reason_for(cli_account.as_ref()),
            }
        } else {
            friendly_error(&raw)
        }
    };
    // Lượt xong nhưng còn tác vụ nền: stream giữ trạng thái đang chạy (`background_wait`) cho tới khi tác vụ xong
    // và lượt tự sinh (CLI đánh thức model) trả lời xong, thay vì báo `done` rồi im lặng.
    let waiting = is_ok && !stopped && !st.background_tasks.is_empty();
    let mut streaming_text = compose_text(&st.committed, &st.live);
    if compacted {
        streaming_text.push_str("\n\n✅ Đã nén ngữ cảnh (/compact) thành công.");
    }
    // Khi cần xác minh tài khoản thì KHÔNG hẹn tự gửi lại (gửi lại khi chưa xác minh vẫn sẽ 403)
    let retry_scheduled = !is_ok
        && !stopped
        && !ctx.autonomous
        && !is_verification_err
        && (no_answer || st.rate_limited || crate::chat::retry::is_rate_limit_error(&error));
    if retry_scheduled {
        let mut request = ctx.request.clone();
        request.conversation_id = st.tracked_id.clone();
        if let Some(Some(id)) = &cli_account {
            request.agy_account_id = Some(id.clone());
        }
        crate::chat::retry::schedule(
            state,
            request,
            provider_source(provider),
            &error,
            ctx.attempt + 1,
        );
    }
    let final_state = ChatTurnStreamState {
        conversation_id: st.tracked_id.clone(),
        project_path: ctx.cwd.clone(),
        user_prompt: ctx.prompt.clone(),
        streaming_text,
        is_running: waiting,
        active_step_type: if waiting {
            "background_wait".to_string()
        } else if is_ok {
            "done".to_string()
        } else if stopped {
            "stopped".to_string()
        } else if is_verification_err {
            "verification_required".to_string()
        } else {
            "error".to_string()
        },
        started_at: ctx.started_at.clone(),
        error,
        thinking_text: st.thinking_text,
        thinking_tokens: 0,
        awaiting_answer: false,
        verification_url,
        permission_request: None,
        background_tasks: if waiting {
            st.background_tasks
        } else {
            Vec::new()
        },
        provider: provider_source(provider).to_string(),
        model: if ctx.request.model.trim().is_empty() {
            ctx.model.clone()
        } else {
            ctx.request.model.trim().to_string()
        },
    };
    if let Ok(mut streams) = state.active_streams.lock() {
        streams.insert(st.tracked_id.clone(), final_state.clone());
    }
    state.broadcast_stream_state(&final_state);
    crate::delegation::on_child_turn_finished(
        state,
        &st.tracked_id,
        is_ok,
        stopped,
        waiting,
        &final_state.streaming_text,
        &final_state.error,
    );
    state.broadcast_session_update(&st.tracked_id);
    // Lượt từ webhook Zalo: gửi kết quả vào nhóm khi không còn lượt tự gửi lại và không còn tác vụ nền.
    // Lượt đang chờ tác vụ nền thì chưa gửi: kết quả cuối đến từ lượt tự sinh hoặc khi tác vụ nền kết thúc.
    if !retry_scheduled {
        let client_id = ctx.request.client_message_id.as_deref().unwrap_or_default();
        // Mỗi kênh tự nhận mã tin nhắn của mình (zalo:…, telegram:…); mã khác bị bỏ qua
        crate::zalobot::reply::on_turn_finished(
            client_id,
            &st.tracked_id,
            is_ok,
            &final_state.streaming_text,
            &final_state.error,
            stopped,
            waiting,
        );
        // agy hỏi (ASK_QUESTION): lượt đã kết thúc, mở tin câu hỏi thay vì gửi kết quả
        let asked = (cli == Some(Provider::Agy) && st.asked_question)
            .then(|| crate::chat::agy_cascade::pending_question_specs(&st.tracked_id))
            .flatten();
        match asked {
            Some(specs) => {
                let cid = st.tracked_id.clone();
                let app = state.clone();
                tokio::task::spawn_blocking(move || {
                    crate::telegram::question::open(&app, &cid, specs, true);
                });
            }
            None => crate::telegram::reply::on_turn_finished(
                client_id,
                &st.tracked_id,
                is_ok,
                &final_state.streaming_text,
                &final_state.error,
                stopped,
                waiting,
            ),
        }
    }
    // Lượt chat vừa kết thúc -> quota đã thay đổi, làm mới cache và phát nếu có khác biệt
    state.spawn_quotas_update(true, false);

    // Tin xếp hàng follow-up của cuộc hội thoại được gửi sau khi lượt này đã ghi trạng thái kết thúc
    // (trạng thái `is_running` đã được cập nhật ở trên). Dừng lượt cũng không xóa hàng này.
    queue::drain_follow_up(state, &st.tracked_id);
    crate::delegation::wake::kick(&st.tracked_id);

    if cli == Some(Provider::Agy) {
        spawn_agy_sync(st.tracked_id.clone(), 300);
        // Lượt vừa kết thúc (hoàn tất, lỗi hoặc bị dừng): lấy lại quota sau khi agy đã ghi nhận lượt
        if let Some(account) = &agy_account {
            crate::agy_account::request_refresh_for(account);
        }
    } else if let (Some(provider), Some(account)) = (cli, &cli_account) {
        // Claude và Codex: chỉ làm mới quota Main khi lượt chạy trên Main; lượt sandbox KHÔNG gọi
        // `quota_refresh::request` của Main (bài học agy).
        request_turn_quota_refresh(state, provider, None, account.as_deref());
    }

    let cleanup_state = state.clone();
    let cid_cleanup = st.tracked_id;
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_secs(6)).await;
        let mut removed = false;
        if let Ok(mut streams) = cleanup_state.active_streams.lock() {
            if let Some(s) = streams.get(&cid_cleanup) {
                // Còn yêu cầu duyệt (kế hoạch Claude) thì giữ stream để thẻ duyệt không biến mất
                if !s.is_running && s.permission_request.is_none() {
                    streams.remove(&cid_cleanup);
                    removed = true;
                }
            }
        }
        if removed {
            cleanup_state.broadcast_session_update(&cid_cleanup);
        }
    });
}

/// Thời gian chờ sau SIGTERM trước khi SIGKILL. agy bắt SIGTERM (có handler) nên không thoát khi chỉ nhận TERM.
const STOP_GRACE: std::time::Duration = std::time::Duration::from_secs(4);

/// Luồng theo dõi lượt chết bất ngờ (panic) trước khi kịp kết thúc lượt: gỡ dấu đang chạy và đưa stream về `error`,
/// để stream không bị kẹt ở trạng thái đang chạy mãi.
pub(super) fn mark_stream_crashed(state: &AppState, cid: &str) {
    if let Ok(mut pids) = state.running_pids.lock() {
        pids.remove(cid);
    }
    crate::infra::store::delete_running_turn(cid);
    let updated = state.active_streams.lock().ok().and_then(|mut m| {
        m.get_mut(cid).filter(|s| s.is_running).map(|s| {
            s.is_running = false;
            s.active_step_type = "error".to_string();
            s.error = "Lỗi nội bộ khi theo dõi lượt, hãy gửi lại".to_string();
            s.clone()
        })
    });
    if let Some(st) = updated {
        state.broadcast_stream_state(&st);
    }
    state.broadcast_session_update(cid);
    crate::delegation::wake::kick(cid);
}

fn process_alive(pid: u32) -> bool {
    std::process::Command::new("kill")
        .arg("-0")
        .arg(pid.to_string())
        .stderr(std::process::Stdio::null())
        .status()
        .map(|st| st.success())
        .unwrap_or(false)
}

/// Dừng tiến trình lượt chat và các tiến trình con: SIGTERM cho cả nhóm (pgid = pid khi khởi chạy
/// bằng `process_group(0)`) và cho chính PID (tiến trình cũ trước khi có nhóm riêng). Sau STOP_GRACE
/// nếu vẫn còn sống thì SIGKILL. Chạy trên luồng riêng để không chặn socket/REST.
pub(super) fn terminate_turn_process(pid: u32) {
    // pid 0 không phải tiến trình thật: `kill -- -0` sẽ gửi tín hiệu tới chính nhóm của server
    if pid == 0 {
        return;
    }
    let group = format!("-{pid}");
    let send = |sig: &str, target: &str| {
        let _ = std::process::Command::new("kill")
            .args(["-s", sig, "--", target])
            .stderr(std::process::Stdio::null())
            .status();
    };
    send("TERM", &group);
    send("TERM", &pid.to_string());
    std::thread::spawn(move || {
        let deadline = std::time::Instant::now() + STOP_GRACE;
        while std::time::Instant::now() < deadline {
            if !process_alive(pid) {
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(200));
        }
        if process_alive(pid) {
            tracing::warn!("Tiến trình lượt chat {pid} không thoát sau SIGTERM, gửi SIGKILL");
            let send = |sig: &str, target: &str| {
                let _ = std::process::Command::new("kill")
                    .args(["-s", sig, "--", target])
                    .stderr(std::process::Stdio::null())
                    .status();
            };
            send("KILL", &format!("-{pid}"));
            send("KILL", &pid.to_string());
        }
    });
}

/// Dừng lượt đang chạy của conversation. Với chuỗi (bàn giao), lượt có thể nằm ở thành viên đang hoạt động
/// trong khi giao diện giữ id của root: dừng mọi thành viên của chuỗi.
pub fn stop_chat_turn(state: &AppState, conversation_id: &str) -> bool {
    let cid = conversation_id.trim();
    if cid.is_empty() {
        return false;
    }
    let mut stopped = false;
    for id in super::thread::chain_conversation_ids(cid) {
        stopped |= stop_one_turn(state, &id);
    }
    stopped
}

fn stop_one_turn(state: &AppState, cid: &str) -> bool {
    if opencode_session::interrupt(cid) {
        return true;
    }
    // Lượt agy qua hub (RPC Cascade) không có tiến trình riêng: dừng bằng CancelCascadeInvocation
    if super::agy_cascade::stop_turn(state, cid) {
        return true;
    }
    let pid_opt = state
        .running_pids
        .lock()
        .ok()
        .and_then(|mut map| map.remove(cid));
    if let Ok(mut adopted) = state.adopted_turns.lock() {
        adopted.remove(cid);
    }
    // Người dùng dừng chủ động: lượt không còn được nhận lại sau khi server khởi động lại
    crate::infra::store::delete_running_turn(cid);
    clear_channel(state, cid);

    // Codex: `turn/interrupt` cho lượt; tiến trình app-server dùng chung được giữ lại
    let codex_interrupted = super::codex_session::interrupt(state, cid);

    // Claude (tiến trình sống nhiều lượt): dừng bằng interrupt và GIỮ tiến trình, như extension Claude Code.
    // Không có kênh đó thì dừng theo pid như trước.
    // Dừng cả tác vụ nền (đang chờ `background_wait` hoặc còn chạy sau khi dừng lượt)
    // Đang chờ duyệt kế hoạch/quyền (không còn hẹn giờ): dừng thì từ chối để tiến trình Claude không treo
    super::claude_channel::deny_pending_on_stop(state, cid);
    let stopped_tasks = super::claude_session::stop_background(cid);
    if !codex_interrupted && !super::claude_session::interrupt(cid) && !stopped_tasks {
        let Some(pid) = pid_opt else {
            return false;
        };
        terminate_turn_process(pid);
    }

    let mut updated_stream: Option<ChatTurnStreamState> = None;
    if let Ok(mut streams) = state.active_streams.lock() {
        if let Some(prev) = streams.get_mut(cid) {
            prev.is_running = false;
            prev.awaiting_answer = false;
            prev.permission_request = None;
            prev.background_tasks.clear();
            prev.active_step_type = "stopped".to_string();
            updated_stream = Some(prev.clone());
        }
    }
    if let Some(st) = updated_stream {
        state.broadcast_stream_state(&st);
        state.broadcast_session_update(cid);
        state.spawn_quotas_update(true, false);
    }
    true
}

/// Lượt đã bị người dùng dừng: luồng stream đang ở trạng thái `stopped` (đặt khi dừng, trước khi lượt kết thúc).
/// Dùng khi chốt lượt để không ghi đè thành lỗi (ví dụ `result` với `aborted_streaming` của Claude, hoặc lỗi rỗng của agy).
pub(super) fn was_stopped(state: &AppState, cid: &str) -> bool {
    state
        .active_streams
        .lock()
        .ok()
        .and_then(|streams| streams.get(cid).map(|s| s.active_step_type == "stopped"))
        .unwrap_or(false)
}

/// Lỗi giới hạn in ra như văn bản trả lời (`error: ...`, `AGY_ERROR: {...}`, hoặc
/// `You've hit your ... limit...` / `API Error: ...` của Claude).
/// Chỉ khớp khi bắt đầu bằng tiền tố lỗi của CLI và có mẫu giới hạn, để không nhầm với câu trả lời thường.
pub(crate) fn provider_text_error(provider: Provider, text: &str) -> Option<String> {
    let t = text.trim();
    if t.is_empty() {
        return None;
    }
    let lower = t.to_lowercase();
    let has_error_prefix = match provider {
        Provider::Agy => lower.starts_with("error:") || t.contains("AGY_ERROR:"),
        Provider::ClaudeCli => {
            lower.starts_with("you've hit your ")
                || lower.starts_with("api error:")
                || lower.starts_with("error:")
        }
        Provider::Codex => lower.starts_with("error:") || lower.starts_with("you've hit your "),
    };
    let is_agy_verification = provider == Provider::Agy
        && has_error_prefix
        && crate::agy_account::verification::is_verification_error_text(t);
    if is_agy_verification {
        return Some(t.chars().take(2048).collect());
    }
    if !has_error_prefix || !crate::chat::retry::is_rate_limit_error(t) {
        return None;
    }
    t.lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .map(|l| l.to_string())
}

#[cfg(test)]
pub(crate) fn agy_text_error(text: &str) -> Option<String> {
    provider_text_error(Provider::Agy, text)
}

fn quota_report_no_answer_reason(label: &str, report: crate::models::QuotaReport) -> String {
    let exhausted: Vec<(String, String, String)> = report
        .groups
        .iter()
        .flat_map(|g| {
            g.buckets
                .iter()
                .filter(|b| b.remaining_fraction <= 0.0)
                .map(move |b| {
                    (
                        g.display_name.clone(),
                        b.display_name.clone(),
                        b.reset_time.clone(),
                    )
                })
        })
        .collect();
    no_answer_reason_for(label, &exhausted)
}

/// Lý do khi lượt agy kết thúc không có phản hồi: nêu các hạn mức đã cạn (từ quota snapshot) nếu có.
pub(super) fn agy_no_answer_reason() -> String {
    quota_report_no_answer_reason("Agy", crate::scanner::agy_quota_report(false))
}

/// Lý do khi lượt Claude kết thúc với giới hạn mà không có thông điệp lỗi: nêu hạn mức đã cạn nếu có.
pub(super) fn claude_no_answer_reason() -> String {
    quota_report_no_answer_reason("Claude", crate::scanner::claude_quota_report())
}

/// Lý do không có câu trả lời của Claude theo đúng tài khoản:
/// Main dùng báo cáo quota Main; sandbox KHÔNG đọc nhầm quota Main (ghi nhãn tài khoản sandbox).
pub(super) fn claude_no_answer_reason_for(account: Option<&Option<String>>) -> String {
    match account {
        Some(None) => claude_no_answer_reason(),
        Some(Some(id)) => {
            let label = format!(
                "Claude · {}",
                cli_account_label(crate::cli_sandbox::CliKind::Claude, id)
            );
            no_answer_reason_for(&label, &[])
        }
        None => no_answer_reason_for("Claude", &[]),
    }
}

/// Lý do không có câu trả lời của Codex theo đúng tài khoản (sandbox ghi nhãn tài khoản).
pub(super) fn codex_no_answer_reason_for(account: Option<&Option<String>>) -> String {
    match account {
        Some(Some(id)) => {
            let label = format!(
                "Codex · {}",
                cli_account_label(crate::cli_sandbox::CliKind::Codex, id)
            );
            no_answer_reason_for(&label, &[])
        }
        _ => no_answer_reason_for("Codex", &[]),
    }
}

#[cfg(test)]
pub(crate) fn no_answer_reason(exhausted: &[(String, String, String)]) -> String {
    no_answer_reason_for("Agy", exhausted)
}

/// Thông điệp lỗi từ danh sách hạn mức đã cạn `(nhóm, cửa sổ, thời điểm reset RFC3339)`.
/// Không có hạn mức nào cạn thì ghi rõ lý do không rõ.
pub(crate) fn no_answer_reason_for(
    provider_label: &str,
    exhausted: &[(String, String, String)],
) -> String {
    if exhausted.is_empty() {
        return format!("{provider_label} kết thúc lượt mà không có phản hồi (lý do không rõ)");
    }
    let parts: Vec<String> = exhausted
        .iter()
        .map(
            |(group, window, reset)| match chrono::DateTime::parse_from_rfc3339(reset.trim()) {
                Ok(t) => format!(
                    "{group} · {window} (reset {})",
                    t.with_timezone(&chrono::Local).format("%d/%m %H:%M")
                ),
                Err(_) => format!("{group} · {window}"),
            },
        )
        .collect();
    format!("Hết quota: {}", parts.join("; "))
}

pub(super) fn friendly_error(msg: &str) -> String {
    if msg.contains("Malformed function call") {
        return "Agent trả về lệnh gọi công cụ sai định dạng (Malformed function call). Hãy gửi lại yêu cầu."
            .to_string();
    }
    msg.to_string()
}

/// Transcript của agy có CHECKPOINT ghi sau lệnh `/compact` gần nhất không.
/// Chỉ đọc 4MB cuối file để không tốn IO khi transcript lớn.
pub(super) fn agy_compact_checkpoint_written(conversation_id: &str) -> bool {
    use std::io::{Read, Seek, SeekFrom};

    let cid = conversation_id.trim();
    if cid.is_empty() || !cid.chars().all(|c| c.is_ascii_alphanumeric() || c == '-') {
        return false;
    }
    let Some(home) = std::env::var("HOME").ok() else {
        return false;
    };
    let path = Path::new(&home)
        .join(".gemini/antigravity/brain")
        .join(cid)
        .join(".system_generated/logs/transcript.jsonl");
    let Ok(mut file) = std::fs::File::open(&path) else {
        return false;
    };
    const TAIL_BYTES: u64 = 4 * 1024 * 1024;
    let Ok(len) = file.metadata().map(|m| m.len()) else {
        return false;
    };
    let start = len.saturating_sub(TAIL_BYTES);
    if file.seek(SeekFrom::Start(start)).is_err() {
        return false;
    }
    let mut raw = Vec::new();
    if file.read_to_end(&mut raw).is_err() {
        return false;
    }
    // Điểm cắt có thể nằm giữa ký tự UTF-8: dùng lossy để không mất cả đoạn
    let buf = String::from_utf8_lossy(&raw);
    let mut lines: Vec<&str> = buf.lines().collect();
    if start > 0 && !lines.is_empty() {
        // Dòng đầu có thể bị cắt dở
        lines.remove(0);
    }

    // Duyệt ngược: gặp CHECKPOINT trước khi gặp lệnh /compact nghĩa là nén đã xong
    let mut checkpoint_seen = false;
    for line in lines.iter().rev() {
        let Ok(v) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        match v.get("type").and_then(Value::as_str).unwrap_or("") {
            "CHECKPOINT" => checkpoint_seen = true,
            "USER_INPUT" => {
                let content = v.get("content").and_then(Value::as_str).unwrap_or("");
                if content.contains("/compact") {
                    return checkpoint_seen;
                }
            }
            _ => {}
        }
    }
    false
}

#[cfg(test)]
mod compact_tests {
    use super::*;

    #[test]
    fn detects_checkpoint_after_compact_input() {
        let dir = std::env::temp_dir().join(format!("muop-compact-test-{}", std::process::id()));
        let cid = "11111111-2222-3333-4444-555555555555";
        let logs = dir
            .join(".gemini/antigravity/brain")
            .join(cid)
            .join(".system_generated/logs");
        std::fs::create_dir_all(&logs).unwrap();
        let file = logs.join("transcript.jsonl");
        std::fs::write(
            &file,
            "{\"type\":\"USER_INPUT\",\"content\":\"hello\"}\n\
             {\"type\":\"USER_INPUT\",\"content\":\"<USER_REQUEST>\\n/compact\\n</USER_REQUEST>\"}\n\
             {\"type\":\"CHECKPOINT\",\"content\":\"# Resuming\"}\n",
        )
        .unwrap();
        // Khôi phục HOME sau test: các test khác trong cùng tiến trình đọc HOME
        let previous_home = std::env::var_os("HOME");
        std::env::set_var("HOME", &dir);
        assert!(agy_compact_checkpoint_written(cid));

        // Không có CHECKPOINT sau lệnh compact thì không tính là đã nén
        std::fs::write(
            &file,
            "{\"type\":\"USER_INPUT\",\"content\":\"<USER_REQUEST>/compact</USER_REQUEST>\"}\n\
             {\"type\":\"PLANNER_RESPONSE\",\"content\":\"x\"}\n",
        )
        .unwrap();
        assert!(!agy_compact_checkpoint_written(cid));
        assert!(!agy_compact_checkpoint_written("../etc"));
        match previous_home {
            Some(home) => std::env::set_var("HOME", home),
            None => std::env::remove_var("HOME"),
        }
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn agy_text_error_detects_quota_error_printed_as_answer() {
        let text = "error: Individual quota reached. Please upgrade your subscription. Resets in 102h27m7s.\nAGY_ERROR: {\"status\":\"RESOURCE_EXHAUSTED\"}";
        assert_eq!(
            agy_text_error(text).as_deref(),
            Some("error: Individual quota reached. Please upgrade your subscription. Resets in 102h27m7s.")
        );
        // Câu trả lời bình thường nhắc tới quota không bị nhầm
        assert_eq!(agy_text_error("Quota của dự án này là 10 GB."), None);
        // Lỗi khác không phải giới hạn
        assert_eq!(agy_text_error("error: file not found"), None);
        assert_eq!(agy_text_error(""), None);
    }

    #[test]
    fn agy_text_error_detects_verification_required_and_keeps_url() {
        let text = "error: Verification Required. Verify your account to continue.\nhttps://accounts.google.com/v3/signin/continue?plt=xyz";
        let detected = agy_text_error(text).expect("phải phát hiện lỗi xác minh");
        assert!(detected.contains("https://accounts.google.com/v3/signin/continue?plt=xyz"));
        let parsed = crate::agy_account::verification::parse_from_text(&detected)
            .expect("phải tách được URL xác minh");
        assert_eq!(
            parsed.url,
            "https://accounts.google.com/v3/signin/continue?plt=xyz"
        );
    }

    #[test]
    fn claude_text_error_detects_limit_error_printed_as_answer() {
        let text = "You've hit your 5-hour limit · resets 2:30am (Asia/Ho_Chi_Minh)";
        assert_eq!(
            provider_text_error(Provider::ClaudeCli, text).as_deref(),
            Some(text)
        );
        assert_eq!(
            provider_text_error(Provider::ClaudeCli, "API Error: 429 rate limit exceeded")
                .as_deref(),
            Some("API Error: 429 rate limit exceeded")
        );
        // Câu trả lời bình thường không bị nhầm
        assert_eq!(
            provider_text_error(Provider::ClaudeCli, "Bạn đã chạm rate limit khi gọi API."),
            None
        );
    }

    #[test]
    fn no_answer_reason_names_exhausted_quota() {
        let reason = no_answer_reason(&[(
            "Gemini Models (Google AI Pro)".to_string(),
            "Weekly Limit".to_string(),
            "2026-12-03T11:56:13Z".to_string(),
        )]);
        assert!(
            reason.starts_with("Hết quota: Gemini Models (Google AI Pro) · Weekly Limit (reset ")
        );
        // Lý do có chữ "quota" để luồng giới hạn nhận ra
        assert!(crate::chat::retry::is_rate_limit_error(&reason));
        assert!(no_answer_reason(&[]).contains("lý do không rõ"));
    }

    #[test]
    fn friendly_error_translates_malformed_call() {
        assert!(
            friendly_error("Malformed function call: Function call is empty")
                .contains("sai định dạng")
        );
        assert_eq!(friendly_error("boom"), "boom");
    }
}

#[cfg(all(test, unix))]
mod stop_tests {
    use super::*;
    use std::os::unix::process::CommandExt;

    /// Tiến trình bỏ qua SIGTERM và có tiến trình con (như agy): phải bị SIGKILL sau STOP_GRACE, cả con
    #[test]
    fn was_stopped_reads_only_the_stopped_marker() {
        let (_layer, io) = socketioxide::SocketIo::new_layer();
        let state = AppState::new(io);
        let mk = |step: &str| ChatTurnStreamState {
            conversation_id: "c".to_string(),
            project_path: String::new(),
            user_prompt: String::new(),
            streaming_text: String::new(),
            is_running: false,
            active_step_type: step.to_string(),
            started_at: String::new(),
            error: String::new(),
            thinking_text: String::new(),
            thinking_tokens: 0,
            awaiting_answer: false,
            verification_url: String::new(),
            permission_request: None,
            background_tasks: Vec::new(),
            ..Default::default()
        };
        state
            .active_streams
            .lock()
            .unwrap()
            .insert("c".to_string(), mk("stopped"));
        assert!(was_stopped(&state, "c"));
        state
            .active_streams
            .lock()
            .unwrap()
            .insert("c".to_string(), mk("error"));
        assert!(!was_stopped(&state, "c"));
        assert!(!was_stopped(&state, "khac"));
    }

    #[test]
    fn stop_kills_term_ignoring_process_and_children() {
        let mut child = std::process::Command::new("sh")
            .args(["-c", "trap '' TERM; sleep 600 & wait"])
            .process_group(0)
            .spawn()
            .expect("spawn sh");
        let pid = child.id();
        std::thread::sleep(std::time::Duration::from_millis(300));
        terminate_turn_process(pid);
        // Chờ đúng tiến trình thoát (có SIGKILL sau STOP_GRACE); status phải là bị kill bởi tín hiệu
        let status = child.wait().expect("wait child");
        assert!(!status.success(), "tiến trình không được thoát bình thường");
        std::thread::sleep(std::time::Duration::from_millis(300));
        let left = std::process::Command::new("sh")
            .args([
                "-c",
                &format!("pgrep -g {pid} >/dev/null && echo alive || echo dead"),
            ])
            .output()
            .expect("pgrep");
        assert_eq!(
            String::from_utf8_lossy(&left.stdout).trim(),
            "dead",
            "còn tiến trình con trong nhóm"
        );
    }
}

#[cfg(test)]
mod account_pick_tests {
    use super::*;
    use crate::agy_account::AccountKey;

    #[test]
    fn linked_account_wins_over_requested() {
        let got = pick_finish_account(Some("work-1"), Some("other")).unwrap();
        assert_eq!(got, AccountKey::Sandbox("work-1".into()));
    }

    #[test]
    fn requested_is_fallback_when_not_linked_yet() {
        let got = pick_finish_account(None, Some("work-1")).unwrap();
        assert_eq!(got, AccountKey::Sandbox("work-1".into()));
        let got = pick_finish_account(Some("  "), Some("work-1")).unwrap();
        assert_eq!(got, AccountKey::Sandbox("work-1".into()));
    }

    #[test]
    fn nothing_means_main_and_main_is_not_sandbox() {
        assert_eq!(pick_finish_account(None, None).unwrap(), AccountKey::Main);
        assert_eq!(
            pick_finish_account(Some(""), Some("")).unwrap(),
            AccountKey::Main
        );
        assert!(pick_finish_account(None, Some("work-1")).unwrap() != AccountKey::Main);
    }

    #[test]
    fn invalid_account_id_is_error_not_main() {
        assert!(pick_finish_account(None, Some("Bad Id!")).is_err());
    }

    #[test]
    fn cli_finish_account_picks_linked_over_requested_and_rejects_invalid() {
        assert_eq!(
            pick_finish_cli_account(Some("sb-111111111111"), Some("sb-222222222222")).unwrap(),
            Some("sb-111111111111".to_string())
        );
        assert_eq!(
            pick_finish_cli_account(None, Some("sb-222222222222")).unwrap(),
            Some("sb-222222222222".to_string())
        );
        assert_eq!(
            pick_finish_cli_account(Some("  "), Some("sb-222222222222")).unwrap(),
            Some("sb-222222222222".to_string())
        );
        assert_eq!(pick_finish_cli_account(None, None).unwrap(), None);
        assert_eq!(pick_finish_cli_account(None, Some("main")).unwrap(), None);
        // Id lỗi không bao giờ rơi về Main
        assert!(pick_finish_cli_account(None, Some("../bad")).is_err());
    }

    #[test]
    fn cli_sandbox_no_answer_reason_names_sandbox_without_main_quota() {
        let claude_sb = Some(Some("sb-0123456789ab".to_string()));
        let reason = claude_no_answer_reason_for(claude_sb.as_ref());
        assert!(reason.contains("Claude ·"), "{reason}");
        assert!(reason.contains("sb-0123456789ab"), "{reason}");

        let codex_sb = Some(Some("sb-abcdef012345".to_string()));
        let reason = codex_no_answer_reason_for(codex_sb.as_ref());
        assert!(reason.contains("Codex ·"), "{reason}");
        assert!(reason.contains("sb-abcdef012345"), "{reason}");
    }
}
