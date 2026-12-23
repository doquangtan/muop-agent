use super::*;

/// Đọc đầy đủ session kết hợp kiểm tra trạng thái active_streams hiện thời,
/// kèm model đã chọn (kèm mức) và trạng thái ghim của conversation
pub fn get_single_session_with_streams(
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ConversationSession> {
    let mut session = get_single_session_inner(session_id, active_streams)?;
    session.selected_model =
        crate::infra::store::conversation_model(session_id).unwrap_or_default();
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
    Some(session)
}

/// Đọc session thô theo đúng `session_id` (không gắn lại lane đệ quy, không redirect) — dùng nội bộ
/// khi đọc chi tiết worker `delegated_tasks` để tránh đệ quy vô hạn.
pub fn get_single_session_raw_no_redirect(
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ConversationSession> {
    let mut session = get_single_session_inner(session_id, active_streams)?;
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
            let (clean, had_context) = crate::delegation::strip_pm_context(&clean);
            step.content = clean;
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
        assert_eq!(steps[0].image_count, 1);
        assert_eq!(steps[1].step_type, "PM_EVENT");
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

pub(super) fn get_single_session_inner(
    session_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ConversationSession> {
    if let Some(session) = crate::claude::code::get_session(session_id, active_streams) {
        return Some(session);
    }
    if let Some(session) = codex_rollout::get_session(session_id, active_streams) {
        return Some(session);
    }
    let brain_dir = brain_root();

    let db_meta_map = load_conversation_summary_meta();
    // Nếu session_id là child subagent, tự động chuyển sang đọc session cha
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
    let transcript_path = session_dir.join(".system_generated/logs/transcript.jsonl");
    let meta = fs::metadata(&transcript_path).ok()?;
    let modified: DateTime<Utc> = meta.modified().unwrap_or(SystemTime::UNIX_EPOCH).into();

    let db_meta = db_meta_map.get(target_id);

    let parsed = parse_transcript_file(target_id, modified, db_meta)?;

    // Transcript của sub-agent, kể cả agent cháu do sub-agent gọi
    let raw_sessions = load_subagent_transcripts(
        &brain_dir,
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
    let hub_running =
        if !is_stream_running && !live_agy_cids.contains(target_id) && parsed.status == "running" {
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

    let lanes = build_subagent_lanes(&parsed, &raw_sessions, is_actually_running);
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
                    pm_mode: false,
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
        pending_plans: scan_pending_plans(&parsed.id),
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
    if let Some(mut page) = crate::claude::code::get_steps_page(session_id, before_step, limit) {
        strip_pm_context_in_steps(&mut page.steps);
        return Some(page);
    }
    if let Some(mut page) = codex_rollout::get_steps_page(session_id, before_step, limit) {
        strip_pm_context_in_steps(&mut page.steps);
        return Some(page);
    }
    let brain_dir = brain_root();
    let session_dir = brain_dir.join(session_id);
    if !session_dir.exists() {
        return None;
    }
    let transcript_path = session_dir.join(".system_generated/logs/transcript.jsonl");
    let meta = fs::metadata(&transcript_path).ok()?;
    let modified: DateTime<Utc> = meta.modified().unwrap_or(SystemTime::UNIX_EPOCH).into();

    let db_meta_map = load_conversation_summary_meta();
    let db_meta = db_meta_map.get(session_id);

    let parsed = parse_transcript_file(session_id, modified, db_meta)?;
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

        restore_truncated_fields(&mut map, step_index, path);
        let step = parse_single_agent_step(&map, step_index, file_modified);
        candidate_deque.push_back(step);
        if candidate_deque.len() > limit {
            candidate_deque.pop_front();
        }
    }

    let mut page_steps: Vec<AgentStep> = candidate_deque.into_iter().collect();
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
