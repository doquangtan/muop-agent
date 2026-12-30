use super::*;

/// Phiên conversation kèm mã tài khoản agy (`agyAccountId`) và mã tài khoản CLI sandbox
/// (`cliAccountId`: rỗng = Main hoặc provider khác).
/// Dùng struct bọc này để giữ nguyên `ConversationSession` (tránh thêm trường bắt buộc vào ~9 struct literal).
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScannedSessionWithAccount {
    #[serde(flatten)]
    pub session: ConversationSession,
    #[serde(default)]
    pub agy_account_id: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub cli_account_id: String,
}

/// Tra mã tài khoản CLI sandbox (`""` = Main / không tìm thấy; `"sb-..."` = sandbox) của một conversation.
pub fn cli_session_account_id(session_id: &str) -> String {
    if let Some(linked) = crate::infra::store::get_conversation_cli_account(session_id) {
        return linked.account_id;
    }
    crate::claude::code::resolve_root_of(session_id)
        .or_else(|| codex_rollout::resolve_root_of(session_id))
        .and_then(|(root, _)| root.account_id)
        .unwrap_or_default()
}

/// Quét và gộp phiên Claude Code / Codex trên danh sách `roots` (Main + mọi gốc sandbox).
/// - Bỏ qua gốc không tồn tại trên đĩa.
/// - Gắn `cli_account_id` đúng theo gốc đã quét.
/// - Hai gốc trùng `session.id` vẫn được giữ thành hai phần tử riêng biệt (không ghi đè nhau).
pub fn scan_cli_sessions_in_roots<F>(
    roots: &[CliRoot],
    mut read_root: F,
) -> Vec<ScannedSessionWithAccount>
where
    F: FnMut(&CliRoot) -> Vec<ConversationSession>,
{
    let mut out = Vec::new();
    for root in roots {
        if !root.root.is_dir() {
            continue;
        }
        let account_id = root.account_id_str().to_string();
        for session in read_root(root) {
            out.push(ScannedSessionWithAccount {
                session,
                agy_account_id: String::new(),
                cli_account_id: account_id.clone(),
            });
        }
    }
    out
}

/// Tra mã tài khoản agy (`""` = Main / không tìm thấy; `"sb-..."` = sandbox) của một conversation.
#[allow(dead_code)] // API cho tác vụ tích hợp DTO `agyAccountId` ở `summary.rs` / `models.rs`
pub fn agy_session_account_id(session_id: &str) -> String {
    resolve_agy_root_for_session(session_id)
        .map(|r| r.account_id)
        .unwrap_or_default()
}

/// Quét và gộp toàn bộ phiên agy trên danh sách `roots` (Main + mọi gốc sandbox).
/// - Mỗi gốc giữ riêng `db_meta_map`, `child_subagent_ids`, subagent lanes và khóa chỉ mục SQLite
///   (`root.index_key(id)`), nên hai gốc trùng `conversation_id` không đè hay lẫn dữ liệu nhau.
/// - Gốc sandbox bị xóa hoặc chưa có thư mục `brain/` được bỏ qua êm.
pub(super) fn scan_agy_sessions_in_roots(
    roots: &[AgyRoot],
    active_streams: &HashMap<String, ChatTurnStreamState>,
    active_id: Option<&str>,
    max_sessions: usize,
    prune_index: bool,
) -> Vec<ScannedSessionWithAccount> {
    let mut db_meta_maps: Vec<HashMap<String, DbConversationMeta>> =
        Vec::with_capacity(roots.len());
    let mut child_subagent_ids_by_root: Vec<HashSet<String>> = Vec::with_capacity(roots.len());
    let mut shells: HashMap<String, ParsedTranscript> = HashMap::new();
    let mut all_entries: Vec<(usize, String, DateTime<Utc>)> = Vec::new();
    let mut on_disk_keys: HashSet<String> = HashSet::new();
    let mut can_prune = true;
    let mut any_readable_brain = false;

    for (root_idx, root) in roots.iter().enumerate() {
        let brain_dir = root.brain_dir();
        let mut root_entries: Vec<(String, DateTime<Utc>)> = Vec::new();
        match fs::read_dir(&brain_dir) {
            Ok(read_dir) => {
                any_readable_brain = true;
                for entry in read_dir.flatten() {
                    let path = entry.path();
                    if path.is_dir() {
                        let id = match path.file_name().and_then(|n| n.to_str()) {
                            Some(s) => s.to_string(),
                            None => continue,
                        };
                        if id == "tempmediaStorage" || id.starts_with('.') {
                            continue;
                        }
                        let transcript_path = path.join(".system_generated/logs/transcript.jsonl");
                        if let Ok(meta) = fs::metadata(&transcript_path) {
                            let modified: DateTime<Utc> =
                                meta.modified().unwrap_or(SystemTime::UNIX_EPOCH).into();
                            root_entries.push((id, modified));
                        }
                    }
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                // Gốc sandbox chưa có thư mục brain hoặc đã bị xóa khỏi đĩa: bỏ qua êm
                db_meta_maps.push(HashMap::new());
                child_subagent_ids_by_root.push(HashSet::new());
                continue;
            }
            Err(_) => {
                // Lỗi I/O tạm thời: giữ nguyên chỉ mục hiện có, không prune nhầm
                can_prune = false;
                db_meta_maps.push(HashMap::new());
                child_subagent_ids_by_root.push(HashSet::new());
                continue;
            }
        }

        if root_entries.is_empty() {
            db_meta_maps.push(HashMap::new());
            child_subagent_ids_by_root.push(HashSet::new());
            continue;
        }

        // Nạp DB tóm tắt riêng của đúng gốc này sau khi biết mọi id trên đĩa:
        // subagent vừa tạo trong gốc nào được nhận diện ngay trong gốc đó.
        let brain_ids: Vec<String> = root_entries.iter().map(|(id, _)| id.clone()).collect();
        let db_meta_map = load_summary_meta_for_root(root, &brain_ids);

        // 1. Nhận diện trước toàn bộ subagents từ database meta của gốc này
        let mut root_children: HashSet<String> = HashSet::new();
        for (id, m) in &db_meta_map {
            if !m.parent_id.is_empty()
                || (!m.agent_name.is_empty()
                    && m.agent_name != "Coordinator"
                    && m.agent_name != "user")
            {
                root_children.insert(id.clone());
            }
        }

        // Metadata của mọi transcript trong gốc này (SQLite khi file không đổi). Không nạp bước ở bước này.
        let is_default_main =
            root.is_main() && root.antigravity_dir == crate::infra::paths::antigravity_dir();
        for (id, modified) in &root_entries {
            let key = root.index_key(id);
            on_disk_keys.insert(key.clone());
            let parsed = if is_default_main {
                parse_transcript_shell(id, *modified, db_meta_map.get(id))
            } else {
                super::transcript_index::load_parsed_in_root(
                    root,
                    id,
                    *modified,
                    db_meta_map.get(id),
                    0,
                    false,
                )
            };
            if let Some(parsed) = parsed {
                root_children.extend(parsed.referenced_ids.iter().cloned());
                shells.insert(key, parsed);
            }
            all_entries.push((root_idx, id.clone(), *modified));
        }

        db_meta_maps.push(db_meta_map);
        child_subagent_ids_by_root.push(root_children);
    }

    // Xóa metadata của conversation đã bị xóa khỏi đĩa (trên toàn bộ các gốc)
    if prune_index && can_prune && any_readable_brain {
        super::transcript_index::index_meta_prune("agy", &on_disk_keys);
        prune_summary_cache_roots(roots);
    }

    all_entries.sort_by(|a, b| {
        b.2.cmp(&a.2)
            .then_with(|| a.0.cmp(&b.0))
            .then_with(|| a.1.cmp(&b.1))
    });

    // Lọc ra các conversation top-level (loại bỏ child subagents theo từng gốc)
    let mut top_level_entries: Vec<(usize, String, DateTime<Utc>)> = Vec::new();
    for (root_idx, id, modified) in all_entries {
        if child_subagent_ids_by_root[root_idx].contains(&id) {
            continue;
        }
        top_level_entries.push((root_idx, id, modified));
    }

    let selected: Vec<(usize, String, DateTime<Utc>)> =
        if max_sessions == 0 || max_sessions >= top_level_entries.len() {
            top_level_entries
        } else {
            top_level_entries.into_iter().take(max_sessions).collect()
        };

    let target_active = active_id.map(|s| s.to_string());

    let mut raw_sessions: HashMap<String, ParsedTranscript> = HashMap::new();
    for (root_idx, id, _) in &selected {
        let key = roots[*root_idx].index_key(id);
        if let Some(parsed) = shells.remove(&key) {
            for s in &parsed.spawned_subagents {
                if !s.id.is_empty() {
                    child_subagent_ids_by_root[*root_idx].insert(s.id.clone());
                }
            }
            raw_sessions.insert(key, parsed);
        }
    }

    let live_agy_cids = scan_running_agy_conversations();

    // Chỉ conversation đang active / đang chạy cần đầy đủ bước, tệp, lệnh và lanes.
    // Các conversation khác giữ metadata (không có bước) trong RAM.
    let mut full_keys: HashSet<String> = HashSet::new();
    for (idx, (root_idx, id, _)) in selected.iter().enumerate() {
        let is_listed = !db_meta_maps[*root_idx]
            .get(id)
            .is_some_and(|m| !m.parent_id.is_empty())
            && !child_subagent_ids_by_root[*root_idx].contains(id);
        if !is_listed {
            continue;
        }
        let is_active_session =
            target_active.as_deref() == Some(id.as_str()) || (target_active.is_none() && idx == 0);
        let is_stream_running = active_streams.get(id).is_some_and(|st| st.is_running);
        if is_active_session || is_stream_running || live_agy_cids.contains(id) {
            full_keys.insert(roots[*root_idx].index_key(id));
        }
    }
    for (root_idx, id, modified) in &selected {
        let root = &roots[*root_idx];
        let key = root.index_key(id);
        if full_keys.contains(&key) {
            let is_default_main =
                root.is_main() && root.antigravity_dir == crate::infra::paths::antigravity_dir();
            let parsed = if is_default_main {
                parse_transcript_file(id, *modified, db_meta_maps[*root_idx].get(id))
            } else {
                super::transcript_index::load_parsed_in_root(
                    root,
                    id,
                    *modified,
                    db_meta_maps[*root_idx].get(id),
                    super::transcript_index::TAIL_STEPS,
                    true,
                )
            };
            if let Some(parsed) = parsed {
                raw_sessions.insert(key, parsed);
            }
        }
    }

    // Sub-agent (kể cả agent cháu) của các conversation đầy đủ, nạp riêng theo từng gốc
    let mut child_roots_by_root: Vec<Vec<String>> = vec![Vec::new(); roots.len()];
    for (root_idx, id, _) in &selected {
        let key = roots[*root_idx].index_key(id);
        if full_keys.contains(&key) {
            if let Some(p) = raw_sessions.get(&key) {
                for s in &p.spawned_subagents {
                    if !s.id.is_empty() {
                        child_roots_by_root[*root_idx].push(s.id.clone());
                    }
                }
            }
        }
    }
    let mut subagent_parsed_by_root: Vec<HashMap<String, ParsedTranscript>> =
        Vec::with_capacity(roots.len());
    for (root_idx, child_roots) in child_roots_by_root.into_iter().enumerate() {
        if child_roots.is_empty() {
            subagent_parsed_by_root.push(HashMap::new());
        } else {
            subagent_parsed_by_root.push(load_subagent_transcripts_in_root(
                &roots[root_idx],
                child_roots,
                &db_meta_maps[root_idx],
            ));
        }
    }

    let cut_turns = crate::infra::store::cut_short_turns();
    let mut git_sync_cache: HashMap<String, Option<GitSyncStatus>> = HashMap::new();
    let mut project_agents_cache: HashMap<String, (Vec<CustomAgentSpec>, Vec<String>)> =
        HashMap::new();
    let mut sessions = Vec::new();
    for (idx, (root_idx, id, _)) in selected.iter().enumerate() {
        let root = &roots[*root_idx];
        if let Some(m) = db_meta_maps[*root_idx].get(id) {
            if !m.parent_id.is_empty() {
                continue;
            }
        }
        if child_subagent_ids_by_root[*root_idx].contains(id) {
            continue;
        }
        let key = root.index_key(id);
        let parsed = match raw_sessions.get(&key) {
            Some(p) => p,
            None => continue,
        };

        let is_active_session =
            target_active.as_deref() == Some(id.as_str()) || (target_active.is_none() && idx == 0);

        let is_stream_running = active_streams
            .get(&parsed.id)
            .map(|st| st.is_running)
            .unwrap_or(false);
        let is_os_agy_running = live_agy_cids.contains(&parsed.id);
        let is_actually_running = is_stream_running || is_os_agy_running;

        let (effective_status, is_interrupted, interrupted_reason) = if is_actually_running {
            ("running".to_string(), false, None)
        } else if parsed.status == "running"
            || parsed.status == "interrupted"
            || agy_turn_cut_short(parsed, &cut_turns)
        {
            (
                "interrupted".to_string(),
                true,
                Some("Tiến trình Agent bị gián đoạn do máy chủ khởi động lại hoặc agy CLI dừng đột ngột.".to_string()),
            )
        } else {
            (parsed.status.clone(), false, None)
        };

        // Khi có 2 hay nhiều conversation cùng chạy, tất cả các conversation đang chạy
        // hoặc conversation active đều phải được nạp đầy đủ lanes và 150 steps gần nhất.
        let should_load_full = is_active_session || is_actually_running;

        let sub_map = &subagent_parsed_by_root[*root_idx];
        let lanes = if should_load_full {
            build_subagent_lanes_in_root(parsed, sub_map, is_actually_running, root.is_main())
        } else {
            Vec::new()
        };

        let sub_to_parent_step: HashMap<String, usize> = parsed
            .spawned_subagents
            .iter()
            .filter(|s| !s.id.is_empty())
            .map(|s| (s.id.clone(), s.step_index))
            .collect();

        // Tối ưu Payload Snapshot:
        // CHỈ nạp files, commands và steps cho session đang active hoặc đang chạy!
        // Các session inactive trong snapshot chỉ cần metadata gọn nhẹ để sidebar hiển thị.
        // Khi người dùng bấm vào session bất kỳ, client sẽ fetch full detail qua /api/session.
        let (files, commands) = if should_load_full {
            let mut f_list = parsed.files_touched.clone();
            let mut c_list = parsed.commands_run.clone();

            for lane in &lanes {
                if let Some(sub_parsed) = sub_map.get(&lane.id) {
                    let parent_step = sub_to_parent_step.get(&lane.id).cloned().unwrap_or(0);
                    for mut f in sub_parsed.files_touched.clone() {
                        if parent_step > 0 {
                            f.step_index = parent_step;
                        }
                        f_list.push(f);
                    }
                    for mut c in sub_parsed.commands_run.clone() {
                        if parent_step > 0 {
                            c.step_index = parent_step;
                        }
                        c_list.push(c);
                    }
                }
            }

            f_list.sort_by(|a, b| b.timestamp.cmp(&a.timestamp));
            c_list.sort_by(|a, b| b.timestamp.cmp(&a.timestamp));

            if f_list.len() > 80 {
                f_list.truncate(80);
            }
            for f in &mut f_list {
                if f.diff_preview.len() > 200 {
                    f.diff_preview = format!("{}...", safe_truncate(&f.diff_preview, 200));
                }
            }
            if c_list.len() > 40 {
                c_list.truncate(40);
            }
            for c in &mut c_list {
                if c.output_preview.len() > 200 {
                    c.output_preview = format!("{}...", safe_truncate(&c.output_preview, 200));
                }
            }
            (f_list, c_list)
        } else {
            (Vec::new(), Vec::new())
        };

        // Chỉ nạp 100 steps gần nhất cho session active/running, rỗng cho session inactive
        let steps = if should_load_full {
            if parsed.steps.len() > 100 {
                parsed.steps[parsed.steps.len() - 100..].to_vec()
            } else {
                parsed.steps.clone()
            }
        } else {
            Vec::new()
        };

        let mut final_steps = steps;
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

        let (p_custom_agents, p_available_agents) = project_agents_cache
            .entry(parsed.project_path.clone())
            .or_insert_with(|| scan_project_agents_and_skills(Path::new(&parsed.project_path)))
            .clone();

        let is_erp_proj = parsed.project_name == "muop-erp-server"
            || parsed.project_name == "muop-erp-app"
            || Path::new(&parsed.project_path)
                .join(".agents/rules/parallel-erp-sync.md")
                .exists();
        let has_parallel_flow =
            is_erp_proj || !parsed.spawned_subagents.is_empty() || lanes.len() > 1;

        let agy_ctx = agy_context_for(&parsed.id, &parsed.updated_at.to_rfc3339());
        sessions.push(ScannedSessionWithAccount {
            agy_account_id: root.account_id.clone(),
            cli_account_id: String::new(),
            session: ConversationSession {
                id: parsed.id.clone(),
                title: parsed.title.clone(),
                created_at: parsed.created_at.to_rfc3339(),
                updated_at: parsed.updated_at.to_rfc3339(),
                status: effective_status,
                current_phase: if is_interrupted {
                    "completed".to_string()
                } else {
                    parsed.current_phase.clone()
                },
                steps: final_steps,
                subagent_lanes: lanes,
                lanes_loaded: should_load_full,
                files_touched: files,
                commands_run: commands,
                total_input_tokens: parsed.total_input_tokens,
                total_output_tokens: parsed.total_output_tokens,
                total_cache_tokens: parsed.total_cache_tokens,
                project_name: parsed.project_name.clone(),
                project_path: parsed.project_path.clone(),
                is_simulated: false,
                pending_plans: scan_pending_plans_in_root(root, &parsed.id),
                git_sync_status: git_sync_cache
                    .entry(parsed.project_path.clone())
                    .or_insert_with(|| check_git_sync_status(&parsed.project_path))
                    .clone(),
                is_interrupted,
                interrupted_reason,
                custom_agents: if should_load_full {
                    p_custom_agents
                } else {
                    Vec::new()
                },
                available_agents: p_available_agents,
                has_parallel_flow,
                source: "agy".to_string(),
                context_tokens: agy_ctx.tokens,
                context_model: agy_ctx.model.clone(),
                selected_model: String::new(),
                pinned: false,
                merged_members: Vec::new(),
            },
        });
    }
    sessions
}

/// Mọi conversation trên đĩa (gộp Main + mọi tài khoản sandbox + Claude + Codex), kèm mã tài khoản từng gốc.
pub fn scan_all_sessions_unfiltered_with_accounts(
    active_streams: &HashMap<String, ChatTurnStreamState>,
    active_id: Option<&str>,
    max_sessions: usize,
) -> Vec<ScannedSessionWithAccount> {
    let roots = all_agy_roots();
    let mut sessions =
        scan_agy_sessions_in_roots(&roots, active_streams, active_id, max_sessions, true);

    // scan_sessions của mỗi provider gom khóa của TẤT CẢ gốc (kể cả subagent
    // Claude) rồi prune đúng một lần. Vẫn gọi khi Main chưa có thư mục.
    for kind in [CliKind::Claude, CliKind::Codex] {
        let main = match kind {
            CliKind::Claude => crate::claude::code::scan_sessions(active_streams),
            CliKind::Codex => codex_rollout::scan_sessions(&codex_streams_for(active_streams, "")),
        };
        sessions.extend(main.into_iter().map(|session| ScannedSessionWithAccount {
            session,
            agy_account_id: String::new(),
            cli_account_id: String::new(),
        }));
        let mut sandboxes = cli_roots(kind);
        sandboxes.retain(|root| !root.is_main());
        sessions.extend(scan_cli_sessions_in_roots(&sandboxes, |root| {
            let account = root.account_id.as_deref();
            match kind {
                CliKind::Claude => {
                    crate::claude::code::scan_sessions_in_root(&root.root, active_streams, account)
                }
                CliKind::Codex => codex_rollout::scan_sessions_in_root(
                    &root.root,
                    &codex_streams_for(active_streams, root.account_id_str()),
                    account,
                ),
            }
        }));
    }
    for item in &mut sessions {
        crate::scanner::strip_pm_context_in_steps(&mut item.session.steps);
    }
    // Trả bộ nhớ của các bản parse tạm về hệ điều hành (glibc giữ lại trong arena)
    crate::infra::platform::release_unused_memory();
    sessions
}

/// Mọi conversation trên đĩa, kể cả đã ẩn (dùng cho thùng rác và xóa vĩnh viễn)
pub fn scan_all_sessions_unfiltered(
    active_streams: &HashMap<String, ChatTurnStreamState>,
    active_id: Option<&str>,
    max_sessions: usize,
) -> Vec<ConversationSession> {
    scan_all_sessions_unfiltered_with_accounts(active_streams, active_id, max_sessions)
        .into_iter()
        .map(|s| s.session)
        .collect()
}

/// Conversation hiển thị trong muop kèm mã tài khoản từng gốc: bỏ conversation đã ẩn và project đã ẩn.
pub fn scan_all_sessions_with_accounts(
    active_streams: &HashMap<String, ChatTurnStreamState>,
    active_id: Option<&str>,
    max_sessions: usize,
) -> Vec<ScannedSessionWithAccount> {
    let mut sessions =
        scan_all_sessions_unfiltered_with_accounts(active_streams, active_id, max_sessions);
    // Chuỗi (bàn giao): thành viên không phải root bị ẩn; root hiện với thời gian cập nhật mới nhất
    // và giữ trạng thái `running` nếu bất kỳ thành viên hay sub-agent nào của chuỗi còn đang chạy.
    let members = crate::infra::store::thread_member_roots();
    if !members.is_empty() {
        let mut latest: std::collections::HashMap<String, String> =
            std::collections::HashMap::new();
        let mut running_roots: std::collections::HashSet<String> = std::collections::HashSet::new();
        for item in &sessions {
            let s = &item.session;
            let root = members.get(&s.id).cloned().unwrap_or_else(|| s.id.clone());
            let entry = latest.entry(root.clone()).or_default();
            if s.updated_at > *entry {
                *entry = s.updated_at.clone();
            }
            let has_running_subagent = s
                .subagent_lanes
                .iter()
                .any(|l| l.spawned && l.id != "Coordinator" && l.status == "running");
            if s.status == "running" || has_running_subagent {
                running_roots.insert(root);
            }
        }
        for item in sessions.iter_mut() {
            let s = &mut item.session;
            if let Some(at) = latest.get(&s.id) {
                if *at > s.updated_at {
                    s.updated_at = at.clone();
                }
            }
            if running_roots.contains(&s.id) {
                s.status = "running".to_string();
                s.is_interrupted = false;
                s.interrupted_reason = None;
            }
        }
        sessions.retain(|item| !members.contains_key(&item.session.id));
    }
    // Ẩn các sub-agent được giao việc (`delegated_tasks`) khỏi sidebar (KHÔNG đưa vào Thùng rác).
    // Nếu sub-agent đang chạy thì giữ trạng thái `running` cho conversation gốc.
    let delegated_roots = crate::infra::store::delegated_child_roots();
    if !delegated_roots.is_empty() {
        let mut running_delegated_roots: std::collections::HashSet<String> =
            std::collections::HashSet::new();
        for item in &sessions {
            let s = &item.session;
            if let Some(root) = delegated_roots.get(&s.id) {
                if s.status == "running" {
                    running_delegated_roots.insert(root.clone());
                }
            }
        }
        // Đồng thời tin trạng thái trong bảng `delegated_tasks` (phòng lúc child chưa kịp quét)
        for item in sessions.iter_mut() {
            let s = &mut item.session;
            if !delegated_roots.contains_key(&s.id) {
                let extra = crate::delegation::build_delegated_lanes(
                    &s.id,
                    active_streams,
                    s.lanes_loaded,
                    false,
                );
                if !extra.is_empty() {
                    if extra.iter().any(|l| l.status == "running") {
                        running_delegated_roots.insert(s.id.clone());
                    }
                    s.subagent_lanes.extend(extra);
                    s.has_parallel_flow = true;
                }
            }
        }
        for item in sessions.iter_mut() {
            let s = &mut item.session;
            if running_delegated_roots.contains(&s.id) {
                s.status = "running".to_string();
                s.is_interrupted = false;
                s.interrupted_reason = None;
            }
        }
        sessions.retain(|item| {
            !delegated_roots.contains_key(&item.session.id)
                && !crate::delegation::is_delegated_child(&item.session.id)
        });
    } else {
        sessions.retain(|item| !crate::delegation::is_delegated_child(&item.session.id));
    }
    let hidden_convs = crate::infra::store::hidden_conversation_ids();
    let hidden_projects = crate::infra::store::hidden_project_names();
    if !hidden_convs.is_empty() || !hidden_projects.is_empty() {
        sessions.retain(|item| {
            !hidden_convs.contains(&item.session.id)
                && !hidden_projects.contains(&item.session.project_name)
        });
    }
    sessions
}

/// Giữ gốc đã quét cho sessions:list. Các caller chỉ cần dữ liệu project
/// vẫn có thể mượn slice hoặc lấy các session theo giá trị như trước.
pub struct SessionList {
    sessions: Vec<ConversationSession>,
    accounts: Vec<(String, String)>,
}

impl std::ops::Deref for SessionList {
    type Target = [ConversationSession];
    fn deref(&self) -> &Self::Target {
        &self.sessions
    }
}

impl IntoIterator for SessionList {
    type Item = ConversationSession;
    type IntoIter = std::vec::IntoIter<Self::Item>;
    fn into_iter(self) -> Self::IntoIter {
        self.sessions.into_iter()
    }
}

impl SummarySource for SessionList {
    fn entries_with_accounts(
        &self,
    ) -> impl Iterator<Item = (&ConversationSession, String, String)> {
        self.sessions
            .iter()
            .zip(self.accounts.iter().cloned())
            .map(|(s, (agy, cli))| (s, agy, cli))
    }
}

/// Conversation hiển thị trong muop: bỏ conversation đã ẩn và conversation thuộc project đã ẩn
pub fn scan_all_sessions(
    active_streams: &HashMap<String, ChatTurnStreamState>,
    active_id: Option<&str>,
    max_sessions: usize,
) -> SessionList {
    let (sessions, accounts) =
        scan_all_sessions_with_accounts(active_streams, active_id, max_sessions)
            .into_iter()
            .map(|s| (s.session, (s.agy_account_id, s.cli_account_id)))
            .unzip();
    SessionList { sessions, accounts }
}

#[cfg(test)]
mod multi_root_list_tests {
    use super::*;

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "muop-list-{tag}-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write_jsonl(path: &Path, lines: &[Value]) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        let mut out = String::new();
        for l in lines {
            out.push_str(&serde_json::to_string(l).unwrap());
            out.push('\n');
        }
        fs::write(path, out).unwrap();
    }

    fn write_summary_db(root: &AgyRoot, rows: &[(&str, &str, &str, &str)]) {
        let p = root.summary_db_path();
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        let conn = Connection::open(&p).unwrap();
        conn.execute_batch(
            "CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT,
                workspace_uris TEXT,
                status TEXT,
                parent_conversation_id TEXT,
                agent_name TEXT
            );",
        )
        .unwrap();
        for (id, title, uri, parent) in rows {
            conn.execute(
                "INSERT INTO conversation_summaries VALUES (?1, ?2, ?3, 'completed', ?4, '')",
                rusqlite::params![id, title, uri, parent],
            )
            .unwrap();
        }
    }

    #[test]
    fn merges_main_and_sandbox_same_id_without_mixing_and_skips_missing_root() {
        let base = temp_dir("merge");
        let main = AgyRoot::sandbox("", base.join("main/.gemini/antigravity"));
        let sb = AgyRoot::sandbox("sb-work", base.join("sb-work/.gemini/antigravity"));
        let missing = AgyRoot::sandbox("sb-deleted", base.join("gone/.gemini/antigravity"));

        write_summary_db(
            &main,
            &[
                (
                    "shared-id",
                    "Main Title",
                    r#"["file:///tmp/proj-main"]"#,
                    "",
                ),
                ("main-only", "Only Main", r#"["file:///tmp/proj-main"]"#, ""),
            ],
        );
        write_summary_db(
            &sb,
            &[
                (
                    "shared-id",
                    "Sandbox Title",
                    r#"["file:///tmp/proj-sb"]"#,
                    "",
                ),
                ("sb-only", "Only Sandbox", r#"["file:///tmp/proj-sb"]"#, ""),
                (
                    "sub-sb",
                    "Worker",
                    r#"["file:///tmp/proj-sb"]"#,
                    "shared-id",
                ),
            ],
        );

        write_jsonl(
            &main.transcript_path("shared-id"),
            &[serde_json::json!({
                "step_index": 0, "source": "USER", "type": "USER_INPUT",
                "status": "DONE", "content": "Hello from main", "created_at": "2026-12-20T10:00:00Z"
            })],
        );
        write_jsonl(
            &main.transcript_path("main-only"),
            &[serde_json::json!({
                "step_index": 0, "source": "USER", "type": "USER_INPUT",
                "status": "DONE", "content": "Main only", "created_at": "2026-12-20T09:00:00Z"
            })],
        );
        write_jsonl(
            &sb.transcript_path("shared-id"),
            &[
                serde_json::json!({
                    "step_index": 0, "source": "USER", "type": "USER_INPUT",
                    "status": "DONE", "content": "Hello from sandbox", "created_at": "2026-12-20T11:00:00Z"
                }),
                serde_json::json!({
                    "step_index": 1, "source": "MODEL", "type": "PLANNER_RESPONSE",
                    "status": "DONE", "content": "", "created_at": "2026-12-20T11:00:01Z",
                    "tool_calls": [{"name": "invoke_subagent", "args": {"Role": "Backend", "TypeName": "self", "Prompt": "check"}}]
                }),
                serde_json::json!({
                    "step_index": 2, "source": "SYSTEM", "type": "GENERIC",
                    "status": "DONE", "content": "Created the following subagent: {\"conversationId\": \"sub-sb\"}",
                    "created_at": "2026-12-20T11:00:02Z"
                }),
            ],
        );
        write_jsonl(
            &sb.transcript_path("sub-sb"),
            &[serde_json::json!({
                "step_index": 0, "source": "MODEL", "type": "PLANNER_RESPONSE",
                "status": "DONE", "content": "Subagent done", "created_at": "2026-12-20T11:00:03Z",
                "tool_calls": [{"name": "write_file", "args": {"Path": "/tmp/proj-sb/sub.rs", "Content": "ok"}}]
            })],
        );
        write_jsonl(
            &sb.transcript_path("sb-only"),
            &[serde_json::json!({
                "step_index": 0, "source": "USER", "type": "USER_INPUT",
                "status": "DONE", "content": "Sandbox only", "created_at": "2026-12-20T08:00:00Z"
            })],
        );

        let roots = vec![main, sb, missing];
        let results = super::transcript_index::with_test_index_db(base.join("idx.db"), || {
            with_test_summary_cache_dir(base.join("cache"), || {
                scan_agy_sessions_in_roots(&roots, &HashMap::new(), Some("shared-id"), 100, true)
            })
        });

        // 4 top-level sessions (sub-sb bị ẩn đúng là subagent của sandbox)
        assert_eq!(results.len(), 4);

        let main_shared = results
            .iter()
            .find(|s| s.session.id == "shared-id" && s.agy_account_id.is_empty())
            .expect("main shared-id");
        assert_eq!(main_shared.session.title, "Main Title");
        assert_eq!(main_shared.session.steps[0].content, "Hello from main");
        assert!(main_shared.session.files_touched.is_empty());

        let sb_shared = results
            .iter()
            .find(|s| s.session.id == "shared-id" && s.agy_account_id == "sb-work")
            .expect("sandbox shared-id");
        assert_eq!(sb_shared.session.title, "Sandbox Title");
        assert_eq!(sb_shared.session.steps[0].content, "Hello from sandbox");
        assert!(sb_shared
            .session
            .subagent_lanes
            .iter()
            .any(|l| l.id == "sub-sb"));
        assert!(sb_shared
            .session
            .files_touched
            .iter()
            .any(|f| f.path == "/tmp/proj-sb/sub.rs"));

        let sb_only = results
            .iter()
            .find(|s| s.session.id == "sb-only")
            .expect("sb-only");
        assert_eq!(sb_only.agy_account_id, "sb-work");
        let serialized = serde_json::to_value(sb_only).unwrap();
        assert_eq!(serialized["agyAccountId"], "sb-work");
        assert_eq!(serialized["id"], "sb-only");

        let main_only = results
            .iter()
            .find(|s| s.session.id == "main-only")
            .expect("main-only");
        assert_eq!(main_only.agy_account_id, "");

        prune_summary_cache_roots(&[]);
        let _ = fs::remove_dir_all(&base);
    }

    fn fake_cli_session(id: &str, title: &str, source: &str) -> ConversationSession {
        ConversationSession {
            id: id.to_string(),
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
            source: source.to_string(),
            context_tokens: 0,
            context_model: String::new(),
            selected_model: String::new(),
            pinned: false,
            merged_members: Vec::new(),
        }
    }

    #[test]
    fn cli_scan_merges_main_and_sandbox_same_id_without_mixing_and_skips_missing_root() {
        let base = temp_dir("cli-merge");
        let main_dir = base.join("main");
        let sb_dir = base.join("sb-claude");
        let missing_dir = base.join("gone");
        fs::create_dir_all(&main_dir).unwrap();
        fs::create_dir_all(&sb_dir).unwrap();

        let roots = vec![
            CliRoot::main(main_dir),
            CliRoot::sandbox("sb-claude", sb_dir),
            CliRoot::sandbox("sb-gone", missing_dir),
        ];

        let scanned = scan_cli_sessions_in_roots(&roots, |root| match root.account_id.as_deref() {
            None => vec![fake_cli_session("same-id", "Claude Main", "claude-cli")],
            Some("sb-claude") => {
                vec![fake_cli_session("same-id", "Claude Sandbox", "claude-cli")]
            }
            Some(_) => panic!("missing root must be skipped"),
        });

        assert_eq!(scanned.len(), 2);
        let main_item = scanned
            .iter()
            .find(|s| s.session.id == "same-id" && s.cli_account_id.is_empty())
            .expect("main item");
        assert_eq!(main_item.session.title, "Claude Main");
        assert_eq!(main_item.agy_account_id, "");

        let sb_item = scanned
            .iter()
            .find(|s| s.session.id == "same-id" && s.cli_account_id == "sb-claude")
            .expect("sandbox item");
        assert_eq!(sb_item.session.title, "Claude Sandbox");
        assert_eq!(sb_item.agy_account_id, "");

        let main_json = serde_json::to_value(main_item).unwrap();
        assert!(main_json.get("cliAccountId").is_none());
        let sb_json = serde_json::to_value(sb_item).unwrap();
        assert_eq!(sb_json["cliAccountId"], "sb-claude");

        let _ = fs::remove_dir_all(&base);
    }
}
