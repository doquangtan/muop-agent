use super::*;

/// Ghi nhận kết quả của tool `Agent`/`Task`: `toolUseResult.agentId` trỏ tới transcript con.
///
/// Subagent chạy nền (`isAsync` / `async_launched`) trả kết quả khởi chạy ngay, nên tool_result
/// đó KHÔNG có nghĩa là subagent đã xong. Khi xong, Claude gửi tin nhắn `<task-notification>`
/// (chuỗi) có `<tool-use-id>` và `<status>`; chỉ khi đó lane mới được đánh dấu hoàn tất.
pub(super) fn record_agent_results(v: &Value, spawns: &mut [SpawnedAgent]) {
    if let Some(text) = v
        .get("message")
        .and_then(|m| m.get("content"))
        .and_then(|c| c.as_str())
    {
        record_task_notification(text, spawns);
        return;
    }
    let Some(Value::Array(blocks)) = v.get("message").and_then(|m| m.get("content")) else {
        return;
    };
    let result = v.get("toolUseResult");
    let agent_id = result
        .and_then(|r| r.get("agentId"))
        .and_then(|x| x.as_str())
        .map(String::from);
    let is_async = result.is_some_and(|r| {
        r.get("isAsync").and_then(|x| x.as_bool()) == Some(true)
            || r.get("status").and_then(|x| x.as_str()) == Some("async_launched")
    });
    for block in blocks {
        if block.get("type").and_then(|x| x.as_str()) != Some("tool_result") {
            continue;
        }
        let Some(tool_use_id) = block.get("tool_use_id").and_then(|x| x.as_str()) else {
            continue;
        };
        if let Some(spawn) = spawns.iter_mut().find(|s| s.tool_use_id == tool_use_id) {
            if !is_async {
                spawn.completed = true;
            }
            if spawn.agent_id.is_none() {
                spawn.agent_id = agent_id.clone();
            }
        }
    }
}

/// Thông báo hoàn tất nằm trong `queue-operation` (tin gom vào lượt đang chạy, `absorbed_mid_turn`).
/// CLI không ghi dòng `user` cho loại này nên phải đọc ở đây; không hiện thành bong bóng chat.
pub(super) fn record_queued_task_notification(v: &Value, spawns: &mut [SpawnedAgent]) {
    if let Some(text) = v.get("content").and_then(|c| c.as_str()) {
        record_task_notification(text.trim_start(), spawns);
    }
}

/// Đọc thông báo hoàn tất của subagent chạy nền: `<tool-use-id>` và `<status>` (kết thúc khi
/// `completed`, `failed`, `killed`...). Đánh dấu lane tương ứng là đã xong.
pub(super) fn record_task_notification(text: &str, spawns: &mut [SpawnedAgent]) {
    if !text.contains("<task-notification>") {
        return;
    }
    let tag = |name: &str| -> Option<&str> {
        let open = format!("<{name}>");
        let close = format!("</{name}>");
        let start = text.find(&open)? + open.len();
        let end = text[start..].find(&close)? + start;
        Some(text[start..end].trim())
    };
    let (Some(tool_use_id), Some(status)) = (tag("tool-use-id"), tag("status")) else {
        return;
    };
    if !matches!(status, "completed" | "failed" | "killed" | "stopped") {
        return;
    }
    if let Some(spawn) = spawns.iter_mut().find(|s| s.tool_use_id == tool_use_id) {
        spawn.completed = true;
    }
}

/// Lấy nội dung prompt đầu tiên trong transcript con (dòng đầu là prompt được giao cho sub-agent)
pub(super) fn first_user_prompt(path: &Path) -> Option<String> {
    let file = fs::File::open(path).ok()?;
    let mut line = String::new();
    BufReader::new(file).read_line(&mut line).ok()?;
    let v: Value = serde_json::from_str(&line).ok()?;
    match v.get("message")?.get("content")? {
        Value::String(s) => Some(s.trim().to_string()),
        Value::Array(blocks) => blocks
            .iter()
            .find(|b| b.get("type").and_then(|x| x.as_str()) == Some("text"))
            .and_then(|b| b.get("text"))
            .and_then(|x| x.as_str())
            .map(|s| s.trim().to_string()),
        _ => None,
    }
}

/// Số tầng sub-agent lồng nhau tối đa được dựng (agent con spawn agent cháu...)
const MAX_LANE_DEPTH: usize = 4;
/// Số lane tối đa của một session, để một session có quá nhiều sub-agent không làm chậm snapshot
const MAX_LANES: usize = 200;

/// Dựng cây sub-agent của một session. Transcript con nằm phẳng trong
/// `<session>/subagents/agent-<id>.jsonl`, kể cả agent cháu; quan hệ cha-con lấy từ
/// transcript đã gọi tool `Agent` (`parent_id` của lane). Sub-agent đang chạy chưa có
/// `agentId` nên được ghép theo prompt giao việc.
/// `turn_start`: chỉ số lần gọi đầu tiên của lượt hiện tại; các lần gọi trước đó là lịch sử
/// (lane không hiện "đang chạy" trừ khi là lần gọi của lượt này).
#[allow(dead_code)]
pub(super) fn build_subagent_lanes(
    session_path: &Path,
    spawns: &[SpawnedAgent],
    project_name: &str,
    turn_start: usize,
) -> Vec<SubagentLane> {
    build_subagent_lanes_in_root(None, session_path, spawns, project_name, turn_start, None)
}

/// Dựng cây sub-agent của một session tại đúng gốc `root` / tài khoản `account_id`.
/// Transcript con đọc từ `<session_path>/subagents/agent-<id>.jsonl` và chỉ mục SQLite
/// của từng sub-agent được khóa tách theo đúng gốc/tài khoản.
pub(super) fn build_subagent_lanes_in_root(
    root: Option<&Path>,
    session_path: &Path,
    spawns: &[SpawnedAgent],
    project_name: &str,
    turn_start: usize,
    account_id: Option<&str>,
) -> Vec<SubagentLane> {
    if spawns.is_empty() {
        return Vec::new();
    }
    let dir = subagent_dir(session_path);
    let files: Vec<PathBuf> = fs::read_dir(&dir)
        .map(|rd| {
            rd.flatten()
                .map(|e| e.path())
                .filter(|p| p.extension().and_then(|e| e.to_str()) == Some("jsonl"))
                .collect()
        })
        .unwrap_or_default();
    let current_ids = spawns[turn_start.min(spawns.len())..]
        .iter()
        .map(|s| s.tool_use_id.clone())
        .collect();
    let mut builder = LaneBuilder {
        root,
        account_id,
        dir,
        files,
        used: HashSet::new(),
        project_name,
        out: Vec::new(),
        current_ids,
    };
    builder.add_level(spawns, "", 1, None);
    builder.out
}

struct LaneBuilder<'a> {
    root: Option<&'a Path>,
    account_id: Option<&'a str>,
    dir: PathBuf,
    files: Vec<PathBuf>,
    used: HashSet<PathBuf>,
    project_name: &'a str,
    out: Vec<SubagentLane>,
    /// Id các lần gọi của lượt hiện tại. Chỉ lane của lượt này được phép hiện "đang chạy".
    current_ids: HashSet<String>,
}

impl LaneBuilder<'_> {
    /// Dựng lane cho các sub-agent của một tầng (con của `parent_id`), rồi đệ quy xuống agent cháu
    /// `inherited`: với agent cháu, bước gọi và quyền "đang chạy" của lane cha (agent cháu nằm trong
    /// transcript của cha nên không có bước riêng trong transcript của session).
    fn add_level(
        &mut self,
        spawns: &[SpawnedAgent],
        parent_id: &str,
        depth: usize,
        inherited: Option<(usize, bool)>,
    ) {
        let transcripts = self.resolve_transcripts(spawns);
        for (spawn, transcript) in spawns.iter().zip(transcripts) {
            if self.out.len() >= MAX_LANES {
                return;
            }
            let (spawn_step, running_allowed) = inherited.unwrap_or((
                spawn.step_index,
                self.current_ids.contains(&spawn.tool_use_id),
            ));
            let child = transcript
                .and_then(|p| parse_session_parts_in_root(self.root, &p, true, self.account_id));
            let (child_session, child_spawns) = match child {
                Some((session, spawns)) => (Some(session), spawns),
                None => (None, Vec::new()),
            };
            let lane = build_lane(
                spawn,
                child_session.as_ref(),
                self.project_name,
                parent_id,
                spawn_step,
                running_allowed,
                depth as u8,
            );
            let lane_id = lane.id.clone();
            self.out.push(lane);
            if depth < MAX_LANE_DEPTH && !child_spawns.is_empty() {
                self.add_level(
                    &child_spawns,
                    &lane_id,
                    depth + 1,
                    Some((spawn_step, running_allowed)),
                );
            }
        }
    }

    /// Ghép mỗi spawn với transcript con: theo `agentId` trước, còn lại theo prompt giao việc
    fn resolve_transcripts(&mut self, spawns: &[SpawnedAgent]) -> Vec<Option<PathBuf>> {
        let mut transcripts: Vec<Option<PathBuf>> = spawns
            .iter()
            .map(|spawn| {
                spawn
                    .agent_id
                    .as_ref()
                    .map(|id| self.dir.join(format!("agent-{}.jsonl", id)))
                    .filter(|p| p.is_file())
            })
            .collect();
        for path in transcripts.iter().flatten() {
            self.used.insert(path.clone());
        }
        for (spawn, slot) in spawns.iter().zip(transcripts.iter_mut()) {
            if slot.is_some() {
                continue;
            }
            let wanted = spawn.prompt.trim();
            *slot = self
                .files
                .iter()
                .find(|f| {
                    !self.used.contains(*f) && first_user_prompt(f).as_deref() == Some(wanted)
                })
                .cloned();
            if let Some(p) = slot {
                self.used.insert(p.clone());
            }
        }
        transcripts
    }
}

/// Lane của một sub-agent từ lần gọi tool (`spawn`) và transcript con đã parse (nếu có)
fn build_lane(
    spawn: &SpawnedAgent,
    child: Option<&ConversationSession>,
    project_name: &str,
    parent_id: &str,
    spawn_step: usize,
    running_allowed: bool,
    depth: u8,
) -> SubagentLane {
    let total_steps = child.map(|c| c.steps.len()).unwrap_or(0);
    let mut steps = child.map(|c| c.steps.clone()).unwrap_or_default();
    if steps.len() > SNAPSHOT_STEP_LIMIT {
        steps = steps.split_off(steps.len() - SNAPSHOT_STEP_LIMIT);
    }
    let last = steps.last();
    let last_tool = last.and_then(|s| s.tool_calls.last());
    let completed = spawn.completed;
    // Lane của lượt đã xong mà không có thông báo hoàn tất thì không còn chạy: hiện là gián đoạn
    let state = if completed {
        "completed"
    } else if running_allowed {
        "running"
    } else {
        "interrupted"
    };
    let mut files_added_lines = 0usize;
    let mut files_removed_lines = 0usize;
    let files_modified = child
        .map(|c| {
            let mut out: Vec<String> = Vec::new();
            for f in &c.files_touched {
                if f.action == "created" || f.action == "modified" {
                    files_added_lines += f.added_lines;
                    files_removed_lines += f.removed_lines;
                    if !out.contains(&f.path) {
                        out.push(f.path.clone());
                    }
                }
            }
            out
        })
        .unwrap_or_default();
    let progress = if completed {
        1.0
    } else if !steps.is_empty() {
        (steps.len() as f64 / (steps.len() + 4) as f64).clamp(0.25, 0.9)
    } else {
        0.15
    };
    let assigned_model = if !spawn.model.trim().is_empty() {
        spawn.model.clone()
    } else if let Some(m) = child
        .map(|c| c.context_model.as_str())
        .filter(|m| !m.is_empty())
    {
        m.to_string()
    } else {
        steps
            .iter()
            .rev()
            .find(|s| !s.model.is_empty())
            .map(|s| s.model.clone())
            .unwrap_or_default()
    };
    let reasoning_effort = crate::delegation::lanes::extract_reasoning_effort(&assigned_model);
    let started_at = child
        .map(|c| c.created_at.clone())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| spawn.created_at.clone());

    SubagentLane {
        id: spawn.tool_use_id.clone(),
        name: spawn.name.clone(),
        role: spawn.role.clone(),
        target_repo: project_name.to_string(),
        status: state.to_string(),
        current_phase: state.to_string(),
        current_step_index: last.map(|s| s.step_index).unwrap_or(0),
        current_action_text: last_tool
            .map(|t| t.summary_label.clone())
            .or_else(|| last.map(|s| s.content.lines().next().unwrap_or("").to_string()))
            .unwrap_or_default(),
        current_tool_name: last_tool.map(|t| t.name.clone()).unwrap_or_default(),
        prompt_brief: spawn.prompt.chars().take(500).collect(),
        steps,
        progress,
        files_modified,
        last_updated: child.map(|c| c.updated_at.clone()),
        parent_id: parent_id.to_string(),
        spawn_step_index: spawn_step,
        spawned_at: spawn.created_at.clone(),
        member_source: String::new(),
        spawned: true,
        is_delegated: false,
        task_id: String::new(),
        child_conversation_id: spawn.agent_id.clone().unwrap_or_default(),
        assigned_model,
        depth,
        fallback_attempts: 0,
        summary: String::new(),
        error: String::new(),
        fallback_history: Vec::new(),
        total_input_tokens: child.map(|c| c.total_input_tokens).unwrap_or(0),
        total_output_tokens: child.map(|c| c.total_output_tokens).unwrap_or(0),
        total_cache_tokens: child.map(|c| c.total_cache_tokens).unwrap_or(0),
        context_tokens: child.map(|c| c.context_tokens).unwrap_or(0),
        total_steps,
        reasoning_effort,
        started_at,
        files_added_lines,
        files_removed_lines,
    }
}

/// Chi tiết đầy đủ cho một sub-agent Claude Code native (prompt gốc không bị cắt 500 ký tự, đầy đủ diff & token).
/// Tự dò gốc theo tài khoản liên kết (Main trước nếu chưa liên kết, rồi sandbox).
pub fn claude_subagent_detail(
    parent_id: &str,
    lane_id: &str,
) -> Option<crate::models::SubagentDetailDto> {
    let (root, _) = resolve_root_of(parent_id)?;
    claude_subagent_detail_in_root(&root.root, root.account_id.as_deref(), parent_id, lane_id)
}

/// Chi tiết đầy đủ cho một sub-agent Claude Code native theo tài khoản (`None` = Main, `Some(id)` = sandbox).
#[allow(dead_code)]
pub fn claude_subagent_detail_for(
    account: Option<&str>,
    parent_id: &str,
    lane_id: &str,
) -> Option<crate::models::SubagentDetailDto> {
    let root = projects_dir_for(account)?;
    claude_subagent_detail_in_root(&root, account, parent_id, lane_id)
}

/// Chi tiết đầy đủ cho một sub-agent Claude Code native tại đúng gốc `projects_root`.
pub fn claude_subagent_detail_in_root(
    projects_root: &Path,
    account_id: Option<&str>,
    parent_id: &str,
    lane_id: &str,
) -> Option<crate::models::SubagentDetailDto> {
    let session_path = find_session_file_in_root(projects_root, parent_id)?;
    let effective = cli::normalize_account_id(account_id)
        .map(str::to_string)
        .or_else(|| infer_account_id(projects_root));
    let (parent_session, spawns) = parse_session_parts_in_root(
        Some(projects_root),
        &session_path,
        false,
        effective.as_deref(),
    )?;
    let dir = subagent_dir(&session_path);
    let files: Vec<PathBuf> = fs::read_dir(&dir)
        .map(|rd| {
            rd.flatten()
                .map(|e| e.path())
                .filter(|p| p.extension().and_then(|e| e.to_str()) == Some("jsonl"))
                .collect()
        })
        .unwrap_or_default();
    let mut used = HashSet::new();
    find_claude_detail_level(
        Some(projects_root),
        effective.as_deref(),
        &dir,
        &files,
        &mut used,
        &spawns,
        parent_id,
        &parent_session.project_name,
        lane_id,
        1,
    )
}

#[allow(clippy::too_many_arguments)]
fn find_claude_detail_level(
    root: Option<&Path>,
    account_id: Option<&str>,
    dir: &Path,
    files: &[PathBuf],
    used: &mut HashSet<PathBuf>,
    spawns: &[SpawnedAgent],
    parent_id: &str,
    project_name: &str,
    target_lane_id: &str,
    depth: u8,
) -> Option<crate::models::SubagentDetailDto> {
    let mut transcripts: Vec<Option<PathBuf>> = spawns
        .iter()
        .map(|spawn| {
            spawn
                .agent_id
                .as_ref()
                .map(|id| dir.join(format!("agent-{id}.jsonl")))
                .filter(|p| p.is_file())
        })
        .collect();
    for path in transcripts.iter().flatten() {
        used.insert(path.clone());
    }
    for (spawn, slot) in spawns.iter().zip(transcripts.iter_mut()) {
        if slot.is_some() {
            continue;
        }
        let wanted = spawn.prompt.trim();
        *slot = files
            .iter()
            .find(|f| !used.contains(*f) && first_user_prompt(f).as_deref() == Some(wanted))
            .cloned();
        if let Some(p) = slot {
            used.insert(p.clone());
        }
    }
    for (spawn, transcript) in spawns.iter().zip(transcripts) {
        let child =
            transcript.and_then(|p| parse_session_parts_in_root(root, &p, true, account_id));
        let (child_session, child_spawns) = match child {
            Some((session, spawns)) => (Some(session), spawns),
            None => (None, Vec::new()),
        };
        if spawn.tool_use_id == target_lane_id || spawn.agent_id.as_deref() == Some(target_lane_id)
        {
            let lane = build_lane(
                spawn,
                child_session.as_ref(),
                project_name,
                parent_id,
                spawn.step_index,
                !spawn.completed,
                depth,
            );
            let steps = child_session
                .as_ref()
                .map(|c| {
                    let total = c.steps.len();
                    let start = total.saturating_sub(200);
                    c.steps[start..].to_vec()
                })
                .unwrap_or_default();
            let files_touched = child_session
                .as_ref()
                .map(|c| {
                    c.files_touched
                        .iter()
                        .filter(|f| f.action == "created" || f.action == "modified")
                        .cloned()
                        .collect()
                })
                .unwrap_or_default();
            let executed_model = child_session
                .as_ref()
                .map(|c| c.context_model.clone())
                .filter(|m| !m.is_empty())
                .or_else(|| {
                    steps
                        .iter()
                        .rev()
                        .find(|s| !s.model.is_empty())
                        .map(|s| s.model.clone())
                })
                .unwrap_or_default();
            return Some(crate::models::SubagentDetailDto {
                id: lane.id,
                task_id: String::new(),
                child_conversation_id: lane.child_conversation_id,
                parent_id: parent_id.to_string(),
                root_conversation_id: parent_id.to_string(),
                name: lane.name,
                role: lane.role,
                target_repo: lane.target_repo,
                status: lane.status,
                is_delegated: false,
                depth,
                provider: "claude-cli".to_string(),
                assigned_model: lane.assigned_model,
                requested_model: spawn.model.clone(),
                executed_model,
                reasoning_effort: lane.reasoning_effort,
                prompt: spawn.prompt.clone(),
                current_action_text: lane.current_action_text,
                current_tool_name: lane.current_tool_name,
                started_at: lane.started_at,
                updated_at: lane.last_updated.unwrap_or_default(),
                finished_at: None,
                total_input_tokens: lane.total_input_tokens,
                total_output_tokens: lane.total_output_tokens,
                total_cache_tokens: lane.total_cache_tokens,
                context_tokens: lane.context_tokens,
                total_steps: lane.total_steps,
                steps,
                files_touched,
                fallback_attempts: 0,
                fallback_history: Vec::new(),
                summary: String::new(),
                error: String::new(),
                live: None,
                pm_context: None,
            });
        }
        if (depth as usize) < MAX_LANE_DEPTH && !child_spawns.is_empty() {
            if let Some(found) = find_claude_detail_level(
                root,
                account_id,
                dir,
                files,
                used,
                &child_spawns,
                &spawn.tool_use_id,
                project_name,
                target_lane_id,
                depth + 1,
            ) {
                return Some(found);
            }
        }
    }
    None
}

#[cfg(test)]
mod lane_tree_tests {
    use super::*;

    fn user_line(text: &str) -> String {
        serde_json::json!({"type": "user", "message": {"role": "user", "content": text}})
            .to_string()
    }

    fn spawn_line(tool_id: &str, prompt: &str) -> String {
        serde_json::json!({
            "type": "assistant",
            "message": {"id": format!("m-{tool_id}"), "role": "assistant", "stop_reason": "tool_use",
                "content": [{"type": "tool_use", "id": tool_id, "name": "Agent",
                    "input": {"prompt": prompt, "description": prompt, "subagent_type": "general-purpose"}}]}
        })
        .to_string()
    }

    fn result_line(tool_id: &str, agent_id: &str) -> String {
        serde_json::json!({
            "type": "user",
            "toolUseResult": {"agentId": agent_id},
            "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": tool_id, "content": "done"}]}
        })
        .to_string()
    }

    #[test]
    fn nested_subagent_gets_parent_lane_id() {
        let root = std::env::temp_dir().join(format!("muop-lane-test-{}", std::process::id()));
        let session = root.join("sess.jsonl");
        let sub_dir = root.join("sess").join("subagents");
        fs::create_dir_all(&sub_dir).unwrap();
        fs::write(&session, format!("{}\n", user_line("main"))).unwrap();
        // Agent A: spawns agent B (cháu), and B has finished
        fs::write(
            sub_dir.join("agent-A1.jsonl"),
            [
                user_line("Build A"),
                spawn_line("toolB", "Build B"),
                result_line("toolB", "B1"),
            ]
            .join("\n"),
        )
        .unwrap();
        fs::write(sub_dir.join("agent-B1.jsonl"), user_line("Build B")).unwrap();

        let spawns = vec![SpawnedAgent {
            step_index: 0,
            created_at: String::new(),
            tool_use_id: "toolA".into(),
            name: "general-purpose".into(),
            role: "A".into(),
            prompt: "Build A".into(),
            model: String::new(),
            agent_id: Some("A1".into()),
            completed: false,
        }];
        let lanes = build_subagent_lanes(&session, &spawns, "proj", 0);
        let _ = fs::remove_dir_all(&root);

        assert_eq!(lanes.len(), 2);
        let a = lanes.iter().find(|l| l.id == "toolA").unwrap();
        let b = lanes.iter().find(|l| l.id == "toolB").unwrap();
        assert_eq!(a.parent_id, "");
        assert_eq!(b.parent_id, "toolA");
        assert_eq!(a.status, "running");
        assert_eq!(b.status, "completed");
    }

    fn spawn_at(step: usize, completed: bool) -> SpawnedAgent {
        SpawnedAgent {
            step_index: step,
            created_at: String::new(),
            tool_use_id: format!("t{step}"),
            name: "general-purpose".into(),
            role: "r".into(),
            prompt: "p".into(),
            model: String::new(),
            agent_id: None,
            completed,
        }
    }

    #[test]
    fn unfinished_lane_from_earlier_turn_is_interrupted_not_running() {
        // Lượt trước, chưa có thông báo hoàn tất: không được hiện "đang chạy"
        let old = build_lane(&spawn_at(3, false), None, "proj", "", 3, false, 1);
        assert_eq!(old.status, "interrupted");
        assert_eq!(old.spawn_step_index, 3);
        // Lượt hiện tại chưa xong: đang chạy
        let current = build_lane(&spawn_at(9, false), None, "proj", "", 9, true, 1);
        assert_eq!(current.status, "running");
        // Đã có thông báo hoàn tất: luôn completed
        let done = build_lane(&spawn_at(1, true), None, "proj", "", 1, false, 1);
        assert_eq!(done.status, "completed");
    }

    #[test]
    fn spawn_state_saved_before_step_index_still_loads() {
        // State đã lưu trước khi có `step_index` phải đọc được (nếu không, chi tiết conversation trả 404)
        let old = r#"{"tool_use_id":"t1","name":"general-purpose","role":"r","prompt":"p","agent_id":null,"completed":true}"#;
        let spawn: SpawnedAgent = serde_json::from_str(old).expect("state cũ phải đọc được");
        assert_eq!(spawn.step_index, 0);
        assert!(spawn.completed);
    }
}
