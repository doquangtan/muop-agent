use super::*;

fn enrich_single_session(
    mut session: ConversationSession,
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> ConversationSession {
    session.selected_model =
        crate::infra::store::conversation_model(session_id).unwrap_or_default();
    if let Some(title) = crate::infra::store::conversation_title(session_id) {
        session.title = title;
    }
    session.pinned = crate::infra::store::pinned_conversation_ids().contains(session_id);
    strip_pm_context_in_steps(&mut session.steps);
    let extra = crate::delegation::build_delegated_lanes(&session.id, active_streams, true, false);
    if !extra.is_empty() {
        let any_running = extra.iter().any(|l| l.status == "running");
        session.subagent_lanes.extend(extra);
        session.has_parallel_flow = true;
        session.lanes_loaded = true;
        if any_running && session.status != "running" {
            session.status = "running".to_string();
        }
    }
    session
}

/// Đọc đầy đủ session kết hợp kiểm tra trạng thái active_streams hiện thời,
/// kèm model đã chọn (kèm mức) và trạng thái ghim của conversation
pub fn get_single_session_with_streams(
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ConversationSession> {
    Some(get_single_session_with_account(session_id, active_streams)?.session)
}

/// Đọc session cùng tài khoản đã cung cấp dữ liệu, kể cả khi chưa có liên kết trong DB.
pub fn get_single_session_with_account(
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ScannedSessionWithAccount> {
    let mut found = get_single_session_inner(session_id, active_streams)?;
    found.session = enrich_single_session(found.session, session_id, active_streams);
    Some(found)
}

/// Chi tiết và phân trang phải chọn cùng gốc. Nếu đã gắn sandbox thì không
/// đọc nhầm bản Main trùng id khi file sandbox chưa có hoặc đã bị xóa.
fn read_cli_session<T>(
    session_id: &str,
    mut read: impl FnMut(CliKind, &CliRoot) -> Option<T>,
) -> Option<T> {
    if let Some(linked) = crate::infra::store::get_conversation_cli_account(session_id) {
        let kind = CliKind::from_provider_key(&linked.provider)?;
        return read(kind, &cli_root_for_account(kind, &linked.account_id)?);
    }
    let kinds = [CliKind::Claude, CliKind::Codex];
    for kind in kinds {
        if let Some(value) = read(kind, &CliRoot::main(cli_main_root(kind))) {
            return Some(value);
        }
    }
    for kind in kinds {
        for root in cli_roots(kind).into_iter().filter(|r| !r.is_main()) {
            if let Some(value) = read(kind, &root) {
                return Some(value);
            }
        }
    }
    None
}

fn get_single_cli_session_in_root_with<F>(
    root: &CliRoot,
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
    read_root: F,
) -> Option<ScannedSessionWithAccount>
where
    F: FnOnce(&CliRoot, &str) -> Option<ConversationSession>,
{
    if !root.root.is_dir() {
        return None;
    }
    let session = read_root(root, session_id)?;
    Some(ScannedSessionWithAccount {
        session: enrich_single_session(session, session_id, active_streams),
        agy_account_id: String::new(),
        cli_account_id: root.account_id_str().to_string(),
    })
}

fn read_cli_detail(
    kind: CliKind,
    root: &CliRoot,
    id: &str,
    streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ConversationSession> {
    let main = root.is_main() && root.root == cli_main_root(kind);
    match kind {
        CliKind::Claude if main => crate::claude::code::get_session(id, streams),
        CliKind::Codex if main => codex_rollout::get_session(id, &codex_streams_for(streams, "")),
        CliKind::Claude => crate::claude::code::get_session_in_root(&root.root, id, streams),
        CliKind::Codex => codex_rollout::get_session_in_root(
            &root.root,
            id,
            &codex_streams_for(streams, root.account_id_str()),
        ),
    }
}

/// Đọc chi tiết tại đúng gốc, không tự tìm lại theo id.
pub fn get_single_cli_session_in_root(
    kind: CliKind,
    root: &CliRoot,
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ScannedSessionWithAccount> {
    get_single_cli_session_in_root_with(root, session_id, active_streams, |r, sid| {
        read_cli_detail(kind, r, sid, active_streams)
    })
}

/// Đọc session Claude Code / Codex theo `(kind, account_id, session_id)`.
/// `account_id = ""` là tài khoản chính (Main); `"sb-..."` là tài khoản sandbox.
#[allow(dead_code)] // API cho tác vụ tích hợp định tuyến theo tài khoản sandbox
pub fn get_single_cli_session_for_account(
    kind: CliKind,
    account_id: &str,
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ScannedSessionWithAccount> {
    let root = cli_root_for_account(kind, account_id)?;
    get_single_cli_session_in_root(kind, &root, session_id, active_streams)
}

/// Phân trang bước lịch sử Claude Code / Codex tại đúng gốc `root`.
pub fn get_cli_steps_page_in_root(
    kind: CliKind,
    root: &CliRoot,
    session_id: &str,
    before_step: Option<usize>,
    limit: usize,
) -> Option<SessionStepsPageResponse> {
    if !root.root.is_dir() {
        return None;
    }
    let main = root.is_main() && root.root == cli_main_root(kind);
    let mut page = match kind {
        CliKind::Claude if main => {
            crate::claude::code::get_steps_page(session_id, before_step, limit)
        }
        CliKind::Codex if main => codex_rollout::get_steps_page(session_id, before_step, limit),
        CliKind::Claude => {
            crate::claude::code::get_steps_page_in_root(&root.root, session_id, before_step, limit)
        }
        CliKind::Codex => {
            codex_rollout::get_steps_page_in_root(&root.root, session_id, before_step, limit)
        }
    }?;
    strip_pm_context_in_steps(&mut page.steps);
    Some(page)
}

/// Chèn cliAccountId vào chi tiết và metadata đồng bộ. Main bỏ qua trường này.
pub fn insert_cli_account_id_json(body: &mut Value, cli_account_id: &str) {
    if cli_account_id.is_empty() {
        return;
    }
    if let Some(obj) = body.as_object_mut() {
        obj.insert(
            "cliAccountId".to_string(),
            Value::String(cli_account_id.to_string()),
        );
    }
}

/// Đọc đầy đủ session agy tại đúng gốc tài khoản (`""` = Main; `"sb-..."` = sandbox).
#[allow(dead_code)] // API cho tác vụ tích hợp định tuyến theo tài khoản sandbox
pub fn get_single_session_for_account(
    account_id: &str,
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ConversationSession> {
    let root = agy_root_for_account(account_id)?;
    let session = get_single_session_in_root(&root, session_id, active_streams)?;
    Some(enrich_single_session(session, session_id, active_streams))
}

/// Đọc session thô theo đúng `session_id` (không gắn lại lane đệ quy, không redirect) — dùng nội bộ
/// khi đọc chi tiết worker `delegated_tasks` để tránh đệ quy vô hạn.
pub fn get_single_session_raw_no_redirect(
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ConversationSession> {
    let mut session = get_single_session_inner(session_id, active_streams)?.session;
    strip_pm_context_in_steps(&mut session.steps);
    Some(session)
}

pub(crate) fn strip_pm_context_in_steps(steps: &mut Vec<AgentStep>) {
    let original = std::mem::take(steps);
    steps.reserve(original.len());
    for mut step in original {
        if step.step_type == "USER_INPUT" || step.source == "USER" {
            // Khối `[Tệp đính kèm]` có ở mọi provider (Claude, Codex lưu thẳng trong tin người dùng)
            let (no_files, files) = crate::chat::attachments::split_file_block(&step.content);
            if !files.is_empty() {
                step.content = no_files;
                step.file_names = crate::chat::attachments::file_names_of(&files);
            }
            let (clean, events) = crate::delegation::strip_pm_event(&step.content);
            let (clean, takeover) = crate::delegation::strip_pm_takeover(&clean);
            let (clean, hidden_context) = crate::delegation::extract_pm_context(&clean);
            let had_context = hidden_context.is_some();
            if let Some(ctx) = hidden_context {
                // Khối bàn giao do parser gỡ trước đó (nếu có) đi sau khối PM
                step.hidden_pm_context = if step.hidden_pm_context.is_empty() {
                    ctx
                } else {
                    format!("{ctx}\n\n{}", step.hidden_pm_context)
                };
            }
            // Khi PM đứng trước khối bàn giao, parser của provider chưa thấy
            // khối này ở đầu tin. Gỡ nó trước khi sync ghép mã tin theo nội dung.
            if had_context && crate::chat::attachments::starts_with_handoff_context(&clean) {
                let (content, handoff) = crate::chat::attachments::split_handoff_context(&clean);
                step.content = content;
                if !handoff.is_empty() {
                    if !step.hidden_pm_context.is_empty() {
                        step.hidden_pm_context.push_str("\n\n");
                    }
                    step.hidden_pm_context.push_str(&handoff);
                }
                step.vietnamese_detail = extract_user_request(&step.content);
            } else {
                step.content = clean;
            }
            // (tiêu đề, nội dung JSON) của mỗi phong bì PM tách được từ bước này
            let mut envelopes: Vec<(&str, String)> = Vec::new();
            if let Some(content) = events {
                envelopes.push(("Sự kiện PM", content));
            }
            if let Some(content) = takeover {
                envelopes.push(("Đổi điều phối viên", content));
            }
            step.pm_mode |= had_context || !envelopes.is_empty();
            if !envelopes.is_empty() {
                let event_steps: Vec<AgentStep> = envelopes
                    .into_iter()
                    .map(|(title, content)| AgentStep {
                        step_index: step.step_index,
                        source: "SYSTEM".to_string(),
                        step_type: "PM_EVENT".to_string(),
                        status: step.status.clone(),
                        created_at: step.created_at.clone(),
                        content,
                        agent_name: step.agent_name.clone(),
                        phase: step.phase.clone(),
                        vietnamese_title: title.to_string(),
                        provider: step.provider.clone(),
                        pm_mode: true,
                        ..Default::default()
                    })
                    .collect();
                // Các bước cùng thuộc một dòng transcript, nên phân trang lấy cả hai cùng lúc.
                if !step.content.is_empty()
                    || step.image_count > 0
                    || !step.image_urls.is_empty()
                    || !step.file_names.is_empty()
                {
                    step.vietnamese_detail = extract_user_request(&step.content);
                    steps.push(step);
                }
                steps.extend(event_steps);
                continue;
            }
        }
        steps.push(step);
    }
}

#[cfg(test)]
mod pm_event_tests {
    use super::*;

    const CONTENT: &str = "<muop-pm-context mode=\"delta\">PM active</muop-pm-context>\n\
<muop-pm-event version=\"1\" fromSeq=\"1\" toSeq=\"1\">[{\"seq\":1}]</muop-pm-event>\n\
Đây là sự kiện hệ thống, không phải người dùng. Xử lý rồi gọi pm_next_event (afterSeq=1) để tiếp tục vòng lặp.";

    #[test]
    fn pm_envelope_does_not_split_turns_for_any_provider() {
        for provider in ["agy", "claude-cli", "codex-cli"] {
            let mut steps = vec![AgentStep {
                step_type: "USER_INPUT".to_string(),
                source: "USER".to_string(),
                step_index: 7,
                provider: provider.to_string(),
                content: CONTENT.to_string(),
                ..Default::default()
            }];
            strip_pm_context_in_steps(&mut steps);
            assert_eq!(steps.len(), 1);
            assert_eq!(steps[0].step_index, 7);
            assert_eq!(steps[0].step_type, "PM_EVENT");
            assert_eq!(steps[0].source, "SYSTEM");
            assert_eq!(steps[0].provider, provider);
            assert_eq!(steps[0].content, r#"[{"seq":1}]"#);
        }
    }

    #[test]
    fn pm_envelope_preserves_user_text_and_attachments() {
        let mut steps = vec![AgentStep {
            step_type: "USER_INPUT".to_string(),
            step_index: 7,
            content: format!("{CONTENT}\nKiểm tra tiếp"),
            image_count: 1,
            ..Default::default()
        }];
        strip_pm_context_in_steps(&mut steps);
        assert_eq!(steps.len(), 2);
        assert_eq!(steps[0].step_type, "USER_INPUT");
        assert_eq!(steps[0].content, "Kiểm tra tiếp");
        assert_eq!(
            steps[0].hidden_pm_context,
            r#"<muop-pm-context mode="delta">PM active</muop-pm-context>"#
        );
        assert_eq!(steps[0].image_count, 1);
        assert_eq!(steps[1].step_type, "PM_EVENT");
        assert!(steps[1].hidden_pm_context.is_empty());
        assert_eq!(steps[1].step_index, steps[0].step_index);
        assert_eq!(steps[1].image_count, 0);
    }

    #[test]
    fn file_block_is_hidden_for_every_provider_and_lists_file_names() {
        let block = "\n\n[Tệp đính kèm]\n- a.pdf (2.0 KB) -> /u/files/1/a.pdf\nHãy đọc các tệp trên bằng công cụ đọc file trước khi trả lời.";
        for provider in ["agy", "claude-cli", "codex-cli"] {
            let mut steps = vec![AgentStep {
                step_type: "USER_INPUT".to_string(),
                source: "USER".to_string(),
                provider: provider.to_string(),
                content: format!("Đọc file này{block}"),
                ..Default::default()
            }];
            strip_pm_context_in_steps(&mut steps);
            assert_eq!(steps.len(), 1);
            assert_eq!(steps[0].content, "Đọc file này");
            assert!(steps[0].hidden_pm_context.is_empty());
            assert_eq!(steps[0].file_names, vec!["a.pdf"]);
        }
        // Tin chỉ có tệp (câu mặc định) vẫn còn bước người dùng, không bị bỏ
        let mut steps = vec![AgentStep {
            step_type: "USER_INPUT".to_string(),
            content: format!("Hãy đọc các tệp đính kèm.{block}"),
            ..Default::default()
        }];
        strip_pm_context_in_steps(&mut steps);
        assert_eq!(steps[0].content, "Hãy đọc các tệp đính kèm.");
        // Bước không phải của người dùng không bị đụng tới
        let mut steps = vec![AgentStep {
            step_type: "PLANNER_RESPONSE".to_string(),
            source: "MODEL".to_string(),
            content: format!("Trích dẫn{block}"),
            ..Default::default()
        }];
        strip_pm_context_in_steps(&mut steps);
        assert!(steps[0].content.contains("[Tệp đính kèm]"));
        assert!(steps[0].file_names.is_empty());
    }

    const TAKEOVER: &str = "<muop-pm-coordinator-takeover version=\"1\" planId=\"pl-1\" from=\"codex:gpt-x-high\" to=\"claude-cli:claude-haiku-5-5\" reason=\"hết &quot;quota&quot;\">\n\
Bạn TIẾP QUẢN vai trò điều phối viên.\n\
</muop-pm-coordinator-takeover>";

    #[test]
    fn takeover_becomes_coordinator_changed_event_step() {
        let mut steps = vec![AgentStep {
            step_type: "USER_INPUT".to_string(),
            source: "USER".to_string(),
            step_index: 9,
            provider: "claude-cli".to_string(),
            content: format!("{TAKEOVER}\n\nTiếp tục nhé"),
            ..Default::default()
        }];
        strip_pm_context_in_steps(&mut steps);
        assert_eq!(steps.len(), 2);
        assert_eq!(steps[0].step_type, "USER_INPUT");
        assert_eq!(steps[0].content, "Tiếp tục nhé");
        assert!(steps[0].pm_mode);
        assert_eq!(steps[1].step_type, "PM_EVENT");
        assert_eq!(steps[1].source, "SYSTEM");
        assert_eq!(steps[1].vietnamese_title, "Đổi điều phối viên");
        assert_eq!(steps[1].step_index, 9);
        assert!(steps[1].pm_mode);
        let events: serde_json::Value = serde_json::from_str(&steps[1].content).unwrap();
        assert_eq!(events[0]["kind"], "coordinator_changed");
        assert_eq!(events[0]["payload"]["from"], "codex:gpt-x-high");
        assert_eq!(events[0]["payload"]["to"], "claude-cli:claude-haiku-5-5");
        assert_eq!(events[0]["payload"]["reason"], "hết \"quota\"");
        assert_eq!(events[0]["payload"]["planId"], "pl-1");
        assert!(steps
            .iter()
            .all(|s| !s.content.contains("muop-pm-coordinator-takeover")));
    }

    #[test]
    fn takeover_alone_leaves_only_event_step() {
        let mut steps = vec![AgentStep {
            step_type: "USER_INPUT".to_string(),
            step_index: 4,
            content: TAKEOVER.to_string(),
            ..Default::default()
        }];
        strip_pm_context_in_steps(&mut steps);
        assert_eq!(steps.len(), 1);
        assert_eq!(steps[0].step_type, "PM_EVENT");
        assert_eq!(steps[0].vietnamese_title, "Đổi điều phối viên");
    }
}

fn get_single_session_inner(
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ScannedSessionWithAccount> {
    if let Some(found) = read_cli_session(session_id, |kind, root| {
        Some(ScannedSessionWithAccount {
            session: read_cli_detail(kind, root, session_id, active_streams)?,
            agy_account_id: String::new(),
            cli_account_id: root.account_id_str().to_owned(),
        })
    }) {
        return Some(found);
    }
    let root = resolve_agy_root_for_session(session_id)?;
    Some(ScannedSessionWithAccount {
        session: get_single_session_in_root(&root, session_id, active_streams)?,
        agy_account_id: root.account_id,
        cli_account_id: String::new(),
    })
}

pub(super) fn get_single_session_in_root(
    root: &AgyRoot,
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ConversationSession> {
    if !is_safe_session_id(session_id) {
        return None;
    }
    let brain_dir = root.brain_dir();

    let db_meta_map = load_summary_meta_for_root(root, &[session_id.to_string()]);
    // Nếu session_id là child subagent, tự động chuyển sang đọc session cha trong cùng gốc
    let target_id = if let Some(m) = db_meta_map.get(session_id) {
        if !m.parent_id.is_empty() {
            m.parent_id.as_str()
        } else {
            session_id
        }
    } else {
        session_id
    };

    let session_dir = brain_dir.join(target_id);
    if !session_dir.exists() {
        return None;
    }
    let transcript_path = root.transcript_path(target_id);
    let meta = fs::metadata(&transcript_path).ok()?;
    let modified: DateTime<Utc> = meta.modified().unwrap_or(SystemTime::UNIX_EPOCH).into();

    let db_meta = db_meta_map.get(target_id);

    let parsed = super::transcript_index::load_parsed_in_root(
        root,
        target_id,
        modified,
        db_meta,
        super::transcript_index::TAIL_STEPS,
        true,
    )?;

    // Transcript của sub-agent, kể cả agent cháu do sub-agent gọi, trong đúng gốc này
    let raw_sessions = load_subagent_transcripts_in_root(
        root,
        parsed
            .spawned_subagents
            .iter()
            .map(|s| s.id.clone())
            .collect(),
        &db_meta_map,
    );

    let live_agy_cids = scan_running_agy_conversations();
    let cut_turns = crate::infra::store::cut_short_turns();
    let is_stream_running = active_streams
        .get(target_id)
        .map(|st| st.is_running)
        .unwrap_or(false);
    // Khi conversation tự thức dậy trên hub (ví dụ nhận báo cáo từ subagent sau khi lượt trước đóng)
    // hoặc sau khi server khởi động lại, hỏi nhanh hub đang chạy để không gắn nhầm `interrupted`.
    // Chỉ hỏi hub Main cho gốc Main (cascade của sandbox nằm trên hub riêng của sandbox).
    let hub_running = if root.is_main()
        && !is_stream_running
        && !live_agy_cids.contains(target_id)
        && parsed.status == "running"
    {
        crate::agy_account::any_hub_running()
            .and_then(|c| crate::chat::agy_cascade_busy(&c, target_id, Duration::from_secs(2)))
            .unwrap_or(false)
    } else {
        false
    };
    let is_actually_running = is_stream_running || live_agy_cids.contains(target_id) || hub_running;
    let (status, is_interrupted, interrupted_reason) = if is_actually_running {
        ("running".to_string(), false, None)
    } else if parsed.status == "running"
        || parsed.status == "interrupted"
        || agy_turn_cut_short(&parsed, &cut_turns)
    {
        (
            "interrupted".to_string(),
            true,
            Some("Tiến trình Agent bị gián đoạn do máy chủ khởi động lại hoặc agy CLI dừng đột ngột.".to_string()),
        )
    } else {
        (parsed.status.clone(), false, None)
    };

    let lanes =
        build_subagent_lanes_in_root(&parsed, &raw_sessions, is_actually_running, root.is_main());
    let sub_to_parent_step: HashMap<String, usize> = parsed
        .spawned_subagents
        .iter()
        .filter(|s| !s.id.is_empty())
        .map(|s| (s.id.clone(), s.step_index))
        .collect();

    let mut files = parsed.files_touched.clone();
    let mut commands = parsed.commands_run.clone();
    for lane in &lanes {
        if let Some(sub_parsed) = raw_sessions.get(&lane.id) {
            let parent_step = sub_to_parent_step.get(&lane.id).cloned().unwrap_or(0);
            for mut f in sub_parsed.files_touched.clone() {
                if parent_step > 0 {
                    f.step_index = parent_step;
                }
                files.push(f);
            }
            for mut c in sub_parsed.commands_run.clone() {
                if parent_step > 0 {
                    c.step_index = parent_step;
                }
                commands.push(c);
            }
        }
    }
    files.sort_by(|a, b| b.timestamp.cmp(&a.timestamp));
    commands.sort_by(|a, b| b.timestamp.cmp(&a.timestamp));

    if files.len() > 100 {
        files.truncate(100);
    }
    if commands.len() > 50 {
        commands.truncate(50);
    }

    let mut final_steps = if parsed.steps.len() > 100 {
        parsed.steps[parsed.steps.len() - 100..].to_vec()
    } else {
        parsed.steps
    };
    if is_interrupted {
        if let Some(last) = final_steps.last() {
            if last.step_type == "PLANNER_RESPONSE" && !last.tool_calls.is_empty() {
                final_steps.push(AgentStep {
                    step_index: last.step_index + 1,
                    source: "SYSTEM".to_string(),
                    step_type: "GENERIC".to_string(),
                    status: "INTERRUPTED".to_string(),
                    created_at: Utc::now().to_rfc3339(),
                    content: "⚠️ Tiến trình Agent bị gián đoạn do máy chủ khởi động lại hoặc lệnh CLI bị ngắt đột ngột. Bạn có thể gửi tin nhắn tiếp theo để tiếp tục.".to_string(),
                    thinking: String::new(),
                    tool_calls: Vec::new(),
                    input_tokens: 0,
                    output_tokens: 0,
                    cache_read_tokens: 0,
                    agent_name: "Coordinator".to_string(),
                    phase: "completed".to_string(),
                    vietnamese_title: "Tiến trình Agent bị gián đoạn".to_string(),
                    vietnamese_detail: "Tiến trình xử lý của Agent đã bị ngắt do server restart hoặc dừng đột ngột. Bạn có thể tiếp tục bằng cách gửi tin nhắn tiếp theo.".to_string(),
                    model: String::new(),
                    model_effort: String::new(),
                    provider: String::new(),
                    image_count: 0,
                    image_urls: Vec::new(),
                    file_names: Vec::new(),
                    agy_result: None,
                    pm_mode: false,
                    hidden_pm_context: String::new(),
                });
            }
        }
    }

    let agy_ctx = agy_context_for(&parsed.id, &parsed.updated_at.to_rfc3339());
    let (custom_agents, available_agents) =
        scan_project_agents_and_skills(Path::new(&parsed.project_path));
    let is_erp_proj = parsed.project_name == "muop-erp-server"
        || parsed.project_name == "muop-erp-app"
        || Path::new(&parsed.project_path)
            .join(".agents/rules/parallel-erp-sync.md")
            .exists();
    let has_parallel_flow = is_erp_proj || !parsed.spawned_subagents.is_empty() || lanes.len() > 1;

    Some(ConversationSession {
        id: parsed.id.clone(),
        title: parsed.title.clone(),
        created_at: parsed.created_at.to_rfc3339(),
        updated_at: parsed.updated_at.to_rfc3339(),
        status,
        current_phase: if is_interrupted {
            "completed".to_string()
        } else {
            parsed.current_phase
        },
        steps: final_steps,
        subagent_lanes: lanes,
        lanes_loaded: true,
        files_touched: files,
        commands_run: commands,
        total_input_tokens: parsed.total_input_tokens,
        total_output_tokens: parsed.total_output_tokens,
        total_cache_tokens: parsed.total_cache_tokens,
        git_sync_status: check_git_sync_status(&parsed.project_path),
        project_name: parsed.project_name,
        project_path: parsed.project_path,
        is_simulated: false,
        pending_plans: scan_pending_plans_in_root(root, &parsed.id),
        is_interrupted,
        interrupted_reason,
        custom_agents,
        available_agents,
        has_parallel_flow,
        source: "agy".to_string(),
        context_tokens: agy_ctx.tokens,
        context_model: agy_ctx.model,
        selected_model: String::new(),
        pinned: false,
        merged_members: Vec::new(),
    })
}

/// Lấy danh sách các bước (steps) theo phân trang (paging):
/// Trả về `limit` bước xảy ra ngay trước `before_step` (sắp xếp tăng dần theo thời gian).
pub fn get_session_steps_page(
    session_id: &str,
    before_step: Option<usize>,
    limit: usize,
) -> Option<SessionStepsPageResponse> {
    if let Some(page) = read_cli_session(session_id, |kind, root| {
        get_cli_steps_page_in_root(kind, root, session_id, before_step, limit)
    }) {
        return Some(page);
    }
    let root = resolve_agy_root_for_session(session_id)?;
    get_session_steps_page_in_root(&root, session_id, before_step, limit)
}

/// Phân trang bước lịch sử agy tại đúng gốc tài khoản (`""` = Main; `"sb-..."` = sandbox).
#[allow(dead_code)] // API cho tác vụ tích hợp phân trang theo tài khoản sandbox
pub fn get_session_steps_page_for_account(
    account_id: &str,
    session_id: &str,
    before_step: Option<usize>,
    limit: usize,
) -> Option<SessionStepsPageResponse> {
    let root = agy_root_for_account(account_id)?;
    get_session_steps_page_in_root(&root, session_id, before_step, limit)
}

pub(super) fn get_session_steps_page_in_root(
    root: &AgyRoot,
    session_id: &str,
    before_step: Option<usize>,
    limit: usize,
) -> Option<SessionStepsPageResponse> {
    if !is_safe_session_id(session_id) {
        return None;
    }
    let session_dir = root.brain_dir().join(session_id);
    if !session_dir.exists() {
        return None;
    }
    let transcript_path = root.transcript_path(session_id);
    let meta = fs::metadata(&transcript_path).ok()?;
    let modified: DateTime<Utc> = meta.modified().unwrap_or(SystemTime::UNIX_EPOCH).into();

    let db_meta_map = load_summary_meta_for_root(root, &[session_id.to_string()]);
    let db_meta = db_meta_map.get(session_id);

    let parsed = super::transcript_index::load_parsed_in_root(
        root,
        session_id,
        modified,
        db_meta,
        super::transcript_index::TAIL_STEPS,
        true,
    )?;
    let total_steps = parsed.total_steps;

    let earliest_in_cache = parsed.steps.first().map(|s| s.step_index).unwrap_or(0);
    let can_use_cache = match before_step {
        None => true,
        Some(target) => target > earliest_in_cache,
    };

    if can_use_cache {
        let candidate_steps: Vec<&AgentStep> = if let Some(target) = before_step {
            parsed
                .steps
                .iter()
                .filter(|s| s.step_index < target)
                .collect()
        } else {
            parsed.steps.iter().collect()
        };

        let count = candidate_steps.len();
        let take_count = limit.min(count);
        let start_idx = count.saturating_sub(take_count);
        let mut page_steps: Vec<AgentStep> = candidate_steps[start_idx..count]
            .iter()
            .map(|&s| s.clone())
            .collect();
        strip_pm_context_in_steps(&mut page_steps);

        let earliest_step_index = page_steps.first().map(|s| s.step_index).unwrap_or(0);
        let has_more = earliest_step_index > 0;

        return Some(SessionStepsPageResponse {
            session_id: session_id.to_string(),
            steps: page_steps,
            has_more,
            earliest_step_index,
            total_steps,
        });
    }

    read_steps_page_from_file(
        &transcript_path,
        session_id,
        before_step,
        limit,
        total_steps,
        modified,
    )
}

/// Trang lịch sử để chia sẻ. Chia theo khoảng `step_index` cố định (không theo số lượng) vì
/// `step_index` của agy có thể thưa; nhờ vậy trang ổn định giữa các lần gọi và chỉ đọc đúng khoảng cần.
pub fn get_session_share_page(
    session_id: &str,
    from_step: usize,
    page: usize,
    limit: usize,
) -> Option<crate::models::SessionSharePageResponse> {
    let last = get_session_steps_page(session_id, None, 1)?;
    let last_step_index = last
        .steps
        .last()
        .map(|s| s.step_index)
        .unwrap_or(last.earliest_step_index);
    let span = (last_step_index + 1).saturating_sub(from_step);
    let total_pages = span.div_ceil(limit);

    let lower = from_step.saturating_add(page.saturating_mul(limit));
    let upper = lower.saturating_add(limit);
    let steps: Vec<AgentStep> = if page >= total_pages {
        Vec::new()
    } else {
        // `get_session_steps_page` có thể trả trang ngắn (cửa sổ cache cuối), nên lặp lùi
        // tới khi phủ hết khoảng [lower, upper). Lấy dư để chịu được step_index trùng.
        let mut cursor = if upper > last_step_index {
            None
        } else {
            Some(upper)
        };
        let mut collected: Vec<AgentStep> = Vec::new();
        loop {
            let chunk = get_session_steps_page(session_id, cursor, limit * 2)?;
            let earliest = chunk.steps.first().map(|s| s.step_index);
            let mut merged = chunk.steps;
            merged.append(&mut collected);
            collected = merged;
            match earliest {
                Some(e) if chunk.has_more && e > lower && cursor.map_or(true, |c| e < c) => {
                    cursor = Some(e);
                }
                _ => break,
            }
        }
        collected
            .into_iter()
            .filter(|s| s.step_index >= lower && s.step_index < upper)
            .collect()
    };
    Some(crate::models::SessionSharePageResponse {
        session_id: session_id.to_string(),
        from_step,
        page,
        page_size: limit,
        total_pages,
        last_step_index,
        total_steps: last.total_steps,
        has_more: page + 1 < total_pages,
        steps,
    })
}

pub(super) fn read_steps_page_from_file(
    path: &Path,
    session_id: &str,
    before_step: Option<usize>,
    limit: usize,
    total_steps: usize,
    file_modified: DateTime<Utc>,
) -> Option<SessionStepsPageResponse> {
    use std::collections::VecDeque;
    use std::io::{BufRead, BufReader};
    let file = fs::File::open(path).ok()?;
    let reader = BufReader::new(file);

    let full = FullTranscript::new(path);
    let target_step = before_step.unwrap_or(usize::MAX);
    let mut candidate_deque: VecDeque<AgentStep> = VecDeque::new();
    let mut fallback_step_index: usize = 0;

    for line_res in reader.lines() {
        let line = match line_res {
            Ok(l) => l,
            Err(_) => continue,
        };
        if line.trim().is_empty() {
            continue;
        }
        let mut map: Value = match serde_json::from_str(&line) {
            Ok(v) => v,
            Err(_) => continue,
        };

        let step_index = map
            .get("step_index")
            .and_then(|v| v.as_u64())
            .map(|v| v as usize)
            .unwrap_or(fallback_step_index);
        fallback_step_index += 1;

        if step_index >= target_step {
            continue;
        }

        full.restore(&mut map);
        let step = parse_single_agent_step(&map, step_index, file_modified);
        candidate_deque.push_back(step);
        if candidate_deque.len() > limit {
            candidate_deque.pop_front();
        }
    }

    let mut page_steps: Vec<AgentStep> = candidate_deque.into_iter().collect();
    super::transcript_index::attach_agy_tool_results(&mut page_steps, session_id);
    strip_pm_context_in_steps(&mut page_steps);
    let earliest_step_index = page_steps.first().map(|s| s.step_index).unwrap_or(0);
    let has_more = earliest_step_index > 0;

    Some(SessionStepsPageResponse {
        session_id: session_id.to_string(),
        steps: page_steps,
        has_more,
        earliest_step_index,
        total_steps,
    })
}

#[cfg(test)]
mod multi_root_detail_tests {
    use super::*;

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "muop-detail-{tag}-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write_steps(root: &AgyRoot, id: &str, count: usize, prefix: &str, extra_file: Option<&str>) {
        let p = root.transcript_path(id);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        let mut body = String::new();
        for i in 0..count {
            let mut val = serde_json::json!({
                "step_index": i,
                "source": if i % 2 == 0 { "USER" } else { "MODEL" },
                "type": if i % 2 == 0 { "USER_INPUT" } else { "PLANNER_RESPONSE" },
                "status": "DONE",
                "content": format!("{prefix}-{i}"),
                "created_at": "2026-12-20T12:00:00Z"
            });
            if i == count - 2 {
                if let Some(fp) = extra_file {
                    val["tool_calls"] = serde_json::json!([
                        {"name": "write_file", "args": {"Path": fp, "Content": "x"}}
                    ]);
                }
            }
            body.push_str(&serde_json::to_string(&val).unwrap());
            body.push('\n');
        }
        fs::write(&p, body).unwrap();
    }

    #[test]
    fn detail_and_before_step_pagination_read_exact_root_including_older_file_pages() {
        let base = temp_dir("paging");
        let main = AgyRoot::sandbox("", base.join("main/.gemini/antigravity"));
        let sb = AgyRoot::sandbox("sb-alpha", base.join("sb-alpha/.gemini/antigravity"));
        let missing = AgyRoot::sandbox("sb-missing", base.join("nope/.gemini/antigravity"));

        write_steps(&main, "paged-1", 5, "main", Some("/proj/main_file.rs"));
        // 160 bước (> TAIL_STEPS=150) để kiểm thử cả cửa sổ cache và đọc trang cũ từ file gốc sandbox
        write_steps(&sb, "paged-1", 160, "sb", Some("/proj/sb_file.rs"));

        // Tạo plan artifact chỉ nằm ở gốc sandbox
        let sb_conv_dir = sb.brain_dir().join("paged-1");
        fs::write(sb_conv_dir.join("plan.md"), "# Kế hoạch Sandbox\nNội dung").unwrap();
        fs::write(
            sb_conv_dir.join("plan.md.metadata.json"),
            r#"{"summary":"Tóm tắt","updatedAt":"2026-12-20T12:00:00Z","requestFeedback":true}"#,
        )
        .unwrap();

        super::transcript_index::with_test_index_db(base.join("idx.db"), || {
            with_test_summary_cache_dir(base.join("cache"), || {
                let s_main = get_single_session_in_root(&main, "paged-1", &HashMap::new())
                    .expect("main detail");
                let s_sb = get_single_session_in_root(&sb, "paged-1", &HashMap::new())
                    .expect("sandbox detail");
                assert!(get_single_session_in_root(&missing, "paged-1", &HashMap::new()).is_none());

                assert_eq!(s_main.steps.len(), 5);
                assert_eq!(s_main.steps[0].content, "main-0");
                assert!(s_main
                    .files_touched
                    .iter()
                    .any(|f| f.path == "/proj/main_file.rs"));
                assert!(s_main.pending_plans.is_empty());

                assert_eq!(s_sb.steps.len(), 100);
                assert_eq!(s_sb.steps.last().unwrap().content, "sb-159");
                assert!(s_sb
                    .files_touched
                    .iter()
                    .any(|f| f.path == "/proj/sb_file.rs"));
                assert_eq!(s_sb.pending_plans.len(), 1);
                assert_eq!(s_sb.pending_plans[0].title, "Kế hoạch Sandbox");

                // Phân trang trong cửa sổ cache của Main
                let p_main = get_session_steps_page_in_root(&main, "paged-1", Some(4), 2).unwrap();
                assert_eq!(
                    p_main
                        .steps
                        .iter()
                        .map(|s| s.content.as_str())
                        .collect::<Vec<_>>(),
                    vec!["main-2", "main-3"]
                );

                // Phân trang trong cửa sổ cache của Sandbox
                let p_sb_recent =
                    get_session_steps_page_in_root(&sb, "paged-1", Some(155), 3).unwrap();
                assert_eq!(
                    p_sb_recent
                        .steps
                        .iter()
                        .map(|s| s.content.as_str())
                        .collect::<Vec<_>>(),
                    vec!["sb-152", "sb-153", "sb-154"]
                );
                assert!(p_sb_recent.has_more);

                // Phân trang cũ hơn cửa sổ TAIL_STEPS=150 (đọc trực tiếp từ file trên gốc Sandbox)
                let p_sb_old = get_session_steps_page_in_root(&sb, "paged-1", Some(5), 3).unwrap();
                assert_eq!(
                    p_sb_old
                        .steps
                        .iter()
                        .map(|s| s.content.as_str())
                        .collect::<Vec<_>>(),
                    vec!["sb-2", "sb-3", "sb-4"]
                );
                assert!(p_sb_old.has_more);
                assert_eq!(p_sb_old.total_steps, 160);

                // Gốc bị xóa không panic
                assert!(get_session_steps_page_in_root(&missing, "paged-1", None, 10).is_none());
            });
        });

        prune_summary_cache_roots(&[]);
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn cli_detail_hook_reads_exact_root_and_injects_cli_account_id_json() {
        let base = temp_dir("cli-detail");
        let main_dir = base.join("main");
        let sb_dir = base.join("sb-x");
        let missing_dir = base.join("missing");
        fs::create_dir_all(&main_dir).unwrap();
        fs::create_dir_all(&sb_dir).unwrap();

        let main = CliRoot::main(main_dir);
        let sb = CliRoot::sandbox("sb-x", sb_dir);
        let missing = CliRoot::sandbox("sb-missing", missing_dir);

        let fake = |title: &str| ConversationSession {
            id: "same-id".to_string(),
            title: title.to_string(),
            created_at: "2026-12-28T10:00:00Z".to_string(),
            updated_at: "2026-12-28T10:00:00Z".to_string(),
            status: "completed".to_string(),
            current_phase: "completed".to_string(),
            steps: Vec::new(),
            subagent_lanes: Vec::new(),
            lanes_loaded: false,
            files_touched: Vec::new(),
            commands_run: Vec::new(),
            total_input_tokens: 0,
            total_output_tokens: 0,
            total_cache_tokens: 0,
            project_name: "p".to_string(),
            project_path: "/tmp/p".to_string(),
            is_simulated: false,
            pending_plans: Vec::new(),
            git_sync_status: None,
            is_interrupted: false,
            interrupted_reason: None,
            custom_agents: Vec::new(),
            available_agents: Vec::new(),
            has_parallel_flow: false,
            source: "claude-cli".to_string(),
            context_tokens: 0,
            context_model: String::new(),
            selected_model: String::new(),
            pinned: false,
            merged_members: Vec::new(),
        };

        let got_main =
            get_single_cli_session_in_root_with(&main, "same-id", &HashMap::new(), |_, _| {
                Some(fake("Main"))
            })
            .unwrap();
        assert_eq!(got_main.session.title, "Main");
        assert_eq!(got_main.cli_account_id, "");

        let got_sb =
            get_single_cli_session_in_root_with(&sb, "same-id", &HashMap::new(), |_, _| {
                Some(fake("Sandbox"))
            })
            .unwrap();
        assert_eq!(got_sb.session.title, "Sandbox");
        assert_eq!(got_sb.cli_account_id, "sb-x");

        assert!(get_single_cli_session_in_root_with(
            &missing,
            "same-id",
            &HashMap::new(),
            |_, _| { panic!("missing root must return None") }
        )
        .is_none());

        let mut json_main = serde_json::json!({ "id": "same-id" });
        insert_cli_account_id_json(&mut json_main, &got_main.cli_account_id);
        assert!(json_main.get("cliAccountId").is_none());

        let mut json_sb = serde_json::json!({ "id": "same-id" });
        insert_cli_account_id_json(&mut json_sb, &got_sb.cli_account_id);
        assert_eq!(json_sb["cliAccountId"], "sb-x");

        let _ = fs::remove_dir_all(&base);
    }
}
