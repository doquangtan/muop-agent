use super::*;

pub(super) fn classify_step_agent(
    _step_type: &str,
    tool_calls: &[ToolCallInfo],
    content: &str,
    thinking: &str,
) -> String {
    for tc in tool_calls {
        if let Some(ref path) = tc.target_path {
            if path.contains("muop-erp-server") {
                return "erp-server-agent".to_string();
            }
            if path.contains("muop-erp-app") {
                return "erp-app-agent".to_string();
            }
        }
        if tc.name == "run_command" {
            let cmd = tc
                .args
                .get("CommandLine")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            if cmd.contains("flutter analyze") || cmd.contains("flutter test") {
                return "erp-contract-verifier".to_string();
            }
            if cmd.contains("go build") || cmd.contains("go test") {
                return "erp-contract-verifier".to_string();
            }
            if cmd.contains("muop-erp-server") {
                return "erp-server-agent".to_string();
            }
            if cmd.contains("muop-erp-app") {
                return "erp-app-agent".to_string();
            }
        }
    }
    let lower_thinking = thinking.to_lowercase();
    if lower_thinking.contains("go build")
        || lower_thinking.contains("flutter analyze")
        || lower_thinking.contains("contract verifier")
    {
        return "erp-contract-verifier".to_string();
    }
    if lower_thinking.contains("muop-erp-server") && !lower_thinking.contains("muop-erp-app") {
        return "erp-server-agent".to_string();
    }
    if lower_thinking.contains("muop-erp-app") && !lower_thinking.contains("muop-erp-server") {
        return "erp-app-agent".to_string();
    }
    let lower_content = content.to_lowercase();
    if lower_content.contains("muop-erp-server") && !lower_content.contains("muop-erp-app") {
        return "erp-server-agent".to_string();
    }
    if lower_content.contains("muop-erp-app") && !lower_content.contains("muop-erp-server") {
        return "erp-app-agent".to_string();
    }
    "Coordinator".to_string()
}

/// Quá khoảng này không có hoạt động nào trong transcript thì coi như không còn đang chạy
/// (tiến trình có thể đã chết). Lệnh chạy lâu có thể im lặng nhiều phút, nên ngưỡng khá rộng.
const CHILD_STALE_AFTER: chrono::Duration = chrono::Duration::minutes(30);
/// Subagent còn đang thực thi hay không, suy ra từ cấu trúc bước trong transcript.
/// Transcript của agy chỉ được ghi khi bước xong, nên:
/// - bước cuối là gọi tool (chưa có kết quả), hoặc là kết quả/system (model chưa trả lời): đang chạy;
/// - bước cuối là câu trả lời không gọi tool: đã xong, trừ khi còn một công cụ chạy nền
///   (bước `RUNNING` không có `SYSTEM_MESSAGE` báo hoàn tất theo sau; bước `RUNNING` không tự đổi thành `DONE` trong file).
/// Không dùng ngưỡng vài giây như trạng thái session, vì nó làm subagent "tắt" khi chạy lệnh lâu.
/// `stopped_at`: thời điểm cha báo subagent dừng vì lỗi (xem [`error_stop_time`]).
fn child_is_active(child: &ParsedTranscript, stopped_at: Option<DateTime<Utc>>) -> bool {
    if Utc::now() - child.updated_at > CHILD_STALE_AFTER {
        return false;
    }
    if stopped_for_good(child, stopped_at) {
        return false;
    }
    let steps = &child.steps;
    let Some(last) = steps.last() else {
        return false;
    };
    if last.step_type != "PLANNER_RESPONSE" || !last.tool_calls.is_empty() {
        return true;
    }
    match steps.iter().rposition(|s| s.status == "RUNNING") {
        Some(idx) => !steps[idx + 1..]
            .iter()
            .any(|s| s.step_type == "SYSTEM_MESSAGE"),
        None => false,
    }
}

/// Dung sai giữa thông báo lỗi của cha và lần ghi cuối của transcript con (cùng một lần dừng)
const STOP_GRACE: chrono::Duration = chrono::Duration::seconds(5);

/// Thời điểm cha báo subagent `child_id` dừng vì lỗi (ví dụ hết quota `RESOURCE_EXHAUSTED`). Thông báo
/// nằm trong transcript của CHA, không phải của subagent:
/// `The subagent … with id "<id>" encountered an error and has either stopped or failed to start execution`.
fn error_stop_time(parent: &ParsedTranscript, child_id: &str) -> Option<DateTime<Utc>> {
    let needle = format!(
        r#"with id "{child_id}" encountered an error and has either stopped or failed to start execution"#
    );
    parent
        .steps
        .iter()
        .rev()
        .filter(|s| s.step_type == "SYSTEM_MESSAGE" && s.content.contains(&needle))
        .find_map(|s| notice_timestamp(&s.content))
}

/// Giá trị `timestamp=` trong thông báo hệ thống (RFC 3339)
fn notice_timestamp(content: &str) -> Option<DateTime<Utc>> {
    let rest = content.split("timestamp=").nth(1)?;
    let raw = rest.split_whitespace().next()?;
    DateTime::parse_from_rfc3339(raw)
        .ok()
        .map(|t| t.with_timezone(&Utc))
}

/// Subagent đã dừng vì lỗi và không được ghi thêm gì sau đó (nếu tiếp tục chạy thì transcript sẽ mới hơn).
fn stopped_for_good(child: &ParsedTranscript, stopped_at: Option<DateTime<Utc>>) -> bool {
    stopped_at.is_some_and(|t| child.updated_at <= t + STOP_GRACE)
}

/// Trạng thái hiển thị của một subagent từ transcript con
fn child_status(child: &ParsedTranscript, stopped_at: Option<DateTime<Utc>>) -> String {
    if child_is_active(child, stopped_at) {
        "running".to_string()
    } else if stopped_for_good(child, stopped_at) {
        "interrupted".to_string()
    } else {
        child.status.clone()
    }
}

/// Thời gian chờ khi hỏi hub về một subagent. Đường đọc danh sách không được treo vì hub.
const HUB_QUERY_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(3);

/// Trạng thái của cascade subagent theo hub: hub là nguồn sự thật (cascade `RUNNING` hay `IDLE`),
/// không suy đoán từ thời gian ghi file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum HubView {
    /// Có hub đang chạy và báo cascade còn làm việc
    Busy,
    /// Có hub đang chạy và báo cascade đã nghỉ
    Idle,
    /// Không hub nào đang chạy. Subagent chạy bên trong tiến trình hub nên không thể đang chạy.
    NoHub,
    /// Có hub đang chạy nhưng không trả lời (quá thời gian chờ hoặc lỗi)
    Unknown,
}

#[cfg(test)]
thread_local! {
    /// Trạng thái hub giả cho test (test không có hub thật). `None` = đọc hub thật.
    static FAKE_HUB: std::cell::Cell<Option<HubView>> = const { std::cell::Cell::new(None) };
}

#[cfg(test)]
fn forced_hub_view() -> Option<HubView> {
    FAKE_HUB.with(std::cell::Cell::get)
}

#[cfg(not(test))]
fn forced_hub_view() -> Option<HubView> {
    None
}

/// Hỏi bất kỳ hub nào đang chạy về cascade của subagent. Không mở hub mới.
/// Mọi hub đọc được cascade đã lưu trên đĩa nên không cần đúng hub đã tạo ra nó.
fn hub_view(cid: &str) -> HubView {
    if let Some(view) = forced_hub_view() {
        return view;
    }
    let Some(client) = crate::agy_account::any_hub_running() else {
        return HubView::NoHub;
    };
    match crate::chat::agy_cascade_busy(&client, cid, HUB_QUERY_TIMEOUT) {
        Some(true) => HubView::Busy,
        Some(false) => HubView::Idle,
        None => HubView::Unknown,
    }
}

/// Subagent còn đang chạy hay không. Hàm thuần, có test.
/// - Lượt cha đang chạy: theo transcript của con (hub không được hỏi).
/// - Lượt cha đã xong: transcript con đã trả lời xong thì không còn chạy; còn dở thì quyết định theo hub.
///   Hub không trả lời được (`Unknown`) mới tin transcript dở.
fn child_busy(parent_running: bool, transcript_active: bool, hub: HubView) -> bool {
    if parent_running {
        return transcript_active;
    }
    if !transcript_active {
        return false;
    }
    match hub {
        HubView::Busy | HubView::Unknown => true,
        HubView::Idle | HubView::NoHub => false,
    }
}

/// Số tầng subagent lồng nhau tối đa khi dựng lane (agent con gọi agent cháu...)
const MAX_SPAWN_DEPTH: usize = 4;

/// Thêm lane cho các subagent mà `parent` đã gọi (`invoke_subagent`). Với subagent có transcript,
/// đệ quy để thêm các agent cháu do nó gọi; `parentId` của lane là id lane của agent đã gọi.
fn push_spawned_lanes(
    lanes: &mut Vec<SubagentLane>,
    parent: &ParsedTranscript,
    parent_lane_id: &str,
    all_parsed: &HashMap<String, ParsedTranscript>,
    is_session_actually_running: bool,
    check_hub: bool,
    depth: usize,
    inherited_spawn_step: usize,
) {
    // Mọi lần gọi subagent thành lane, kể cả của các lượt trước: lịch sử theo lượt dựa vào `spawn_step_index`
    // (bước gọi của lần gọi đó trong transcript cha). Agent cháu nhận bước gọi của sub đã gọi nó.
    for spawned in parent.spawned_subagents.iter() {
        // Bước gọi của lần gọi này: agent con gọi trực tiếp thì là bước của lần gọi, cháu thì kế thừa
        let spawn_step = if depth == 1 {
            spawned.step_index
        } else {
            inherited_spawn_step
        };
        let child_transcript = if !spawned.id.is_empty() {
            all_parsed.get(&spawned.id)
        } else {
            None
        };
        let stopped_at = error_stop_time(parent, &spawned.id);
        let child_active = child_transcript.is_some_and(|ct| child_is_active(ct, stopped_at));
        // Lượt cha đã xong thì subagent (cascade riêng trên hub) vẫn có thể chạy; hỏi hub để xác nhận
        let hub = if child_active && !is_session_actually_running && check_hub {
            hub_view(&spawned.id)
        } else {
            HubView::Unknown
        };
        let busy = child_busy(is_session_actually_running, child_active, hub);
        let mut child_steps = child_transcript
            .map(|c| c.steps.clone())
            .unwrap_or_else(|| {
                parent
                    .steps
                    .iter()
                    .filter(|s| s.agent_name == spawned.name)
                    .cloned()
                    .collect()
            });
        if child_steps.len() > 25 {
            child_steps = child_steps[child_steps.len() - 25..].to_vec();
        }
        let last_child_step = child_steps.last();

        let status = if busy {
            "running".to_string()
        } else {
            let st = child_transcript
                .map(|ct| child_status(ct, stopped_at))
                .unwrap_or_else(|| spawned.status.clone());
            // Lượt cha đã xong mà subagent vẫn ghi dở thì không còn chạy được: hiện là gián đoạn
            if !is_session_actually_running && st == "running" {
                "interrupted".to_string()
            } else {
                st
            }
        };

        let mut modified_files = Vec::new();
        let mut files_added_lines = 0usize;
        let mut files_removed_lines = 0usize;
        if let Some(ct) = child_transcript {
            for f in &ct.files_touched {
                if f.action == "WRITE" || f.action == "EDIT" {
                    files_added_lines += f.added_lines;
                    files_removed_lines += f.removed_lines;
                    if !modified_files.contains(&f.path) {
                        modified_files.push(f.path.clone());
                    }
                }
            }
        }
        let total_input_tokens = child_transcript.map(|c| c.total_input_tokens).unwrap_or(0);
        let total_output_tokens = child_transcript.map(|c| c.total_output_tokens).unwrap_or(0);
        let total_cache_tokens = child_transcript.map(|c| c.total_cache_tokens).unwrap_or(0);
        let total_steps = child_transcript
            .map(|c| c.total_steps.max(c.steps.len()))
            .unwrap_or(child_steps.len());
        let child_model = if !spawned.model.trim().is_empty() {
            spawned.model.clone()
        } else {
            child_transcript
                .and_then(|c| {
                    c.steps
                        .iter()
                        .rev()
                        .find(|s| !s.model.is_empty())
                        .map(|s| s.model.clone())
                })
                .unwrap_or_default()
        };
        let reasoning_effort = crate::delegation::lanes::extract_reasoning_effort(&child_model);
        let started_at = child_transcript
            .map(|c| c.created_at.to_rfc3339())
            .unwrap_or_else(|| spawned.created_at.clone());

        let progress = if status == "completed" {
            1.0
        } else if !child_steps.is_empty() {
            ((child_steps.len() as f64) / ((child_steps.len() + 4) as f64)).clamp(0.25, 0.9)
        } else {
            0.15
        };

        let current_tool_name = last_child_step
            .and_then(|s| s.tool_calls.first().map(|t| t.name.clone()))
            .unwrap_or_else(|| spawned.tool_name.clone());

        let child_lane_id = if !spawned.id.is_empty() {
            spawned.id.clone()
        } else {
            spawned.name.clone()
        };
        lanes.push(SubagentLane {
            id: if !spawned.id.is_empty() {
                spawned.id.clone()
            } else {
                spawned.name.clone()
            },
            name: spawned.name.clone(),
            role: spawned.role.clone(),
            target_repo: infer_target_repo(&spawned.name, &spawned.role, &spawned.prompt),
            status,
            current_phase: last_child_step
                .map(|s| s.phase.clone())
                .unwrap_or_else(|| parent.current_phase.clone()),
            current_step_index: last_child_step
                .map(|s| s.step_index)
                .unwrap_or(spawned.step_index),
            current_action_text: last_child_step
                .map(|s| s.vietnamese_title.clone())
                .unwrap_or_else(|| spawned.last_action.clone()),
            current_tool_name,
            prompt_brief: spawned.prompt.clone(),
            steps: child_steps,
            progress,
            files_modified: modified_files,
            last_updated: Some(
                child_transcript
                    .map(|c| c.updated_at.to_rfc3339())
                    .unwrap_or_else(|| parent.updated_at.to_rfc3339()),
            ),
            parent_id: parent_lane_id.to_string(),
            spawned: true,
            spawn_step_index: spawn_step,
            spawned_at: spawned.created_at.clone(),
            member_source: String::new(),
            is_delegated: false,
            task_id: String::new(),
            child_conversation_id: spawned.id.clone(),
            assigned_model: child_model,
            depth: depth as u8,
            fallback_attempts: 0,
            summary: String::new(),
            error: String::new(),
            fallback_history: Vec::new(),
            total_input_tokens,
            total_output_tokens,
            total_cache_tokens,
            context_tokens: 0,
            total_steps,
            reasoning_effort,
            started_at,
            files_added_lines,
            files_removed_lines,
        });
        if depth < MAX_SPAWN_DEPTH {
            if let Some(ct) = child_transcript {
                push_spawned_lanes(
                    lanes,
                    ct,
                    &child_lane_id,
                    all_parsed,
                    is_session_actually_running,
                    check_hub,
                    depth + 1,
                    spawn_step,
                );
            }
        }
    }
}

pub(super) fn build_subagent_lanes(
    parent: &ParsedTranscript,
    all_parsed: &HashMap<String, ParsedTranscript>,
    is_session_actually_running: bool,
) -> Vec<SubagentLane> {
    build_subagent_lanes_in_root(parent, all_parsed, is_session_actually_running, true)
}

pub(super) fn build_subagent_lanes_in_root(
    parent: &ParsedTranscript,
    all_parsed: &HashMap<String, ParsedTranscript>,
    is_session_actually_running: bool,
    check_hub: bool,
) -> Vec<SubagentLane> {
    let mut lanes = Vec::new();
    let mut added_names = HashSet::new();
    let is_session_running = is_session_actually_running;

    // 0. Coordinator Orchestrator Lane
    let mut coordinator_steps: Vec<AgentStep> = parent
        .steps
        .iter()
        .filter(|s| s.agent_name == "Coordinator" || s.step_type == "USER_INPUT")
        .cloned()
        .collect();
    if coordinator_steps.len() > 25 {
        coordinator_steps = coordinator_steps[coordinator_steps.len() - 25..].to_vec();
    }
    let last_parent_step = parent.steps.last();
    let is_coordinator_active = is_session_running
        && last_parent_step
            .map(|s| s.agent_name == "Coordinator")
            .unwrap_or(true);

    lanes.push(SubagentLane {
        spawn_step_index: 0,
        spawned_at: String::new(),
        member_source: String::new(),
        is_delegated: false,
        task_id: String::new(),
        child_conversation_id: String::new(),
        assigned_model: String::new(),
        depth: 0,
        fallback_attempts: 0,
        summary: String::new(),
        error: String::new(),
        fallback_history: Vec::new(),
        id: "Coordinator".to_string(),
        name: "Coordinator".to_string(),
        role: "Architecture Lead & Parallel Dispatcher (Antigravity Engine)".to_string(),
        target_repo: parent.project_name.clone(),
        status: if is_coordinator_active {
            "running".to_string()
        } else if is_session_running {
            "waiting".to_string()
        } else {
            "completed".to_string()
        },
        current_phase: parent.current_phase.clone(),
        current_step_index: last_parent_step.map(|s| s.step_index).unwrap_or(0),
        current_action_text: if is_coordinator_active {
            last_parent_step
                .map(|s| s.vietnamese_title.clone())
                .unwrap_or_else(|| "Đang điều phối luồng thực thi song song".to_string())
        } else if is_session_running {
            "Đang ủy quyền công việc cho các Subagent song song".to_string()
        } else if parent.status == "interrupted" || !is_session_actually_running {
            "Tiến trình đã dừng (Sẵn sàng nhận lệnh mới)".to_string()
        } else {
            "Đã hoàn thành điều phối toàn bộ quy trình".to_string()
        },
        current_tool_name: if is_coordinator_active {
            last_parent_step
                .and_then(|s| s.tool_calls.first().map(|t| t.name.clone()))
                .unwrap_or_else(|| "dispatch".to_string())
        } else {
            "standby".to_string()
        },
        prompt_brief: "Tiếp nhận yêu cầu từ người dùng, thiết kế Shared Contract, phân chia công việc cho erp-server-agent & erp-app-agent, và tổng hợp kết quả.".to_string(),
        steps: coordinator_steps,
        progress: if is_session_running { 0.6 } else { 1.0 },
        files_modified: Vec::new(),
        last_updated: Some(parent.updated_at.to_rfc3339()),
        parent_id: String::new(),
        spawned: true,
        ..Default::default()
    });
    added_names.insert("Coordinator".to_string());

    // 1. Spawned Subagents (via invoke_subagent / define_subagent), đệ quy xuống agent cháu
    push_spawned_lanes(
        &mut lanes,
        parent,
        "Coordinator",
        all_parsed,
        is_session_running,
        check_hub,
        1,
        0,
    );
    for lane in &lanes {
        added_names.insert(lane.name.clone());
    }

    // 2. Dual-Repo Parallel Agents (Chỉ nạp nếu là dự án ERP)
    let is_erp_project = parent.project_name == "muop-erp-server"
        || parent.project_name == "muop-erp-app"
        || Path::new(&parent.project_path)
            .join(".agents/rules/parallel-erp-sync.md")
            .exists()
        || Path::new(&parent.project_path)
            .join(".agents/agents/erp-server-agent.md")
            .exists();

    if is_erp_project {
        let standard_agents = [
            (
                "erp-server-agent",
                "ERP Server Backend Specialist (Go / Fiber v3 / MongoDB)",
                "muop-erp-server",
                "Phụ trách Clean Architecture api/v1/internal/, Isolated Collections, RBAC, Socket.IO, docs/ và go build -v .",
            ),
            (
                "erp-app-agent",
                "ERP App Flutter Specialist (Riverpod / M3 / i18n)",
                "muop-erp-app",
                "Phụ trách đồng bộ Model, executeRequest, Riverpod Provider, Socket.IO, Material 3, vi/en.json và flutter analyze.",
            ),
            (
                "erp-contract-verifier",
                "Cross-Repo Contract & QA Verifier",
                "muop-erp-server ↔ muop-erp-app",
                "Đối soát chéo Canonical Endpoint, JSON DTO, RBAC Permission, Socket.IO event và nghiệm thu kép.",
            ),
        ];

        for (name, role, repo, desc) in standard_agents {
            if !added_names.contains(name) {
                let mut related_files = Vec::new();
                for f in &parent.files_touched {
                    if ((repo == "muop-erp-server" && f.repo == "muop-erp-server")
                        || (repo == "muop-erp-app" && f.repo == "muop-erp-app"))
                        && !related_files.contains(&f.path)
                    {
                        related_files.push(f.path.clone());
                    }
                }

                // Lọc các steps thuộc về agent này
                let mut agent_steps: Vec<AgentStep> = parent
                    .steps
                    .iter()
                    .filter(|s| {
                        if s.agent_name == name {
                            return true;
                        }
                        if name == "erp-server-agent" {
                            return s.tool_calls.iter().any(|tc| {
                                tc.target_path
                                    .as_deref()
                                    .map(|p| p.contains("muop-erp-server"))
                                    .unwrap_or(false)
                            });
                        }
                        if name == "erp-app-agent" {
                            return s.tool_calls.iter().any(|tc| {
                                tc.target_path
                                    .as_deref()
                                    .map(|p| p.contains("muop-erp-app"))
                                    .unwrap_or(false)
                            });
                        }
                        if name == "erp-contract-verifier" {
                            return s.phase == "crossVerification"
                                || s.tool_calls.iter().any(|tc| {
                                    tc.name == "run_command"
                                        && tc
                                            .args
                                            .get("CommandLine")
                                            .and_then(|v| v.as_str())
                                            .map(|c| {
                                                c.contains("go build")
                                                    || c.contains("flutter analyze")
                                            })
                                            .unwrap_or(false)
                                });
                        }
                        false
                    })
                    .cloned()
                    .collect();

                if agent_steps.len() > 25 {
                    agent_steps = agent_steps[agent_steps.len() - 25..].to_vec();
                }
                let last_step = agent_steps.last();
                let is_this_agent_active = is_session_running
                    && last_parent_step
                        .map(|s| s.agent_name == name)
                        .unwrap_or(false);

                let lane_status = if is_this_agent_active {
                    "running".to_string()
                } else if !agent_steps.is_empty() || !related_files.is_empty() {
                    "completed".to_string()
                } else {
                    "idle".to_string()
                };

                let current_action = if is_this_agent_active {
                    last_parent_step
                        .map(|s| s.vietnamese_title.clone())
                        .unwrap_or_else(|| format!("Đang thực thi tác vụ trên {}", repo))
                } else if !related_files.is_empty() {
                    format!("Đã cập nhật {} tệp trong {}", related_files.len(), repo)
                } else {
                    format!(
                        "Đã đăng ký trong .agents — Sẵn sàng nhận lệnh thực thi trên {}",
                        repo
                    )
                };

                let current_tool = if is_this_agent_active {
                    last_parent_step
                        .and_then(|s| s.tool_calls.first().map(|t| t.name.clone()))
                        .unwrap_or_else(|| "running".to_string())
                } else if !agent_steps.is_empty() {
                    "completed".to_string()
                } else {
                    "standby".to_string()
                };

                let progress = if lane_status == "running" {
                    0.7
                } else if lane_status == "completed" {
                    1.0
                } else {
                    0.0
                };

                lanes.push(SubagentLane {
                    spawn_step_index: 0,
                    spawned_at: String::new(),
                    member_source: String::new(),
                    is_delegated: false,
                    task_id: String::new(),
                    child_conversation_id: String::new(),
                    assigned_model: String::new(),
                    depth: 0,
                    fallback_attempts: 0,
                    summary: String::new(),
                    error: String::new(),
                    fallback_history: Vec::new(),
                    id: name.to_string(),
                    name: name.to_string(),
                    role: role.to_string(),
                    target_repo: repo.to_string(),
                    status: lane_status,
                    current_phase: last_step
                        .map(|s| s.phase.clone())
                        .unwrap_or_else(|| parent.current_phase.clone()),
                    current_step_index: last_step
                        .map(|s| s.step_index)
                        .unwrap_or_else(|| last_parent_step.map(|s| s.step_index).unwrap_or(0)),
                    current_action_text: current_action,
                    current_tool_name: current_tool,
                    prompt_brief: desc.to_string(),
                    steps: agent_steps,
                    progress,
                    files_modified: related_files,
                    last_updated: Some(parent.updated_at.to_rfc3339()),
                    parent_id: "Coordinator".to_string(),
                    spawned: false,
                    ..Default::default()
                });
                added_names.insert(name.to_string());
            }
        }
    } else {
        // Dự án độc lập (như muop-agent): Quét xem có custom agent trong .agents/agents/*.md không
        let p_agents = Path::new(&parent.project_path).join(".agents/agents");
        if p_agents.is_dir() {
            if let Ok(entries) = fs::read_dir(p_agents) {
                for entry in entries.flatten() {
                    let path = entry.path();
                    if path.extension().and_then(|e| e.to_str()) == Some("md") {
                        if let Ok(raw) = fs::read_to_string(&path) {
                            let stem = path.file_stem().and_then(|s| s.to_str()).unwrap_or("agent");
                            let (name, desc, _) = parse_markdown_frontmatter(&raw, stem, "agent");
                            if !added_names.contains(&name) {
                                let mut agent_steps: Vec<AgentStep> = parent
                                    .steps
                                    .iter()
                                    .filter(|s| s.agent_name == name)
                                    .cloned()
                                    .collect();
                                let lane_status = if agent_steps.is_empty() {
                                    "idle".to_string()
                                } else {
                                    "completed".to_string()
                                };
                                if agent_steps.len() > 25 {
                                    agent_steps = agent_steps[agent_steps.len() - 25..].to_vec();
                                }
                                lanes.push(SubagentLane {
                                    spawn_step_index: 0,
                                    spawned_at: String::new(),
                                    member_source: String::new(),
                                    is_delegated: false,
                                    task_id: String::new(),
                                    child_conversation_id: String::new(),
                                    assigned_model: String::new(),
                                    depth: 0,
                                    fallback_attempts: 0,
                                    summary: String::new(),
                                    error: String::new(),
                                    fallback_history: Vec::new(),
                                    id: name.clone(),
                                    name: name.clone(),
                                    role: desc.clone(),
                                    target_repo: parent.project_name.clone(),
                                    status: lane_status,
                                    current_phase: parent.current_phase.clone(),
                                    current_step_index: 0,
                                    current_action_text: format!(
                                        "Custom Agent trong .agents ({})",
                                        name
                                    ),
                                    current_tool_name: "standby".to_string(),
                                    prompt_brief: desc,
                                    steps: agent_steps,
                                    progress: 0.0,
                                    files_modified: Vec::new(),
                                    last_updated: Some(parent.updated_at.to_rfc3339()),
                                    parent_id: "Coordinator".to_string(),
                                    spawned: false,
                                    ..Default::default()
                                });
                                added_names.insert(name);
                            }
                        }
                    }
                }
            }
        }
    }

    lanes
}

pub(super) fn infer_target_repo(name: &str, role: &str, prompt: &str) -> String {
    let combined = format!("{} {} {}", name, role, prompt).to_lowercase();
    if combined.contains("erp-app")
        || combined.contains("muop-erp-app")
        || combined.contains("flutter")
    {
        if combined.contains("verifier") || combined.contains("contract") {
            return "muop-erp-server ↔ muop-erp-app".to_string();
        }
        return "muop-erp-app".to_string();
    }
    if combined.contains("erp-server")
        || combined.contains("muop-erp-server")
        || combined.contains("golang")
        || combined.contains("kitchen")
    {
        return "muop-erp-server".to_string();
    }
    "muop-ecosystem".to_string()
}

/// Nạp transcript của mọi sub-agent (kể cả agent cháu) bắt đầu từ `roots` (id conversation con).
/// Trả về map id -> transcript đã parse; bỏ qua id đã nạp để không lặp vô hạn khi dữ liệu có vòng.
/// Transcript con đã parse. Lấy từ SQLite theo khóa gắn gốc (`root.index_key(sub_id)`) nếu dấu vết
/// `mtime+độ dài` còn khớp; không thì parse tại đúng gốc và lưu lại.
fn parsed_child_cached_in_root(
    root: &AgyRoot,
    sub_id: &str,
    sub_path: &std::path::Path,
    db_meta: Option<&DbConversationMeta>,
) -> Option<ParsedTranscript> {
    let fp = transcript_fingerprint(sub_path)?;
    let cache_key = root.index_key(sub_id);
    if let Some((stored_fp, json)) = super::transcript_index::index_child_parsed_get(&cache_key) {
        if stored_fp == fp {
            if let Ok(parsed) = serde_json::from_str::<ParsedTranscript>(&json) {
                return Some(parsed);
            }
        }
    }
    let modified: DateTime<Utc> = fs::metadata(sub_path)
        .ok()?
        .modified()
        .unwrap_or(SystemTime::UNIX_EPOCH)
        .into();
    let parsed = super::transcript_index::load_parsed_in_root(
        root,
        sub_id,
        modified,
        db_meta,
        super::transcript_index::TAIL_STEPS,
        true,
    )?;
    if let Ok(json) = serde_json::to_string(&parsed) {
        super::transcript_index::index_child_parsed_set(&cache_key, &fp, &json);
    }
    Some(parsed)
}

/// Số transcript con tối đa được parse sẵn trong một lần quét của watcher (tránh nghẽn khi khởi động lần đầu)
pub(super) const PREWARM_PER_SCAN: usize = 20;

/// Parse sẵn các transcript con vừa đổi trong lúc stream, để lần mở chi tiết sau chỉ việc đọc SQLite.
pub(super) fn prewarm_child_transcripts(
    changed_ids: &[String],
    db_meta_map: &HashMap<String, DbConversationMeta>,
) {
    let root = AgyRoot::main();
    for sub_id in changed_ids.iter().take(PREWARM_PER_SCAN) {
        let sub_path = root.transcript_path(sub_id);
        let _ = parsed_child_cached_in_root(&root, sub_id, &sub_path, db_meta_map.get(sub_id));
    }
}

pub(super) fn load_subagent_transcripts_in_root(
    root: &AgyRoot,
    roots: Vec<String>,
    db_meta_map: &HashMap<String, DbConversationMeta>,
) -> HashMap<String, ParsedTranscript> {
    const MAX_LOADED: usize = 300;
    let mut loaded: HashMap<String, ParsedTranscript> = HashMap::new();
    let mut pending = roots;
    while let Some(sub_id) = pending.pop() {
        if sub_id.is_empty() || loaded.contains_key(&sub_id) || loaded.len() >= MAX_LOADED {
            continue;
        }
        let sub_path = root.transcript_path(&sub_id);
        if let Some(parsed) =
            parsed_child_cached_in_root(root, &sub_id, &sub_path, db_meta_map.get(&sub_id))
        {
            for s in &parsed.spawned_subagents {
                if !s.id.is_empty() {
                    pending.push(s.id.clone());
                }
            }
            loaded.insert(sub_id, parsed);
        }
    }
    loaded
}

fn find_agy_spawn_recursive<'a>(
    parent: &'a ParsedTranscript,
    all_parsed: &'a HashMap<String, ParsedTranscript>,
    lane_id: &str,
    depth: u8,
) -> Option<(&'a SpawnedSubagentMeta, &'a ParsedTranscript, u8)> {
    for spawned in &parent.spawned_subagents {
        let key = if !spawned.id.is_empty() {
            spawned.id.as_str()
        } else {
            spawned.name.as_str()
        };
        if key == lane_id || spawned.id == lane_id || spawned.name == lane_id {
            return Some((spawned, parent, depth));
        }
        if depth < MAX_SPAWN_DEPTH as u8 && !spawned.id.is_empty() {
            if let Some(child) = all_parsed.get(&spawned.id) {
                if let Some(found) = find_agy_spawn_recursive(child, all_parsed, lane_id, depth + 1)
                {
                    return Some(found);
                }
            }
        }
    }
    None
}

/// Chi tiết đầy đủ cho một sub-agent Agy native tại đúng `root`.
pub(super) fn agy_subagent_detail_in_root(
    root: &AgyRoot,
    parent_id: &str,
    lane_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<crate::models::SubagentDetailDto> {
    if !is_safe_session_id(parent_id) {
        return None;
    }
    let db_meta_map = load_summary_meta_for_root(root, &[parent_id.to_string()]);
    let parent_path = root.transcript_path(parent_id);
    let meta = fs::metadata(&parent_path).ok()?;
    let modified: DateTime<Utc> = meta.modified().unwrap_or(SystemTime::UNIX_EPOCH).into();
    let parsed = super::transcript_index::load_parsed_in_root(
        root,
        parent_id,
        modified,
        db_meta_map.get(parent_id),
        super::transcript_index::TAIL_STEPS,
        true,
    )?;
    let all_parsed = load_subagent_transcripts_in_root(
        root,
        parsed
            .spawned_subagents
            .iter()
            .map(|s| s.id.clone())
            .collect(),
        &db_meta_map,
    );
    let (spawned, owner, depth) = find_agy_spawn_recursive(&parsed, &all_parsed, lane_id, 1)?;
    let child = if !spawned.id.is_empty() {
        all_parsed.get(&spawned.id)
    } else {
        None
    };
    let is_parent_running = active_streams.get(parent_id).is_some_and(|s| s.is_running)
        || scan_running_agy_conversations().contains(parent_id);
    let stopped_at = error_stop_time(owner, &spawned.id);
    let child_active = child.is_some_and(|ct| child_is_active(ct, stopped_at));
    let hub = if child_active && !is_parent_running && root.is_main() {
        hub_view(&spawned.id)
    } else {
        HubView::Unknown
    };
    let busy = child_busy(is_parent_running, child_active, hub);
    let status = if busy {
        "running".to_string()
    } else {
        let st = child
            .map(|ct| child_status(ct, stopped_at))
            .unwrap_or_else(|| spawned.status.clone());
        if !is_parent_running && st == "running" {
            "interrupted".to_string()
        } else {
            st
        }
    };
    let steps: Vec<AgentStep> = child
        .map(|c| {
            let total = c.steps.len();
            let start = total.saturating_sub(200);
            c.steps[start..].to_vec()
        })
        .unwrap_or_default();
    let executed_model = steps
        .iter()
        .rev()
        .find(|s| !s.model.is_empty())
        .map(|s| s.model.clone())
        .unwrap_or_default();
    let assigned_model = if !spawned.model.trim().is_empty() {
        spawned.model.clone()
    } else {
        executed_model.clone()
    };
    let reasoning_effort = crate::delegation::lanes::extract_reasoning_effort(&assigned_model);
    let last_step = steps.last();
    let files_touched = child
        .map(|c| {
            c.files_touched
                .iter()
                .filter(|f| f.action == "WRITE" || f.action == "EDIT")
                .cloned()
                .collect()
        })
        .unwrap_or_default();
    Some(crate::models::SubagentDetailDto {
        id: if !spawned.id.is_empty() {
            spawned.id.clone()
        } else {
            spawned.name.clone()
        },
        task_id: String::new(),
        child_conversation_id: spawned.id.clone(),
        parent_id: owner.id.clone(),
        root_conversation_id: parent_id.to_string(),
        name: spawned.name.clone(),
        role: spawned.role.clone(),
        target_repo: infer_target_repo(&spawned.name, &spawned.role, &spawned.prompt),
        status,
        is_delegated: false,
        depth,
        provider: "agy".to_string(),
        assigned_model,
        requested_model: spawned.model.clone(),
        executed_model,
        reasoning_effort,
        prompt: spawned.prompt.clone(),
        current_action_text: last_step
            .map(|s| s.vietnamese_title.clone())
            .unwrap_or_else(|| spawned.last_action.clone()),
        current_tool_name: last_step
            .and_then(|s| s.tool_calls.last().map(|t| t.name.clone()))
            .unwrap_or_else(|| spawned.tool_name.clone()),
        started_at: child
            .map(|c| c.created_at.to_rfc3339())
            .unwrap_or_else(|| spawned.created_at.clone()),
        updated_at: child
            .map(|c| c.updated_at.to_rfc3339())
            .unwrap_or_else(|| parsed.updated_at.to_rfc3339()),
        finished_at: None,
        total_input_tokens: child.map(|c| c.total_input_tokens).unwrap_or(0),
        total_output_tokens: child.map(|c| c.total_output_tokens).unwrap_or(0),
        total_cache_tokens: child.map(|c| c.total_cache_tokens).unwrap_or(0),
        context_tokens: 0,
        total_steps: child.map(|c| c.total_steps.max(c.steps.len())).unwrap_or(0),
        steps,
        files_touched,
        fallback_attempts: 0,
        fallback_history: Vec::new(),
        summary: String::new(),
        error: String::new(),
        live: None,
        pm_context: None,
    })
}

/// Chi tiết đầy đủ cho một sub-agent Agy native (dùng bởi `GET /api/subagent/detail`).
pub fn agy_subagent_detail(
    parent_id: &str,
    lane_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<crate::models::SubagentDetailDto> {
    let root = resolve_agy_root_for_session(parent_id)?;
    agy_subagent_detail_in_root(&root, parent_id, lane_id, active_streams)
}

/// Tra sub-agent Agy native chỉ từ `child_id` bằng cách tìm `parent_id` trong DB meta của đúng gốc.
pub fn agy_subagent_detail_by_child(
    child_id: &str,
    active_streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<crate::models::SubagentDetailDto> {
    let root = resolve_agy_root_for_session(child_id)?;
    let db_meta_map = load_summary_meta_for_root(&root, &[child_id.to_string()]);
    let mut cur = child_id;
    let mut visited = HashSet::new();
    visited.insert(cur);
    for _ in 0..4 {
        let Some(meta) = db_meta_map.get(cur) else {
            break;
        };
        if meta.parent_id.is_empty() || !visited.insert(meta.parent_id.as_str()) {
            break;
        }
        cur = meta.parent_id.as_str();
    }
    if cur == child_id {
        return None;
    }
    agy_subagent_detail_in_root(&root, cur, child_id, active_streams)
}

#[cfg(test)]
mod child_busy_tests {
    use super::{child_busy, HubView};

    #[test]
    fn parent_running_follows_child_transcript() {
        assert!(child_busy(true, true, HubView::Unknown));
        assert!(!child_busy(true, false, HubView::Busy));
    }

    #[test]
    fn answered_child_is_not_busy_after_parent_done() {
        assert!(!child_busy(false, false, HubView::Busy));
    }

    #[test]
    fn hub_decides_for_unfinished_child_after_parent_done() {
        // Transcript dở (chưa có câu trả lời): hub là nguồn sự thật
        assert!(child_busy(false, true, HubView::Busy));
        assert!(!child_busy(false, true, HubView::Idle));
        // Không hub nào đang chạy thì cascade không thể đang thực thi
        assert!(!child_busy(false, true, HubView::NoHub));
        // Hub không trả lời: tin transcript dở
        assert!(child_busy(false, true, HubView::Unknown));
    }
}

#[cfg(test)]
mod lane_scope_tests {
    use super::*;
    use crate::models::AgentStep;

    fn step(idx: usize, kind: &str) -> AgentStep {
        AgentStep {
            step_index: idx,
            source: "MODEL".into(),
            step_type: kind.into(),
            status: "DONE".into(),
            created_at: Utc::now().to_rfc3339(),
            content: String::new(),
            thinking: String::new(),
            tool_calls: Vec::new(),
            input_tokens: 0,
            output_tokens: 0,
            cache_read_tokens: 0,
            agent_name: String::new(),
            phase: String::new(),
            vietnamese_title: String::new(),
            vietnamese_detail: String::new(),
            model: String::new(),
            model_effort: String::new(),
            provider: String::new(),
            image_count: 0,
            image_urls: Vec::new(),
            file_names: Vec::new(),
            agy_result: None,
            pm_mode: false,
            hidden_pm_context: String::new(),
        }
    }

    fn spawn(id: &str, name: &str) -> SpawnedSubagentMeta {
        SpawnedSubagentMeta {
            id: id.into(),
            name: name.into(),
            role: name.into(),
            prompt: String::new(),
            step_index: 0,
            created_at: String::new(),
            status: "completed".into(),
            last_action: String::new(),
            tool_name: "invoke_subagent".into(),
            model: String::new(),
        }
    }

    /// Transcript con: `busy` đúng khi bước cuối là kết quả công cụ (chưa có câu trả lời), không thì đã trả lời xong
    fn child(id: &str, busy: bool) -> ParsedTranscript {
        let last = if busy { "GENERIC" } else { "PLANNER_RESPONSE" };
        let mut t = parent_with(id, Vec::new(), 0);
        t.steps = vec![step(1, "USER_INPUT"), step(2, last)];
        t
    }

    fn parent_with(
        id: &str,
        spawned: Vec<SpawnedSubagentMeta>,
        turn_start: usize,
    ) -> ParsedTranscript {
        ParsedTranscript {
            id: id.into(),
            title: String::new(),
            created_at: Utc::now(),
            updated_at: Utc::now(),
            status: "completed".into(),
            current_phase: String::new(),
            steps: Vec::new(),
            files_touched: Vec::new(),
            commands_run: Vec::new(),
            spawned_subagents: spawned,
            turn_spawn_start: turn_start,
            total_input_tokens: 0,
            total_output_tokens: 0,
            total_cache_tokens: 0,
            project_name: String::new(),
            project_path: String::new(),
            total_steps: 0,
            last_step_type: None,
            referenced_ids: Vec::new(),
        }
    }

    fn lanes_named(lanes: &[SubagentLane]) -> Vec<(String, String)> {
        lanes
            .iter()
            .filter(|l| l.name != "Coordinator")
            .map(|l| (l.name.clone(), l.status.clone()))
            .collect()
    }

    /// Thông báo của CHA về subagent `child_id` dừng vì lỗi, ghi lúc `ts`
    fn error_notice(idx: usize, child_id: &str, ts: &str) -> AgentStep {
        let mut s = step(idx, "SYSTEM_MESSAGE");
        s.content = format!(
            "[Message] timestamp={ts} sender=system priority=MESSAGE_PRIORITY_HIGH content=The subagent \
             HTTP QA Tester (erp-tester-agent) with id \"{child_id}\" encountered an error and has \
             either stopped or failed to start execution: RESOURCE_EXHAUSTED (code 429)."
        );
        s
    }

    fn at(ts: &str) -> DateTime<Utc> {
        DateTime::parse_from_rfc3339(ts)
            .unwrap()
            .with_timezone(&Utc)
    }

    #[test]
    fn subagent_stopped_by_quota_error_is_interrupted_not_running() {
        // Cha báo lỗi lúc 09:31:12Z; transcript con không được ghi sau đó: đã dừng hẳn
        let mut parent = parent_with("parent", vec![spawn("tester", "tester")], 0);
        parent.steps = vec![error_notice(1, "tester", "2026-12-20T09:31:12Z")];
        let mut t = parent_with("tester", Vec::new(), 0);
        t.steps = vec![step(1, "USER_INPUT"), step(2, "GENERIC")];
        t.updated_at = at("2026-12-20T09:31:11Z");
        let mut raw = HashMap::new();
        raw.insert("tester".to_string(), t);
        let lanes = lanes_named(&build_subagent_lanes(&parent, &raw, false));
        assert!(
            lanes.contains(&("tester".into(), "interrupted".into())),
            "{lanes:?}"
        );
    }

    #[test]
    fn subagent_that_kept_working_after_error_is_not_interrupted() {
        // Có ghi sau thông báo lỗi (đã chạy tiếp): không được coi là đã dừng
        let mut parent = parent_with("parent", vec![spawn("tester", "tester")], 0);
        parent.steps = vec![error_notice(1, "tester", "2026-12-20T09:31:12Z")];
        let mut t = parent_with("tester", Vec::new(), 0);
        t.steps = vec![step(1, "USER_INPUT"), step(2, "PLANNER_RESPONSE")];
        t.updated_at = at("2026-12-20T09:40:00Z");
        let mut raw = HashMap::new();
        raw.insert("tester".to_string(), t);
        let lanes = lanes_named(&build_subagent_lanes(&parent, &raw, false));
        assert!(
            !lanes.contains(&("tester".into(), "interrupted".into())),
            "{lanes:?}"
        );
    }

    #[test]
    fn running_subagent_from_earlier_turn_stays_a_running_lane() {
        // Lượt cha đã xong, hub báo subagent gọi ở lượt trước vẫn đang làm việc: phải còn trong lane và là "running"
        super::FAKE_HUB.with(|c| c.set(Some(super::HubView::Busy)));
        let parent = parent_with(
            "parent",
            vec![spawn("old-busy", "translator"), spawn("new", "worker")],
            1,
        );
        let mut raw = HashMap::new();
        raw.insert("old-busy".to_string(), child("old-busy", true));
        raw.insert("new".to_string(), child("new", false));
        let lanes = lanes_named(&build_subagent_lanes(&parent, &raw, false));
        super::FAKE_HUB.with(|c| c.set(None));
        assert!(
            lanes.contains(&("translator".into(), "running".into())),
            "{lanes:?}"
        );
    }

    #[test]
    fn subagent_dead_on_hub_is_not_a_running_lane() {
        // Transcript dừng ở kết quả công cụ (không có câu trả lời) nhưng hub báo IDLE: không còn chạy
        super::FAKE_HUB.with(|c| c.set(Some(super::HubView::Idle)));
        let parent = parent_with(
            "parent",
            vec![spawn("old-dead", "translator"), spawn("new", "worker")],
            1,
        );
        let mut raw = HashMap::new();
        raw.insert("old-dead".to_string(), child("old-dead", true));
        raw.insert("new".to_string(), child("new", false));
        let lanes = lanes_named(&build_subagent_lanes(&parent, &raw, false));
        super::FAKE_HUB.with(|c| c.set(None));
        assert!(
            lanes
                .iter()
                .all(|(name, status)| !(name == "translator" && status == "running")),
            "{lanes:?}"
        );
    }

    #[test]
    fn finished_subagent_from_earlier_turn_is_kept_as_history() {
        // Lần gọi của lượt trước vẫn là lane (lịch sử theo lượt), đã xong thì không hiện "đang chạy"
        let parent = parent_with(
            "parent",
            vec![spawn("old-done", "old"), spawn("new", "worker")],
            1,
        );
        let mut raw = HashMap::new();
        raw.insert("old-done".to_string(), child("old-done", false));
        raw.insert("new".to_string(), child("new", false));
        let lanes = build_subagent_lanes(&parent, &raw, false);
        let old = lanes
            .iter()
            .find(|l| l.name == "old")
            .expect("lane lượt trước");
        assert_ne!(old.status, "running", "{lanes:?}");
        assert!(lanes.iter().any(|l| l.name == "worker"), "{lanes:?}");
    }

    #[test]
    fn lane_records_the_step_that_spawned_it() {
        let mut first = spawn("a", "first");
        first.step_index = 12;
        let mut second = spawn("b", "second");
        second.step_index = 40;
        let parent = parent_with("parent", vec![first, second], 0);
        let mut raw = HashMap::new();
        raw.insert("a".to_string(), child("a", false));
        raw.insert("b".to_string(), child("b", false));
        let lanes = build_subagent_lanes(&parent, &raw, false);
        let step_of = |name: &str| {
            lanes
                .iter()
                .find(|l| l.name == name)
                .map(|l| l.spawn_step_index)
        };
        assert_eq!(step_of("first"), Some(12));
        assert_eq!(step_of("second"), Some(40));
    }
}

#[cfg(test)]
mod multi_root_subagent_tests {
    use super::*;

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "muop-sub-{tag}-{}-{}",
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

    #[test]
    fn two_roots_same_child_subagent_id_do_not_collide_in_cache() {
        let base = temp_dir("child-dup");
        let main = AgyRoot::sandbox("", base.join("main/.gemini/antigravity"));
        let sb = AgyRoot::sandbox("sb-work", base.join("sb-work/.gemini/antigravity"));

        write_jsonl(
            &main.transcript_path("child-dup"),
            &[
                serde_json::json!({
                    "step_index": 0, "source": "USER", "type": "USER_INPUT",
                    "status": "DONE", "content": "Main child task", "created_at": "2026-12-20T10:00:00Z"
                }),
                serde_json::json!({
                    "step_index": 1, "source": "MODEL", "type": "PLANNER_RESPONSE",
                    "status": "DONE", "content": "Main child done", "created_at": "2026-12-20T10:00:01Z",
                    "tool_calls": [{"name": "write_file", "args": {"Path": "/work/main_child.rs", "Content": "a"}}]
                }),
            ],
        );
        write_jsonl(
            &sb.transcript_path("child-dup"),
            &[
                serde_json::json!({
                    "step_index": 0, "source": "USER", "type": "USER_INPUT",
                    "status": "DONE", "content": "Sandbox child task", "created_at": "2026-12-20T11:00:00Z"
                }),
                serde_json::json!({
                    "step_index": 1, "source": "MODEL", "type": "PLANNER_RESPONSE",
                    "status": "DONE", "content": "Sandbox child done", "created_at": "2026-12-20T11:00:01Z",
                    "tool_calls": [{"name": "write_file", "args": {"Path": "/work/sb_child.rs", "Content": "b"}}]
                }),
            ],
        );
        // Cha ở sandbox gọi subagent `child-dup`
        write_jsonl(
            &sb.transcript_path("parent-sb"),
            &[
                serde_json::json!({
                    "step_index": 0, "source": "USER", "type": "USER_INPUT",
                    "status": "DONE", "content": "Run worker", "created_at": "2026-12-20T11:00:00Z"
                }),
                serde_json::json!({
                    "step_index": 1, "source": "MODEL", "type": "PLANNER_RESPONSE",
                    "status": "DONE", "content": "", "created_at": "2026-12-20T11:00:01Z",
                    "tool_calls": [{"name": "invoke_subagent", "args": {"Role": "Worker", "TypeName": "self", "Prompt": "do work"}}]
                }),
                serde_json::json!({
                    "step_index": 2, "source": "SYSTEM", "type": "GENERIC",
                    "status": "DONE", "content": "Created the following subagent: {\"conversationId\": \"child-dup\"}",
                    "created_at": "2026-12-20T11:00:02Z"
                }),
            ],
        );

        super::super::transcript_index::with_test_index_db(base.join("idx.db"), || {
            with_test_summary_cache_dir(base.join("cache"), || {
                let empty_meta = HashMap::new();
                let main_subs =
                    load_subagent_transcripts_in_root(&main, vec!["child-dup".into()], &empty_meta);
                let sb_subs =
                    load_subagent_transcripts_in_root(&sb, vec!["child-dup".into()], &empty_meta);
                // Đọc lại từ cache SQLite `child_parsed_cache` để chắc chắn khóa không đè nhau
                let main_subs_cached =
                    load_subagent_transcripts_in_root(&main, vec!["child-dup".into()], &empty_meta);

                assert_eq!(
                    main_subs["child-dup"].files_touched[0].path,
                    "/work/main_child.rs"
                );
                assert_eq!(
                    sb_subs["child-dup"].files_touched[0].path,
                    "/work/sb_child.rs"
                );
                assert_eq!(
                    main_subs_cached["child-dup"].files_touched[0].path,
                    "/work/main_child.rs"
                );

                let detail =
                    agy_subagent_detail_in_root(&sb, "parent-sb", "child-dup", &HashMap::new())
                        .expect("chi tiết subagent ở gốc sandbox");
                assert_eq!(detail.child_conversation_id, "child-dup");
                assert_eq!(detail.files_touched.len(), 1);
                assert_eq!(detail.files_touched[0].path, "/work/sb_child.rs");
            });
        });

        let _ = fs::remove_dir_all(&base);
    }
}
