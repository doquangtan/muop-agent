use serde::{Deserialize, Serialize};
use std::collections::HashMap;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProjectWorkspace {
    pub id: String,
    pub name: String,
    pub path: String,
    pub session_count: usize,
    pub running_count: usize,
    pub last_active_at: Option<String>,
    #[serde(default)]
    pub git_sync_status: Option<GitSyncStatus>,
    #[serde(default)]
    pub custom_agents: Vec<CustomAgentSpec>,
    #[serde(default)]
    pub available_agents: Vec<String>,
    /// Project được ghim lên đầu danh sách sidebar (lưu ở máy chủ, xem `store::set_project_pinned`)
    #[serde(default)]
    pub pinned: bool,
    /// Tổng input token của toàn bộ các phiên thuộc dự án này
    #[serde(default)]
    pub total_input_tokens: u64,
    /// Tổng output token của toàn bộ các phiên thuộc dự án này
    #[serde(default)]
    pub total_output_tokens: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChatTurnStreamState {
    pub conversation_id: String,
    pub project_path: String,
    pub user_prompt: String,
    pub streaming_text: String,
    pub is_running: bool,
    pub active_step_type: String,
    pub started_at: String,
    pub error: String,
    #[serde(default)]
    pub thinking_text: String,
    /// Số token suy nghĩ ước lượng của block thinking đang chạy (Claude CLI `thinking_tokens`),
    /// dùng khi nội dung thinking không được gửi về. Chỉ có nghĩa khi `active_step_type == "thinking"`.
    #[serde(default)]
    pub thinking_tokens: u64,
    /// Lượt đang chờ người dùng trả lời câu hỏi (Claude `AskUserQuestion`). Bật khi có yêu cầu hỏi,
    /// tắt khi đáp án đã được gửi vào tiến trình. Client dựa vào cờ này để hiện thẻ câu hỏi.
    #[serde(default)]
    pub awaiting_answer: bool,
    /// URL xác minh tài khoản Google khi agy gặp lỗi `VALIDATION_REQUIRED` (Verification Required)
    #[serde(default)]
    pub verification_url: String,
    /// Yêu cầu dùng tool đang chờ người dùng cho phép hoặc từ chối (Claude `can_use_tool`, như extension
    /// Claude Code). `None` khi không có yêu cầu nào đang chờ.
    #[serde(default)]
    pub permission_request: Option<PermissionRequest>,
    /// Tác vụ nền (lệnh `run_in_background`, lệnh dài bị CLI chuyển nền) đang chạy của conversation.
    /// Khi lượt đã `result` mà còn tác vụ thì `active_step_type = "background_wait"` và `is_running = true`.
    #[serde(default)]
    pub background_tasks: Vec<BackgroundTask>,
    /// Provider đang xử lý lượt (`claude-cli`, `agy`, `codex`)
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub provider: String,
    /// Model đang xử lý lượt (vd. `agy:gemini-4-hydrogen-high`, `claude-cli:claude-haiku-5-5`)
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub model: String,
}

/// Một tác vụ nền đang chạy
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct BackgroundTask {
    pub id: String,
    pub description: String,
    /// Thời điểm bắt đầu (RFC3339, UTC)
    #[serde(default)]
    pub started_at: String,
}

/// Yêu cầu quyền dùng tool đang chờ quyết định của người dùng
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct PermissionRequest {
    pub request_id: String,
    pub tool_name: String,
    /// `input` gốc của tool, gửi lại trong `updatedInput` khi cho phép
    pub input: serde_json::Value,
    /// Thời điểm yêu cầu được ghi nhận (RFC 3339)
    pub created_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ToolCallInfo {
    pub name: String,
    pub args: HashMap<String, serde_json::Value>,
    pub summary_label: String,
    pub target_path: Option<String>,
    pub repo_tag: String,
    /// Mã ghép kết quả với lệnh (Claude, Codex hoặc mã do server tạo cho agy).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub tool_use_id: String,
    /// Tóm tắt ngắn kết quả tool (JSON: các trường đơn giản; còn lại: đầu văn bản)
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub result_brief: String,
    /// URL ảnh nằm trong kết quả tool (Claude `Read` ảnh trả block `image` base64 trong transcript).
    /// Đọc từ transcript nên vẫn xem được khi tệp gốc (thường ở `/tmp`) đã bị xóa.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub image_urls: Vec<String>,
}

/// Thời điểm bắt đầu dùng `AgentStep.created_at`. Nội dung nằm trong `AgentStep.content`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgyToolResult {
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub completed_at: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub duration: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub tool_use_id: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgentStep {
    pub step_index: usize,
    pub source: String,
    #[serde(rename = "type")]
    pub step_type: String,
    pub status: String,
    pub created_at: String,
    pub content: String,
    pub thinking: String,
    pub tool_calls: Vec<ToolCallInfo>,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub agent_name: String,
    pub phase: String,
    pub vietnamese_title: String,
    pub vietnamese_detail: String,
    /// Model thực tế đã trả lời (vd. `claude-haiku-5-5`), rỗng nếu không xác định
    #[serde(default)]
    pub model: String,
    /// Mức suy luận của chính phản hồi này, nếu transcript ghi nhận.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub model_effort: String,
    /// Provider đã tạo ra bước trả lời (`claude-cli`, `agy`, `codex`); rỗng nếu không rõ
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub provider: String,
    /// Số ảnh đính kèm trong tin người dùng hoặc kết quả công cụ
    #[serde(default)]
    pub image_count: usize,
    /// `true` nếu bước người dùng này được gửi trong chế độ Project Manager (PM Mode)
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub pm_mode: bool,
    /// Khối ngữ cảnh PM (`<muop-pm-context ...>...</muop-pm-context>`) đã ẩn khỏi nội dung hiển thị
    /// của tin nhắn người dùng, để client mở xem qua chip "Delta prompt".
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub hidden_pm_context: String,
    /// URL lấy từng ảnh đính kèm của bước (`/api/chat/attachment?...`)
    #[serde(default)]
    pub image_urls: Vec<String>,
    /// Tên gốc các tệp (không phải ảnh) đính kèm trong tin người dùng; khối `[Tệp đính kèm]` trong prompt đã được gỡ
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub file_names: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agy_result: Option<AgyToolResult>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SubagentLane {
    pub id: String,
    pub name: String,
    pub role: String,
    pub target_repo: String,
    pub status: String,
    pub current_phase: String,
    pub current_step_index: usize,
    pub current_action_text: String,
    pub current_tool_name: String,
    pub prompt_brief: String,
    pub steps: Vec<AgentStep>,
    pub progress: f64,
    pub files_modified: Vec<String>,
    pub last_updated: Option<String>,
    /// Id của lane cha (agent đã gọi tool spawn ra lane này); rỗng nếu là con trực tiếp của session
    #[serde(default)]
    pub parent_id: String,
    /// `true` nếu lane đến từ một lần gọi subagent thật (tool spawn) hoặc là coordinator.
    /// `false` với lane suy đoán từ tên agent trong .agents (không chứng minh được là đã được gọi).
    #[serde(default)]
    pub spawned: bool,
    /// Bước của lần gọi subagent trong transcript cha (`stepIndex` của bước chứa tool gọi agent).
    /// Client dùng để biết lane thuộc lượt nào: các bước của lượt đó chứa `spawnStepIndex` của lane.
    /// Lane không phải lần gọi (Coordinator, suy đoán) = 0.
    #[serde(default)]
    pub spawn_step_index: usize,
    /// Thời điểm bước gọi subagent (RFC 3339), chung cho mọi thành viên của một chuỗi. Client dùng để gắn lane
    /// vào lượt theo thời gian. Rỗng = không rõ (dữ liệu cũ): client dùng `spawn_step_index`.
    #[serde(default)]
    pub spawned_at: String,
    /// Nguồn (`claude-cli` | `agy`) của thành viên chuỗi đã sinh ra lane. Rỗng khi không thuộc chuỗi.
    /// Lượt trả lời của một provider chỉ lấy các lane cùng nguồn.
    #[serde(default)]
    pub member_source: String,
    /// `true` nếu lane là sub-agent được giao việc qua API/MCP `/api/delegation/*` (không phải spawn native).
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub is_delegated: bool,
    /// Id task điều phối (`delegated_tasks.task_id`) khi `is_delegated == true`.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub task_id: String,
    /// Id conversation worker thật (có thể mở xem log đầy đủ khi `is_delegated == true`).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub child_conversation_id: String,
    /// Model thực tế được giao (`claude-cli:...` hoặc `agy:...`).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub assigned_model: String,
    /// Độ sâu trong cây điều phối (`1` = con trực tiếp của PM).
    #[serde(default, skip_serializing_if = "is_zero_u8")]
    pub depth: u8,
    /// Số lần tự chuyển sang model dự phòng khi lỗi/hết quota.
    #[serde(default, skip_serializing_if = "is_zero_u32")]
    pub fallback_attempts: u32,
    /// Tóm tắt kết quả cuối của worker (dùng trong chi tiết Agent map).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub summary: String,
    /// Lỗi cuối cùng (nếu thất bại).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub error: String,
    /// Lịch sử fallback (`"modelA -> modelB (reason)"`).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub fallback_history: Vec<String>,
    /// Tổng token đầu vào của toàn bộ phiên sub-agent (không bị mất khi `steps` chỉ giữ 25 bước cuối).
    #[serde(default, skip_serializing_if = "is_zero_u64")]
    pub total_input_tokens: u64,
    /// Tổng token đầu ra của toàn bộ phiên sub-agent.
    #[serde(default, skip_serializing_if = "is_zero_u64")]
    pub total_output_tokens: u64,
    /// Tổng token đọc từ cache.
    #[serde(default, skip_serializing_if = "is_zero_u64")]
    pub total_cache_tokens: u64,
    /// Số token trong cửa sổ ngữ cảnh ở lượt gọi gần nhất.
    #[serde(default, skip_serializing_if = "is_zero_u64")]
    pub context_tokens: u64,
    /// Tổng số bước thực tế của sub-agent (có thể lớn hơn `steps.len()`).
    #[serde(default, skip_serializing_if = "is_zero_usize")]
    pub total_steps: usize,
    /// Mức độ suy nghĩ (`low`, `medium`, `high`, `xhigh`, `max`, `none`, `minimal`...), rỗng nếu mặc định/không rõ.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub reasoning_effort: String,
    /// Thời điểm bắt đầu thực tế của sub-agent (RFC 3339), dùng tính thời lượng không bị trôi khi >25 bước.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub started_at: String,
    /// Tổng số dòng thêm ở các tệp sub-agent đã chỉnh sửa.
    #[serde(default, skip_serializing_if = "is_zero_usize")]
    pub files_added_lines: usize,
    /// Tổng số dòng xóa ở các tệp sub-agent đã chỉnh sửa.
    #[serde(default, skip_serializing_if = "is_zero_usize")]
    pub files_removed_lines: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FileTouchRecord {
    pub path: String,
    pub action: String,
    pub repo: String,
    pub agent_name: String,
    pub step_index: usize,
    pub timestamp: String,
    #[serde(default)]
    pub added_lines: usize,
    #[serde(default)]
    pub removed_lines: usize,
    #[serde(default)]
    pub diff_preview: String,
    /// Nguồn ghi nhận: `bash` khi suy ra từ lệnh Bash, rỗng khi từ tool Edit/Write
    #[serde(default)]
    pub source: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CommandExecutionRecord {
    pub command_line: String,
    pub summary: String,
    pub agent_name: String,
    pub step_index: usize,
    pub timestamp: String,
    pub output_preview: String,
    pub is_success: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CustomAgentSpec {
    pub name: String,
    pub description: String,
    pub kind: String,
    pub file_path: String,
    pub body_content: String,
}

/// Tóm tắt một conversation thành viên trong cuộc hội thoại ghép (thread bàn giao),
/// dùng để vẽ nút gốc song song trên sơ đồ Agent map cùng cây sub-agent của riêng thành viên đó.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MergedMemberSummary {
    /// Id conversation thành viên (cũng là `parentId` cho các sub-agent con trực tiếp của thành viên này)
    pub id: String,
    /// Nhãn hiển thị ngắn gọn (vd. `"Claude Code"`, `"Antigravity"`)
    #[serde(default)]
    pub label: String,
    /// Provider của thành viên (`claude-cli`, `agy`, `codex`)
    #[serde(default)]
    pub source: String,
    /// Trạng thái hiện tại của thành viên (`running`, `completed`, `interrupted`, ...)
    #[serde(default)]
    pub status: String,
    /// Model ngữ cảnh gần nhất của thành viên
    #[serde(default)]
    pub context_model: String,
    /// Số token ngữ cảnh của thành viên
    #[serde(default)]
    pub context_tokens: u64,
    /// Model đang chọn của thành viên
    #[serde(default)]
    pub selected_model: String,
    /// Các bước gần nhất của riêng thành viên (để hiển thị bước hiện tại, số công cụ và chi tiết)
    #[serde(default)]
    pub steps: Vec<AgentStep>,
    /// Danh sách đường dẫn tệp thành viên này đã thay đổi
    #[serde(default)]
    pub files_touched: Vec<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConversationSession {
    pub id: String,
    pub title: String,
    pub created_at: String,
    pub updated_at: String,
    pub status: String,
    pub current_phase: String,
    pub steps: Vec<AgentStep>,
    pub subagent_lanes: Vec<SubagentLane>,
    /// `true`: `subagent_lanes` đã được dựng đầy đủ cho lượt hiện tại (kể cả khi rỗng, nghĩa là
    /// lượt này không gọi subagent). `false`: snapshot gọn của session không hoạt động, chưa biết
    /// lane; client giữ lane đã nạp trước đó.
    #[serde(default)]
    pub lanes_loaded: bool,
    pub files_touched: Vec<FileTouchRecord>,
    pub commands_run: Vec<CommandExecutionRecord>,
    pub total_input_tokens: u64,
    pub total_output_tokens: u64,
    pub total_cache_tokens: u64,
    pub project_name: String,
    pub project_path: String,
    pub is_simulated: bool,
    #[serde(default)]
    pub pending_plans: Vec<PlanArtifactInfo>,
    #[serde(default)]
    pub git_sync_status: Option<GitSyncStatus>,
    #[serde(default)]
    pub is_interrupted: bool,
    #[serde(default)]
    pub interrupted_reason: Option<String>,
    #[serde(default)]
    pub custom_agents: Vec<CustomAgentSpec>,
    #[serde(default)]
    pub available_agents: Vec<String>,
    #[serde(default)]
    pub has_parallel_flow: bool,
    #[serde(default = "default_source")]
    pub source: String,
    /// Số token context đang dùng ở lượt gọi model gần nhất (0 nếu chưa rõ)
    #[serde(default)]
    pub context_tokens: u64,
    /// Model id (có tiền tố provider) đã tạo ra lượt gần nhất, dùng để tra giới hạn context
    #[serde(default)]
    pub context_model: String,
    /// Model đã chọn kèm mức của conversation (vd. `claude-cli:claude-haiku-5-5-high`), lấy từ lượt gửi gần nhất.
    /// Rỗng nếu chưa ghi nhận (conversation cũ trước khi có tính năng này).
    #[serde(default)]
    pub selected_model: String,
    /// Conversation được ghim trong project (lưu ở máy chủ, xem `store::set_conversation_pinned`)
    #[serde(default)]
    pub pinned: bool,
    /// Danh sách conversation thành viên khi đây là conversation ghép (chuỗi conversation `thread`).
    /// Rỗng với conversation đơn; có từ 2 phần tử trở lên thì Agent map vẽ song song mỗi thành viên một gốc.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub merged_members: Vec<MergedMemberSummary>,
}

fn default_source() -> String {
    "agy".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PlanArtifactInfo {
    pub file_name: String,
    pub file_path: String,
    pub title: String,
    pub summary: String,
    pub updated_at: String,
    pub request_feedback: bool,
    pub content: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PlanActionRequest {
    pub conversation_id: String,
    pub file_name: String,
    pub action: String,
    #[serde(default)]
    pub feedback: String,
    #[serde(default)]
    pub model: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ModelQuotaBucket {
    pub bucket_id: String,
    pub display_name: String,
    #[serde(default)]
    pub description: String,
    pub window: String,
    pub remaining_fraction: f64,
    pub remaining_percent: f64,
    #[serde(default)]
    pub reset_time: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ModelQuotaGroup {
    pub display_name: String,
    #[serde(default)]
    pub description: String,
    pub buckets: Vec<ModelQuotaBucket>,
}

/// Quota của một provider (`agy` hoặc `claude`): `GET /api/quota/<provider>`.
/// Khi không lấy được dữ liệu thì `groups` rỗng và `error` ghi lý do.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QuotaReport {
    pub provider: String,
    #[serde(default)]
    pub groups: Vec<ModelQuotaGroup>,
    #[serde(default)]
    pub error: String,
    /// URL xác minh tài khoản Google khi agy báo `VALIDATION_REQUIRED` (Verification Required)
    #[serde(default)]
    pub verification_url: String,
}

/// Quota của mọi provider: `GET /api/quota` và socket `quotas:update`
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QuotaSnapshot {
    pub agy: QuotaReport,
    pub claude: QuotaReport,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChatSendRequest {
    #[serde(default)]
    pub prompt: String,
    #[serde(default)]
    pub project_path: String,
    #[serde(default)]
    pub conversation_id: String,
    #[serde(default)]
    pub agent_name: String,
    #[serde(default)]
    pub model: String,
    /// Ảnh đính kèm (base64). Rỗng nếu tin nhắn chỉ có chữ.
    #[serde(default)]
    pub images: Vec<ChatImage>,
    /// Mã do app tạo cho mỗi tin nhắn. Gửi lại cùng mã (khi lần trước không nhận được phản hồi)
    /// không tạo lượt trùng: server nhớ mã đã nhận trong `chat_client_messages`.
    #[serde(default)]
    pub client_message_id: Option<String>,
    /// Bật chế độ Project Manager cho lượt gửi này (server tiêm ngữ cảnh delta).
    #[serde(default)]
    pub pm_mode: bool,
    /// Tài khoản agy chạy lượt này (JSON `agyAccountId`). Rỗng/thiếu = tài khoản chính (Main). Chỉ chọn được
    /// khi conversation chưa có lượt nào; PM, worker và bot luôn để `None`.
    #[serde(default)]
    pub agy_account_id: Option<String>,
}

/// Một ảnh người dùng đính kèm vào tin nhắn chat
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChatImage {
    #[serde(default)]
    pub name: String,
    /// MIME khai báo từ client (chỉ để tham khảo; server tự nhận diện định dạng từ nội dung)
    #[serde(default)]
    pub mime_type: String,
    /// Nội dung file, base64 (có thể kèm tiền tố `data:<mime>;base64,`)
    pub data_base64: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChatSendResponse {
    pub ok: bool,
    pub conversation_id: String,
    pub project_path: String,
    pub error: String,
    /// Nguồn provider đã xử lý lượt chat: `claude-cli` hoặc `agy`
    #[serde(default)]
    pub source: String,
    /// Cách tin được nhận khi lượt đang chạy: `steer` (chèn vào lượt hiện tại), `followUp` (xếp hàng,
    /// gửi khi lượt hiện tại kết thúc) hoặc rỗng (tin bắt đầu một lượt mới ngay).
    #[serde(default)]
    pub delivery: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChatStopRequest {
    #[serde(default)]
    pub conversation_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConversationModelRequest {
    #[serde(default)]
    pub conversation_id: String,
    #[serde(default)]
    pub model: String,
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConversationTitleRequest {
    pub conversation_id: String,
    pub title: String,
}

/// Ghim/bỏ ghim conversation: `POST /api/conversation/pin`
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConversationPinRequest {
    #[serde(default)]
    pub conversation_id: String,
    #[serde(default)]
    pub pinned: bool,
}

/// Ghim/bỏ ghim project: `POST /api/project/pin`
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProjectPinRequest {
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub pinned: bool,
}

/// Sửa tay giới hạn context của một model (id có tiền tố provider)
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ModelContextLimitRequest {
    #[serde(default)]
    pub model: String,
    #[serde(default)]
    pub limit: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerFileEntry {
    pub name: String,
    pub path: String,
    pub is_dir: bool,
    pub size: u64,
    pub modified_at: String,
    #[serde(default)]
    pub permissions: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerDirListResponse {
    pub ok: bool,
    pub current_path: String,
    pub parent_path: String,
    pub entries: Vec<ServerFileEntry>,
    pub error: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerFileReadResponse {
    pub ok: bool,
    pub path: String,
    pub name: String,
    pub size: u64,
    #[serde(default)]
    pub mtime_ms: i64,
    #[serde(default)]
    pub truncated: bool,
    pub is_binary: bool,
    #[serde(default)]
    pub is_image: bool,
    pub content: String,
    pub git_diff: String,
    pub error: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerFileWriteRequest {
    pub path: String,
    pub content: String,
    pub expected_mtime_ms: Option<i64>,
    #[serde(default)]
    pub create: bool,
    #[serde(default)]
    pub create_only: bool,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerFileCreateRequest {
    pub path: String,
    pub kind: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerFileRenameRequest {
    pub from: String,
    pub to: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerFileDeleteRequest {
    pub path: String,
    #[serde(default)]
    pub permanent: bool,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerFileOperationStatus {
    pub ok: bool,
    pub error: String,
    pub error_code: &'static str,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerFileWriteResponse {
    #[serde(flatten)]
    pub status: ServerFileOperationStatus,
    pub path: String,
    pub size: u64,
    pub mtime_ms: i64,
    pub conflict: bool,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerFileCreateResponse {
    #[serde(flatten)]
    pub status: ServerFileOperationStatus,
    pub path: String,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerFileRenameResponse {
    #[serde(flatten)]
    pub status: ServerFileOperationStatus,
    pub from: String,
    pub to: String,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ServerFileDeleteResponse {
    #[serde(flatten)]
    pub status: ServerFileOperationStatus,
    pub path: String,
    pub trashed: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionStepsPageResponse {
    pub session_id: String,
    pub steps: Vec<AgentStep>,
    pub has_more: bool,
    pub earliest_step_index: usize,
    pub total_steps: usize,
}

/// Một trang lịch sử để chia sẻ: các bước có `step_index` trong
/// `[from_step + page * page_size, from_step + (page + 1) * page_size)`, tăng dần theo thời gian.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionSharePageResponse {
    pub session_id: String,
    pub from_step: usize,
    pub page: usize,
    pub page_size: usize,
    pub total_pages: usize,
    pub last_step_index: usize,
    pub total_steps: usize,
    pub has_more: bool,
    pub steps: Vec<AgentStep>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CreateProjectRequest {
    pub name: String,
    #[serde(default = "default_project_template")]
    pub template: String,
    #[serde(default)]
    pub description: String,
}

fn default_project_template() -> String {
    "standard".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CreateProjectResponse {
    pub ok: bool,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub project: Option<ProjectWorkspace>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GitSyncStatus {
    pub project_path: String,
    pub project_name: String,
    pub branch: String,
    pub ahead_count: usize,
    pub last_commit_hash: String,
    pub last_commit_message: String,
    pub last_commit_author: String,
    pub last_commit_at: String,
    pub is_ahead: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GitPushRequest {
    pub project_path: String,
    #[serde(default)]
    pub branch: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GitPushResponse {
    pub ok: bool,
    pub message: String,
    #[serde(default)]
    pub output: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

fn default_stage_all() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GitCommitCreateRequest {
    pub project_path: String,
    pub message: String,
    #[serde(default = "default_stage_all")]
    pub stage_all: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GitCommitCreateResponse {
    pub ok: bool,
    pub message: String,
    #[serde(default)]
    pub commit_hash: String,
    #[serde(default)]
    pub branch: String,
    #[serde(default)]
    pub committed_files: usize,
    #[serde(default)]
    pub output: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProjectAgentsResponse {
    pub ok: bool,
    pub project_path: String,
    pub project_name: String,
    pub available_agents: Vec<String>,
    pub custom_agents: Vec<CustomAgentSpec>,
    pub skills: Vec<CustomAgentSpec>,
    pub rules: Vec<CustomAgentSpec>,
    #[serde(default)]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClaudeExtensionsResponse {
    pub ok: bool,
    pub items: Vec<CustomAgentSpec>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GitCommitSummary {
    pub hash: String,
    pub short_hash: String,
    pub author_name: String,
    pub author_email: String,
    pub committed_at: String,
    pub relative_time: String,
    pub subject: String,
    pub body: String,
    pub parent_hashes: Vec<String>,
    pub refs: Vec<String>,
    pub is_head: bool,
    pub files_count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GitHistoryResponse {
    pub ok: bool,
    pub project_path: String,
    pub project_name: String,
    pub current_branch: String,
    pub branches: Vec<String>,
    pub total_commits: usize,
    pub commits: Vec<GitCommitSummary>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GitCommitFileChange {
    pub path: String,
    pub status: String,
    pub additions: usize,
    pub deletions: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GitCommitDetailResponse {
    pub ok: bool,
    pub project_path: String,
    pub hash: String,
    pub short_hash: String,
    pub author_name: String,
    pub author_email: String,
    pub committed_at: String,
    pub relative_time: String,
    pub subject: String,
    pub body: String,
    pub parent_hashes: Vec<String>,
    pub refs: Vec<String>,
    pub files: Vec<GitCommitFileChange>,
    pub diff: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AIQuestion {
    pub id: String,
    pub conversation_id: String,
    pub step_index: usize,
    pub question: String,
    pub created_at: String,
    pub answered_at: Option<String>,
    pub answer: Option<String>,
    pub is_pending: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AIQuestionResponse {
    pub question_id: String,
    pub answer: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AIQuestionsResponse {
    pub ok: bool,
    pub conversation_id: String,
    pub questions: Vec<AIQuestion>,
    #[serde(default)]
    pub error: Option<String>,
}

/// Lượt chat đang chờ tự gửi lại sau khi bị rate limit (phát qua event `retry:update`)
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PendingRetryDto {
    pub conversation_id: String,
    pub provider: String,
    /// Thông điệp lỗi gốc từ CLI
    pub reason: String,
    /// Thời điểm sẽ gửi lại (RFC3339, UTC)
    pub retry_at: String,
    /// Lần gửi lại thứ mấy (1 = lần đầu tự thử lại)
    pub attempt: u32,
    pub max_attempts: u32,
    /// Căn cứ chọn thời điểm: `quota` (reset quota), `message` (CLI báo thời gian chờ), `interval` (cấu hình)
    pub wait_source: String,
    /// Mô tả ngắn cho người dùng, ví dụ `Chờ reset quota · Phiên 5 giờ`
    pub wait_detail: String,
    /// Thời điểm quota reset (RFC3339, UTC) khi `wait_source` là `quota`
    pub reset_at: Option<String>,
    /// Đang gửi lại (đã đến giờ, lượt chat đang được khởi tạo)
    #[serde(default)]
    pub sending: bool,
}

/// Cấu hình tự gửi lại của một conversation. Chưa lưu thì dùng giá trị mặc định.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RetryConfigDto {
    #[serde(default)]
    pub conversation_id: String,
    /// Bật (auto retry): lượt bị giới hạn tự hẹn giờ gửi lại. Tắt (mặc định): hỏi người dùng
    /// bằng hộp xác nhận (`RetryDecisionDto`) trước khi hẹn gửi lại.
    #[serde(default)]
    pub enabled: bool,
    /// Nội dung gửi lại. Rỗng = gửi lại đúng nội dung của lượt bị giới hạn
    #[serde(default)]
    pub prompt: String,
    /// Số lần gửi lại tối đa cho một lượt (0 = không gửi lại)
    #[serde(default = "retry_default_max_attempts")]
    pub max_attempts: u32,
    /// Khoảng chờ (phút) khi không có thời điểm reset quota hoặc khi tắt `use_quota_reset`
    #[serde(default = "retry_default_interval_minutes")]
    pub interval_minutes: u32,
    /// Chờ đến thời điểm quota reset (đọc từ dữ liệu quota của provider)
    #[serde(default = "retry_default_true")]
    pub use_quota_reset: bool,
}

/// Giới hạn cấu hình tự gửi lại (kiểm tra ở API và khi lưu)
pub const RETRY_MAX_ATTEMPTS_LIMIT: u32 = 20;
pub const RETRY_INTERVAL_MINUTES_MIN: u32 = 1;
pub const RETRY_INTERVAL_MINUTES_MAX: u32 = 720;
pub const RETRY_PROMPT_MAX_CHARS: usize = 4000;
const RETRY_DEFAULT_MAX_ATTEMPTS: u32 = 8;
const RETRY_DEFAULT_INTERVAL_MINUTES: u32 = 5;

fn retry_default_true() -> bool {
    true
}

/// Lượt bị giới hạn đang chờ người dùng quyết định (hẹn gửi lại hoặc bỏ qua). Lưu trong SQLite
/// `retry_decisions` nên còn sau khi server khởi động lại.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct RetryDecisionDto {
    pub conversation_id: String,
    pub provider: String,
    /// Thông điệp lỗi gốc của lượt
    pub reason: String,
    /// Lần gửi lại đang đề xuất (1 = lần đầu sau lượt bị giới hạn)
    pub attempt: u32,
    pub max_attempts: u32,
    pub created_at: String,
}

/// Người dùng xác nhận hẹn gửi lại; `auto_retry` bật auto retry cho conversation này
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RetryConfirmRequest {
    #[serde(default)]
    pub conversation_id: String,
    #[serde(default)]
    pub auto_retry: bool,
}

fn retry_default_max_attempts() -> u32 {
    RETRY_DEFAULT_MAX_ATTEMPTS
}

fn retry_default_interval_minutes() -> u32 {
    RETRY_DEFAULT_INTERVAL_MINUTES
}

impl Default for RetryConfigDto {
    fn default() -> Self {
        Self {
            conversation_id: String::new(),
            enabled: false,
            prompt: String::new(),
            max_attempts: RETRY_DEFAULT_MAX_ATTEMPTS,
            interval_minutes: RETRY_DEFAULT_INTERVAL_MINUTES,
            use_quota_reset: true,
        }
    }
}

/// Tin nhắn đã hẹn giờ gửi vào một conversation (`chat/schedule.rs`)
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct ScheduledSendDto {
    pub id: String,
    pub conversation_id: String,
    pub project_path: String,
    pub model: String,
    pub agent_name: String,
    pub prompt: String,
    /// Thời điểm gửi (RFC3339, UTC)
    pub run_at: String,
    pub created_at: String,
}

/// Yêu cầu hẹn giờ gửi. Thời điểm gửi tính theo đồng hồ server: `delaySeconds` tính từ lúc nhận yêu cầu.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScheduleSendRequest {
    #[serde(default)]
    pub conversation_id: String,
    #[serde(default)]
    pub project_path: String,
    #[serde(default)]
    pub model: String,
    #[serde(default)]
    pub agent_name: String,
    #[serde(default)]
    pub prompt: String,
    #[serde(default)]
    pub delay_seconds: i64,
}

/// Hủy một tin nhắn đã hẹn giờ
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScheduleCancelRequest {
    #[serde(default)]
    pub id: String,
}

/// Yêu cầu thao tác trên lịch tự gửi lại của một conversation (hủy, gửi ngay)
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RetryConversationRequest {
    #[serde(default)]
    pub conversation_id: String,
}

/// Máy SSH gửi xuống client. Không chứa mật khẩu hay private key, chỉ cho biết đã có hay chưa.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SshHostDto {
    pub id: i64,
    pub name: String,
    pub host: String,
    pub port: u16,
    pub username: String,
    /// `password` hoặc `key`
    pub auth_type: String,
    pub has_password: bool,
    pub has_key: bool,
    /// Mục mặc định "Máy này": không sửa, không xóa
    pub builtin: bool,
}

/// Thêm/sửa máy SSH. Để trống `password` hoặc `privateKey` khi sửa nghĩa là giữ nguyên giá trị đã lưu.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SshHostSaveRequest {
    #[serde(default)]
    pub id: i64,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub host: String,
    #[serde(default = "default_ssh_port")]
    pub port: u16,
    #[serde(default)]
    pub username: String,
    #[serde(default = "default_auth_type")]
    pub auth_type: String,
    #[serde(default)]
    pub password: String,
    #[serde(default)]
    pub private_key: String,
}

fn default_ssh_port() -> u16 {
    22
}

fn default_auth_type() -> String {
    "password".to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SshHostIdRequest {
    #[serde(default)]
    pub id: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SshExecRequest {
    #[serde(default)]
    pub host_id: i64,
    #[serde(default)]
    pub command: String,
    #[serde(default = "default_exec_timeout")]
    pub timeout_secs: u64,
    /// Mật khẩu người dùng vừa nhập sau khi server báo `needsPassword`. Rỗng = dùng mật khẩu đã lưu.
    #[serde(default)]
    pub password: String,
    /// Lưu `password` vào máy này trước khi chạy
    #[serde(default)]
    pub save_password: bool,
}

fn default_exec_timeout() -> u64 {
    30
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SshExecResponse {
    pub ok: bool,
    pub exit_code: Option<i32>,
    pub stdout: String,
    pub stderr: String,
    pub error: String,
    /// `ssh` cần mật khẩu (chưa có hoặc sai): app hỏi người dùng rồi chạy lại
    pub needs_password: bool,
    /// Loại mật khẩu cần (`ssh` | `sudo`), để app hiện đúng hộp thoại
    pub password_kind: String,
}

/// Mở phiên terminal SSH tương tác trên máy đã lưu
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SshTerminalOpenRequest {
    #[serde(default)]
    pub host_id: i64,
    #[serde(default = "default_term_cols")]
    pub cols: u16,
    #[serde(default = "default_term_rows")]
    pub rows: u16,
    /// Thư mục làm việc ban đầu cho phiên máy này (rỗng = mặc định `$HOME`)
    #[serde(default)]
    pub cwd: String,
}

fn default_term_cols() -> u16 {
    100
}

fn default_term_rows() -> u16 {
    30
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SshTerminalInputRequest {
    #[serde(default)]
    pub session_id: String,
    /// Dữ liệu bàn phím, mã hóa base64
    #[serde(default)]
    pub data: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SshTerminalResizeRequest {
    #[serde(default)]
    pub session_id: String,
    #[serde(default = "default_term_cols")]
    pub cols: u16,
    #[serde(default = "default_term_rows")]
    pub rows: u16,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SshTerminalSessionRequest {
    #[serde(default)]
    pub session_id: String,
}

/// Kết quả gắn lại phiên terminal: đầu ra đã đệm (base64) để vẽ lại màn hình
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SshTerminalAttachResponse {
    pub ok: bool,
    pub session_id: String,
    pub host_name: String,
    pub buffer: String,
    pub error: String,
    /// Phiên đang chờ mật khẩu: app hiện hộp thoại nhập
    pub awaiting_password: bool,
    /// Lần nhập mật khẩu trước bị từ chối
    pub password_wrong: bool,
    /// Loại mật khẩu đang chờ (`ssh` | `sudo`)
    pub password_kind: String,
    /// Thư mục làm việc ban đầu của phiên (rỗng với phiên SSH máy xa)
    #[serde(default)]
    pub cwd: String,
}

/// Mật khẩu người dùng nhập cho phiên terminal đang chờ (`ssh:password`)
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SshPasswordSubmitRequest {
    #[serde(default)]
    pub session_id: String,
    #[serde(default)]
    pub password: String,
    #[serde(default)]
    pub save_password: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SshPasswordSubmitResponse {
    pub ok: bool,
    pub error: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SshTerminalOpenResponse {
    pub ok: bool,
    pub session_id: String,
    pub error: String,
}

/// Container Docker đang chạy trên máy SSH
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DockerContainerDto {
    pub id: String,
    pub name: String,
    pub image: String,
    pub state: String,
    pub status: String,
    pub ports: String,
    /// Tên compose project (label `com.docker.compose.project`), rỗng nếu không thuộc compose
    pub project: String,
    /// Tên service compose (label `com.docker.compose.service`)
    pub service: String,
    pub created: String,
}

/// Phiên Docker: một kết nối SSH giữ sẵn tới máy, kèm kết quả quét gần nhất
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DockerSessionDto {
    pub session_id: String,
    pub host_id: i64,
    pub host_name: String,
    pub started_at: String,
    /// Kết nối SSH còn sống (lần kiểm tra gần nhất)
    pub connected: bool,
    pub scanned_at: String,
    /// Lỗi của lần kiểm tra/quét gần nhất (rỗng = ổn)
    pub error: String,
    pub containers: Vec<DockerContainerDto>,
}

/// Kết quả chung của các API Docker. `session` = trạng thái sau khi thực hiện thao tác.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DockerSessionResponse {
    pub ok: bool,
    pub error: String,
    pub session: Option<DockerSessionDto>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DockerOpenRequest {
    #[serde(default)]
    pub host_id: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DockerSessionIdRequest {
    #[serde(default)]
    pub session_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DockerActionRequest {
    #[serde(default)]
    pub session_id: String,
    /// `stop` hoặc `restart`
    #[serde(default)]
    pub action: String,
    #[serde(default)]
    pub container_ids: Vec<String>,
}

/// Mở luồng log của một container trong phiên Docker
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DockerLogsOpenRequest {
    #[serde(default)]
    pub session_id: String,
    #[serde(default)]
    pub container_id: String,
    #[serde(default = "default_log_tail")]
    pub tail: u32,
}

fn default_log_tail() -> u32 {
    300
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DockerLogsOpenResponse {
    pub ok: bool,
    pub stream_id: String,
    pub error: String,
}

/// Ping, dừng một luồng log
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DockerLogsStreamRequest {
    #[serde(default)]
    pub stream_id: String,
}

/// Đặt đường dẫn LSP cho một ngôn ngữ. `path` rỗng = xóa cấu hình, dùng lại đường dẫn tự dò.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LspSettingRequest {
    #[serde(default)]
    pub language: String,
    #[serde(default)]
    pub path: String,
}

/// Định nghĩa của ký hiệu tại vị trí con trỏ (dòng, cột đếm từ 0)
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CodeDefinitionRequest {
    #[serde(default)]
    pub path: String,
    #[serde(default)]
    pub line: u32,
    #[serde(default)]
    pub character: u32,
}

/// Thông tin tóm tắt một conversation (không kèm steps, lanes, files): dùng cho `sessions:list`
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionSummary {
    pub id: String,
    pub title: String,
    pub created_at: String,
    pub updated_at: String,
    pub status: String,
    pub current_phase: String,
    pub project_name: String,
    pub project_path: String,
    pub source: String,
    pub context_tokens: u64,
    pub context_model: String,
    /// Model kèm mức đã chọn của conversation (xem `ConversationSession::selected_model`)
    #[serde(default)]
    pub selected_model: String,
    /// Conversation được ghim (xem `ConversationSession::pinned`)
    #[serde(default)]
    pub pinned: bool,
    pub is_running: bool,
    pub is_interrupted: bool,
    pub files_count: usize,
    pub pending_plans: Vec<PlanArtifactInfo>,
    /// Mã tài khoản agy sandbox (`sb-...`) chứa conversation; rỗng = tài khoản chính (Main) hoặc
    /// provider khác. JSON cũ không có trường này vẫn đọc được (mặc định rỗng).
    #[serde(default)]
    pub agy_account_id: String,
    /// Mã tài khoản CLI sandbox (`sb-...`) cho Claude Code / Codex; rỗng = tài khoản chính (Main)
    /// hoặc provider khác. Bỏ qua khi serialize rỗng; JSON cũ không có trường này vẫn đọc được.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub cli_account_id: String,
}

/// Model của một tài khoản agy sandbox trong `meta:update`. `modelIds` là id đầy đủ (`agy:<model>`),
/// cùng id với tài khoản chính nhưng chạy bằng hub của tài khoản sandbox này.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgySandboxModelsDto {
    pub account_id: String,
    pub label: String,
    pub model_ids: Vec<String>,
}

/// Metadata dùng chung (project, model, máy chủ): `meta:update`
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MetaPayload {
    pub projects: Vec<ProjectWorkspace>,
    pub available_models: Vec<String>,
    /// Model agy của từng tài khoản sandbox đang bật (chỉ có khi đã đăng nhập và lấy được model)
    #[serde(default)]
    pub agy_sandbox_models: Vec<AgySandboxModelsDto>,
    /// Các mức suy nghĩ (effort) CLI hỗ trợ, đọc từ `claude --help`; rỗng nếu không đọc được
    pub effort_levels: Vec<String>,
    pub model_labels: HashMap<String, String>,
    pub model_context_limits: HashMap<String, u64>,
    pub hostname: String,
    pub lan_ips: Vec<String>,
    pub port: u16,
    pub timestamp: String,
    /// Thư mục project đã chọn trong Khởi tạo (rỗng nếu chưa chọn): client dùng làm gốc, không tự đoán
    pub workspace_root: String,
    /// Thư mục home của user đang chạy server (gốc duyệt file)
    pub home_dir: String,
}

/// Trạng thái đăng nhập agy (`/api/agy/auth/*`)

/// Trạng thái đăng nhập claude (`/api/claude/auth/*`)
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ClaudeAuthResponse {
    pub ok: bool,
    pub logged_in: bool,
    pub email: String,
    pub subscription_type: String,
    /// Link đăng nhập Anthropic đang chờ mã xác thực (rỗng nếu không có phiên đăng nhập)
    pub login_url: String,
    pub error: String,
}

/// Mã xác thực (hoặc URL trang callback) người dùng dán sau khi đăng nhập Anthropic
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClaudeLoginSubmitRequest {
    pub code: String,
}

/// Mã xác thực (hoặc URL trang callback) người dùng dán vào app (`agy:auth:submit`, `/api/agy/auth/login/submit`)
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgyLoginSubmitRequest {
    pub code: String,
}

/// Trạng thái đăng nhập agy đẩy qua Socket.IO (`agy:auth:update`) và trả cho `agy:auth:*` (ack).
/// `phase`: idle | logged_out | unknown | login_terminal | logged_in | failed | cancelled | expired
/// `login_terminal`: đang có terminal SSH chạy `agy` để người dùng tự đăng nhập (kèm `ssh_session_id`)
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AgyAuthEvent {
    pub ok: bool,
    pub phase: String,
    pub logged_in: bool,
    /// URL Google OAuth đầy đủ lấy từ terminal đăng nhập (rỗng nếu chưa có)
    #[serde(default)]
    pub login_url: String,
    /// Bước đăng nhập trong terminal: waiting_link | awaiting_token | verifying | awaiting_terms (rỗng ngoài luồng)
    #[serde(default)]
    pub login_stage: String,
    pub error: String,
    /// Phiên SSH đang chạy `agy` (chỉ có khi có terminal đăng nhập đang mở)
    #[serde(default)]
    pub ssh_session_id: String,
    /// Id máy SSH đã lưu của máy này (cùng lúc với `ssh_session_id`)
    #[serde(default)]
    pub ssh_host_id: i64,
    /// URL xác minh tài khoản Google khi agy gặp lỗi `VALIDATION_REQUIRED` (Verification Required)
    #[serde(default)]
    pub verification_url: String,
    /// Thông điệp giải thích khi tài khoản agy cần xác minh
    #[serde(default)]
    pub verification_message: String,
}

/// Kết quả kiểm tra lại xác minh tài khoản agy (`POST /api/agy/verification/recheck`)
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AgyVerificationRecheckResponse {
    pub ok: bool,
    /// `true` khi không còn yêu cầu xác minh (tài khoản hoạt động bình thường)
    pub verified: bool,
    #[serde(default)]
    pub verification_url: String,
    #[serde(default)]
    pub message: String,
    #[serde(default)]
    pub error: String,
}

/// Trạng thái đăng nhập claude đẩy qua Socket.IO (`claude:auth:update`) và trả cho `claude:auth:*` (ack).
/// `phase`: idle | logged_out | waiting_code | verifying | logged_in | failed | cancelled | expired
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ClaudeAuthEvent {
    pub ok: bool,
    pub phase: String,
    pub logged_in: bool,
    pub email: String,
    pub subscription_type: String,
    /// Link đăng nhập Anthropic đang chờ mã (rỗng nếu không có phiên)
    pub login_url: String,
    pub error: String,
}

/// Trạng thái tài khoản hai bên (socket `accounts:status`): agy và Claude Code CLI
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountsStatus {
    pub agy_logged_in: bool,
    pub agy_email: String,
    /// Gói của tài khoản agy, ví dụ "Pro" (lấy từ hub)
    pub agy_plan: String,
    pub claude_logged_in: bool,
    /// Gói của tài khoản Claude, ví dụ "pro" (từ credentials)
    pub claude_plan: String,
}

// ---- SFTP (máy SSH đã lưu) ----

/// Mở hoặc gắn lại phiên SFTP cho một máy đã lưu. `password` rỗng = dùng mật khẩu đã lưu.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SftpOpenRequest {
    #[serde(default)]
    pub host_id: i64,
    #[serde(default)]
    pub password: String,
    #[serde(default)]
    pub save_password: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SftpSessionRequest {
    #[serde(default)]
    pub session_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SftpPathRequest {
    #[serde(default)]
    pub session_id: String,
    #[serde(default)]
    pub path: String,
}

/// Thao tác trên mục: `mkdir`, `rename` (đến `target`), `delete` (`isDir` = xóa cả cây)
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SftpOpRequest {
    #[serde(default)]
    pub session_id: String,
    #[serde(default)]
    pub action: String,
    #[serde(default)]
    pub path: String,
    #[serde(default)]
    pub target: String,
    #[serde(default)]
    pub is_dir: bool,
}

/// Tải lên file (base64). `overwrite` = ghi đè khi đã có file cùng tên.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SftpUploadRequest {
    #[serde(default)]
    pub session_id: String,
    #[serde(default)]
    pub path: String,
    #[serde(default)]
    pub data_base64: String,
    #[serde(default)]
    pub overwrite: bool,
}

/// Mục trong thư mục trên máy đích
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SftpEntryDto {
    pub name: String,
    pub path: String,
    pub is_dir: bool,
    pub is_link: bool,
    pub size: u64,
    pub modified: String,
    pub mode: String,
    /// Giây unix; null khi máy đích không cho biết (SSH)
    pub modified_unix: Option<i64>,
}

/// Chuẩn bị tải xuống các mục đã chọn (một file trực tiếp, nhiều mục/thư mục thành zip)
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SftpDownloadRequest {
    #[serde(default)]
    pub session_id: String,
    #[serde(default)]
    pub paths: Vec<String>,
}

/// Một tiến trình trên máy đang theo dõi (task manager)
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ProcessRowDto {
    pub pid: u32,
    pub ppid: u32,
    pub user: String,
    /// Trạng thái theo `ps` (R, S, D, Z, T...)
    pub state: String,
    /// % CPU (theo một nhân, có thể quá 100 khi đa luồng)
    pub cpu_pct: f64,
    pub rss_kb: u64,
    /// % RAM vật lý của máy
    pub mem_pct: f64,
    pub elapsed_secs: u64,
    pub command: String,
}

/// Ảnh chụp tiến trình của một máy: CPU/RAM tổng và danh sách tiến trình
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProcessSnapshotDto {
    pub host_id: i64,
    pub host_name: String,
    pub sampled_at: String,
    pub cpu_count: u32,
    pub mem_total_kb: u64,
    /// % CPU của từng nhân (giống htop). Rỗng nếu máy không cung cấp số liệu theo nhân (macOS).
    #[serde(default)]
    pub cpu_cores: Vec<CpuCoreDto>,
    /// % CPU tổng của cả máy (trung bình các nhân); -1 nếu không đo được
    #[serde(default = "unknown_cpu_pct")]
    pub cpu_total_pct: f64,
    pub processes: Vec<ProcessRowDto>,
}

fn unknown_cpu_pct() -> f64 {
    -1.0
}

/// Mức sử dụng CPU của một nhân
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct CpuCoreDto {
    /// Số thứ tự nhân (0, 1, 2...)
    pub index: u32,
    pub usage_pct: f64,
}

/// Kết quả đọc tiến trình (REST): `snapshot` rỗng khi lỗi
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProcessSnapshotResponse {
    pub ok: bool,
    pub error: String,
    pub snapshot: Option<ProcessSnapshotDto>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProcessKillRequest {
    #[serde(default)]
    pub host_id: i64,
    #[serde(default)]
    pub pid: u32,
    /// `TERM` (kết thúc êm) hoặc `KILL` (buộc dừng)
    #[serde(default)]
    pub signal: String,
    /// Mật khẩu sudo người dùng vừa nhập (rỗng = dùng mật khẩu đã lưu của máy)
    #[serde(default)]
    pub password: String,
}

/// Kết quả dừng tiến trình. `needsPassword` = cần mật khẩu sudo (`error` ghi lý do, ví dụ sai mật khẩu).
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProcessKillResponse {
    pub ok: bool,
    pub error: String,
    pub needs_password: bool,
    pub password_kind: String,
    /// Danh sách sau thao tác (đối soát), có cả khi thao tác lỗi nếu đọc được
    pub snapshot: Option<ProcessSnapshotDto>,
}

fn is_zero_u8(v: &u8) -> bool {
    *v == 0
}

fn is_zero_u32(v: &u32) -> bool {
    *v == 0
}

fn is_zero_u64(v: &u64) -> bool {
    *v == 0
}

fn is_zero_usize(v: &usize) -> bool {
    *v == 0
}

/// Trạng thái stream trực tiếp của một sub-agent (đọc từ `active_streams` hoặc nhận qua `delegation:stream`).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SubagentLiveStateDto {
    pub is_running: bool,
    #[serde(default)]
    pub active_step_type: String,
    #[serde(default)]
    pub streaming_text: String,
    #[serde(default)]
    pub thinking_text: String,
    #[serde(default)]
    pub thinking_tokens: u64,
    #[serde(default)]
    pub error: String,
}

/// Ngữ cảnh PM Plan gắn với một sub-agent (khi sub-agent thuộc kế hoạch phân rã PM).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SubagentPmContextDto {
    pub plan_id: String,
    pub plan_task_id: String,
    #[serde(default)]
    pub plan_status: String,
    #[serde(default)]
    pub wave: u32,
    #[serde(default)]
    pub estimated_complexity: String,
    #[serde(default)]
    pub priority_rank: Option<u32>,
    #[serde(default)]
    pub scope_files: Vec<String>,
    #[serde(default)]
    pub depends_on: Vec<String>,
    #[serde(default)]
    pub acceptance_criteria: Vec<String>,
    #[serde(default)]
    pub retries_used: u32,
}

/// Thông tin chi tiết đầy đủ cho widget `SubagentDetailSheet` (`GET /api/subagent/detail`).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SubagentDetailDto {
    pub id: String,
    #[serde(default)]
    pub task_id: String,
    #[serde(default)]
    pub child_conversation_id: String,
    #[serde(default)]
    pub parent_id: String,
    #[serde(default)]
    pub root_conversation_id: String,
    pub name: String,
    #[serde(default)]
    pub role: String,
    #[serde(default)]
    pub target_repo: String,
    pub status: String,
    #[serde(default)]
    pub is_delegated: bool,
    #[serde(default)]
    pub depth: u8,
    #[serde(default)]
    pub provider: String,
    #[serde(default)]
    pub assigned_model: String,
    #[serde(default)]
    pub requested_model: String,
    #[serde(default)]
    pub executed_model: String,
    #[serde(default)]
    pub reasoning_effort: String,
    #[serde(default)]
    pub prompt: String,
    #[serde(default)]
    pub current_action_text: String,
    #[serde(default)]
    pub current_tool_name: String,
    #[serde(default)]
    pub started_at: String,
    #[serde(default)]
    pub updated_at: String,
    #[serde(default)]
    pub finished_at: Option<String>,
    #[serde(default)]
    pub total_input_tokens: u64,
    #[serde(default)]
    pub total_output_tokens: u64,
    #[serde(default)]
    pub total_cache_tokens: u64,
    #[serde(default)]
    pub context_tokens: u64,
    #[serde(default)]
    pub total_steps: usize,
    #[serde(default)]
    pub steps: Vec<AgentStep>,
    #[serde(default)]
    pub files_touched: Vec<FileTouchRecord>,
    #[serde(default)]
    pub fallback_attempts: u32,
    #[serde(default)]
    pub fallback_history: Vec<String>,
    #[serde(default)]
    pub summary: String,
    #[serde(default)]
    pub error: String,
    #[serde(default)]
    pub live: Option<SubagentLiveStateDto>,
    #[serde(default)]
    pub pm_context: Option<SubagentPmContextDto>,
}

// ---------------------------------------------------------------------------
// Delegation / PM Mode DTOs
// ---------------------------------------------------------------------------

/// Một dòng trong bảng thứ tự ưu tiên giao việc (priority theo thứ tự trong mảng, 0 = cao nhất).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct DelegationModelRule {
    pub model: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub role_hint: String,
    #[serde(default = "default_model_max_concurrent")]
    pub max_concurrent: u32,
    #[serde(default)]
    pub skip_when_quota_below_pct: Option<u8>,
    /// Các độ khó wave mà model này được ưu tiên đảm nhận (`"small"`, `"medium"`, `"large"`).
    /// Rỗng = áp dụng chung / fallback theo thứ tự Priority.
    #[serde(default)]
    pub complexities: Vec<String>,
}

fn default_true() -> bool {
    true
}

fn default_model_max_concurrent() -> u32 {
    2
}

fn default_max_depth() -> u8 {
    1
}

fn default_max_subagents() -> u32 {
    6
}

fn default_max_concurrent_total() -> u32 {
    2
}

fn default_timeout_secs() -> u64 {
    600
}

fn default_max_task_retries() -> u32 {
    2
}

fn default_decision_timeout_mins() -> u32 {
    15
}

fn default_max_verify_rounds() -> u32 {
    3
}

/// Cấu hình điều phối đa model & PM Mode trong Cài đặt.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct DelegationSettings {
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub models: Vec<DelegationModelRule>,
    /// Độ sâu tối đa của cây giao việc (1..=4, mặc định 1 = chỉ PM chính giao việc).
    #[serde(default = "default_max_depth")]
    pub max_depth: u8,
    /// Tổng số sub-agent tối đa được tạo trên toàn bộ cây conversation gốc.
    #[serde(default = "default_max_subagents")]
    pub max_subagents: u32,
    /// Số sub-agent chạy đồng thời tối đa trên toàn bộ cây conversation gốc.
    #[serde(default = "default_max_concurrent_total")]
    pub max_concurrent_total: u32,
    /// Tự chuyển sang model ưu tiên tiếp theo khi model trước lỗi / rate-limit.
    #[serde(default = "default_true")]
    pub auto_fallback_on_error: bool,
    /// Tự động duyệt và thực thi kế hoạch phân rã PM (không chờ người dùng bấm duyệt).
    #[serde(default)]
    pub auto_approve_plan: bool,
    /// Thời gian chờ mặc định cho một lượt giao việc (giây).
    #[serde(default = "default_timeout_secs")]
    pub default_timeout_secs: u64,
    #[serde(default = "default_max_task_retries")]
    pub max_task_retries: u32,
    #[serde(default = "default_decision_timeout_mins")]
    pub decision_timeout_mins: u32,
    #[serde(default = "default_max_verify_rounds")]
    pub max_verify_rounds: u32,
    /// Ưu tiên model theo độ khó của task/wave (`"small"` | `"medium"` | `"large"` → model ID).
    #[serde(default)]
    pub complexity_models: std::collections::BTreeMap<String, String>,
    /// Mức quota CÒN LẠI tối thiểu (%) của cửa sổ 5 giờ: model cùng CLI với điều phối viên bị chặn giao việc
    /// khi quota 5h còn lại thấp hơn mức này (để dành quota cho điều phối viên). 0 = tắt (0..=100).
    #[serde(default)]
    pub coordinator_quota_ceiling_pct: u8,
}

impl Default for DelegationSettings {
    fn default() -> Self {
        Self {
            enabled: true,
            models: Vec::new(),
            max_depth: default_max_depth(),
            max_subagents: default_max_subagents(),
            max_concurrent_total: default_max_concurrent_total(),
            auto_fallback_on_error: true,
            auto_approve_plan: false,
            default_timeout_secs: default_timeout_secs(),
            max_task_retries: default_max_task_retries(),
            decision_timeout_mins: default_decision_timeout_mins(),
            max_verify_rounds: default_max_verify_rounds(),
            complexity_models: std::collections::BTreeMap::new(),
            coordinator_quota_ceiling_pct: 0,
        }
    }
}

/// Bản ghi một task giao việc đã lưu trong SQLite.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DelegatedTaskDto {
    pub task_id: String,
    pub root_conversation_id: String,
    pub parent_conversation_id: String,
    pub parent_member_source: String,
    pub parent_step_index: usize,
    pub depth: u8,
    pub child_conversation_id: String,
    pub child_provider: String,
    pub requested_model: String,
    pub assigned_model: String,
    pub title: String,
    pub role: String,
    pub prompt_brief: String,
    pub project_path: String,
    pub status: String,
    pub summary: String,
    pub error: String,
    pub fallback_attempts: u32,
    pub fallback_history: Vec<String>,
    pub spawned_at: String,
    pub finished_at: Option<String>,
    pub updated_at: String,
    #[serde(default)]
    pub files_modified: Vec<String>,
}

/// Sự kiện PM đã được ghi vào nhật ký của conversation cha.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PmEventDto {
    pub seq: i64,
    pub parent_conversation_id: String,
    pub plan_id: String,
    pub kind: String,
    pub task_id: String,
    pub created_at: String,
    pub payload: serde_json::Value,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TaskReport {
    pub status: String,
    #[serde(default)]
    pub summary: String,
    #[serde(default)]
    pub files_changed: Vec<String>,
    #[serde(default)]
    pub checks: Vec<String>,
    #[serde(default)]
    pub issues: Vec<String>,
}

/// Trạng thái PM Mode + ngân sách sub-agent của một conversation.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PmModeStatusDto {
    pub conversation_id: String,
    pub root_conversation_id: String,
    pub enabled: bool,
    pub feature_enabled: bool,
    pub configured_model_count: usize,
    pub depth: u8,
    pub max_depth: u8,
    pub used_subagents: u32,
    pub max_subagents: u32,
    pub remaining_subagents: u32,
    pub running_subagents: u32,
    pub max_concurrent_total: u32,
    /// Khóa khung chat khi kế hoạch PM của chuỗi đang chạy (`null` nếu không khóa)
    #[serde(default)]
    pub lock: Option<crate::delegation::lock::PmLock>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PmModeSetRequest {
    pub conversation_id: String,
    pub enabled: bool,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DelegationStartRequest {
    pub parent_conversation_id: String,
    #[serde(default)]
    pub project_path: String,
    #[serde(default)]
    pub title: String,
    pub prompt: String,
    #[serde(default)]
    pub role: String,
    #[serde(default)]
    pub model: String,
    #[serde(default)]
    pub preferred_role_hint: String,
    #[serde(default)]
    pub parent_step_index: usize,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DelegationReplyRequest {
    pub task_id: String,
    pub prompt: String,
    #[serde(default)]
    pub model: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DelegationCancelRequest {
    pub task_id: String,
}

// ---------------------------------------------------------------------------
// PM Decomposition Plan DTOs (khung phân rã công việc + duyệt / tự duyệt)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PmPlanTaskInput {
    pub id: String,
    pub title: String,
    #[serde(default)]
    pub role: String,
    #[serde(default)]
    pub preferred_role_hint: String,
    #[serde(default)]
    pub model: String,
    #[serde(default)]
    pub scope_files: Vec<String>,
    #[serde(default)]
    pub depends_on: Vec<String>,
    pub prompt: String,
    #[serde(default)]
    pub acceptance_criteria: Vec<String>,
    #[serde(default)]
    pub estimated_complexity: String,
}

pub type PmPlanSubmitTask = PmPlanTaskInput;

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PmPlanSubmitRequest {
    pub parent_conversation_id: String,
    #[serde(default)]
    pub project_path: String,
    pub goal: String,
    #[serde(default)]
    pub assumptions: Vec<String>,
    #[serde(default)]
    pub verification_steps: Vec<String>,
    pub tasks: Vec<PmPlanTaskInput>,
}

/// Một task trong bản kế hoạch PM (đã gán model dự kiến, tầng wave và trạng thái thực thi live).
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PmPlanTaskDto {
    pub id: String,
    pub title: String,
    pub role: String,
    #[serde(default)]
    pub preferred_role_hint: String,
    #[serde(default)]
    pub requested_model: String,
    #[serde(default)]
    pub assigned_model: String,
    #[serde(default)]
    pub priority_rank: Option<u32>,
    #[serde(default)]
    pub wave: usize,
    #[serde(default)]
    pub scope_files: Vec<String>,
    #[serde(default)]
    pub depends_on: Vec<String>,
    pub prompt: String,
    #[serde(default)]
    pub acceptance_criteria: Vec<String>,
    #[serde(default)]
    pub estimated_complexity: String,
    /// `planned` | `queued` | `running` | `completed` | `failed` | `interrupted` | `cancelled` | `blocked` | `superseded` | `skipped`
    pub status: String,
    #[serde(default)]
    pub task_id: String,
    #[serde(default)]
    pub child_conversation_id: String,
    #[serde(default)]
    pub summary: String,
    #[serde(default)]
    pub error: String,
    #[serde(default)]
    pub fallback_attempts: u32,
    #[serde(default)]
    pub retries_used: u32,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub(super) failure_kind: String,
    #[serde(default)]
    pub files_modified: Vec<String>,
    /// Ghi chú của người dùng cho bước này khi kế hoạch đang chờ duyệt.
    #[serde(default)]
    pub user_note: String,
    /// `""` (không có ghi chú) | `open` (chờ điều phối viên xử lý) | `addressed` (đã trả lời/sửa).
    #[serde(default)]
    pub note_status: String,
    /// Phản hồi của điều phối viên cho ghi chú.
    #[serde(default)]
    pub coordinator_reply: String,
}

/// Kế hoạch phân rã công việc của PM Mode cho một conversation.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PmPlanDto {
    pub plan_id: String,
    pub root_conversation_id: String,
    pub parent_conversation_id: String,
    pub project_path: String,
    pub goal: String,
    #[serde(default)]
    pub assumptions: Vec<String>,
    #[serde(default)]
    pub verification_steps: Vec<String>,
    /// `pending_approval` | `approved` | `executing` | `verifying` | `needs_fix` | `completed` | `unresolved` | `rejected` | `cancelled`
    pub status: String,
    #[serde(default)]
    pub auto_approved: bool,
    #[serde(default)]
    pub reject_reason: String,
    pub tasks: Vec<PmPlanTaskDto>,
    #[serde(default)]
    pub verify_round: u32,
    /// Số lần kế hoạch đã được điều phối viên sửa khi chờ duyệt (`edit_plan`).
    #[serde(default)]
    pub revision: u32,
    /// Người dùng đã yêu cầu điều phối viên sửa kế hoạch và chưa có bản sửa mới.
    #[serde(default)]
    pub revision_requested: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(super) decision_deadline_at: Option<chrono::DateTime<chrono::Utc>>,
    pub created_at: String,
    pub updated_at: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PmPlanActionRequest {
    pub plan_id: String,
    #[serde(default)]
    pub reason: String,
    /// Khi duyệt có thể bật luôn tự duyệt cho các kế hoạch sau.
    #[serde(default)]
    pub enable_auto_approve: Option<bool>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PmPlanTaskOverrideRequest {
    pub plan_id: String,
    pub plan_task_id: String,
    pub model: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PmPlanTaskNoteRequest {
    pub plan_id: String,
    pub plan_task_id: String,
    /// Rỗng = xóa ghi chú.
    #[serde(default)]
    pub note: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PmPlanRevisionRequest {
    pub plan_id: String,
    #[serde(default)]
    pub general_note: String,
}

/// Chỉnh một task của kế hoạch chờ duyệt. Task đã có: chỉ đổi trường được gửi.
/// Task mới (id chưa có): bắt buộc `title` và `prompt`.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PmPlanTaskEdit {
    pub id: String,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default)]
    pub role: Option<String>,
    /// Model ID cụ thể do điều phối viên chọn; chuỗi rỗng bị từ chối (400).
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub scope_files: Option<Vec<String>>,
    #[serde(default)]
    pub depends_on: Option<Vec<String>>,
    #[serde(default)]
    pub prompt: Option<String>,
    #[serde(default)]
    pub acceptance_criteria: Option<Vec<String>>,
    #[serde(default)]
    pub estimated_complexity: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PmPlanReply {
    pub plan_task_id: String,
    pub reply: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PmPlanEditRequest {
    pub plan_id: String,
    #[serde(default)]
    pub goal: Option<String>,
    #[serde(default)]
    pub assumptions: Option<Vec<String>>,
    #[serde(default)]
    pub verification_steps: Option<Vec<String>>,
    #[serde(default)]
    pub tasks: Vec<PmPlanTaskEdit>,
    #[serde(default)]
    pub remove_task_ids: Vec<String>,
    #[serde(default)]
    pub replies: Vec<PmPlanReply>,
}

/// Tài khoản agy chạy trong sandbox `bwrap` (màn Tài khoản).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct AgySandboxAccount {
    pub id: String,
    pub label: String,
    pub email: String,
    pub plan: String,
    /// Đã đăng nhập (đã có email của tài khoản).
    pub logged_in: bool,
    /// Hub agy riêng của tài khoản đang chạy.
    pub hub_running: bool,
    pub enabled: bool,
    /// Chia sẻ `~/.git-credentials` và `~/.config/git` chỉ đọc vào sandbox (mặc định tắt).
    #[serde(default)]
    pub share_git: bool,
    /// Chia sẻ `~/.ssh` và socket `SSH_AUTH_SOCK` chỉ đọc vào sandbox (mặc định tắt).
    #[serde(default)]
    pub share_ssh: bool,
    /// Phiên D-Bus + keyring riêng của tài khoản đã sẵn sàng (hub lưu được token).
    #[serde(default)]
    pub keyring_ready: bool,
}

/// Máy này có chạy được agy trong sandbox không (Linux + có `bwrap`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct AgySandboxAvailability {
    pub supported: bool,
    /// Đường dẫn `bwrap` đã dò được, rỗng nếu không có.
    pub bwrap_path: String,
    /// Lý do không khả dụng (tiếng Việt), rỗng nếu `supported`.
    pub reason: String,
}

/// `POST /api/agy/sandbox/accounts`
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgySandboxCreateRequest {
    #[serde(default)]
    pub label: String,
}

/// `PATCH /api/agy/sandbox/accounts/:id`
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgySandboxRenameRequest {
    /// Nhãn mới; rỗng/thiếu khi chỉ đổi cờ chia sẻ (và không có cờ nào thì báo lỗi nhãn rỗng).
    #[serde(default)]
    pub label: String,
    /// Bật/tắt chia sẻ git; thiếu thì giữ nguyên.
    #[serde(default)]
    pub share_git: Option<bool>,
    /// Bật/tắt chia sẻ ssh; thiếu thì giữ nguyên.
    #[serde(default)]
    pub share_ssh: Option<bool>,
}

/// `PUT /api/conversation/agy-account`; `accountId` rỗng hoặc thiếu nghĩa là gỡ tài khoản.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConversationAgyAccountRequest {
    #[serde(default)]
    pub conversation_id: String,
    #[serde(default)]
    pub account_id: Option<String>,
}

#[cfg(test)]
mod agy_account_id_dto_tests {
    use super::*;

    fn summary_json_without_account() -> serde_json::Value {
        serde_json::json!({
            "id": "c1", "title": "t", "createdAt": "", "updatedAt": "", "status": "completed",
            "currentPhase": "completed", "projectName": "p", "projectPath": "/p", "source": "agy",
            "contextTokens": 0, "contextModel": "", "isRunning": false, "isInterrupted": false,
            "filesCount": 0, "pendingPlans": []
        })
    }

    #[test]
    fn session_summary_old_json_without_agy_account_id_still_parses() {
        let s: SessionSummary = serde_json::from_value(summary_json_without_account()).unwrap();
        assert_eq!(s.agy_account_id, "");
        assert!(!s.pinned);
    }

    #[test]
    fn session_summary_new_json_round_trips_camel_case_account_id() {
        let mut v = summary_json_without_account();
        v["agyAccountId"] = serde_json::json!("sb-abc");
        let s: SessionSummary = serde_json::from_value(v).unwrap();
        assert_eq!(s.agy_account_id, "sb-abc");
        let out = serde_json::to_value(&s).unwrap();
        assert_eq!(out["agyAccountId"], "sb-abc");
        assert!(out.get("agy_account_id").is_none());
    }

    #[test]
    fn session_summary_ignores_unknown_fields_like_old_clients() {
        let mut v = summary_json_without_account();
        v["fieldFromTheFuture"] = serde_json::json!(1);
        assert!(serde_json::from_value::<SessionSummary>(v).is_ok());
    }

    #[test]
    fn session_summary_old_json_without_cli_account_id_parses_and_omits_when_empty() {
        let s: SessionSummary = serde_json::from_value(summary_json_without_account()).unwrap();
        assert_eq!(s.cli_account_id, "");
        let out = serde_json::to_value(&s).unwrap();
        assert!(out.get("cliAccountId").is_none());
        assert!(out.get("cli_account_id").is_none());
    }

    #[test]
    fn session_summary_new_json_round_trips_camel_case_cli_account_id() {
        let mut v = summary_json_without_account();
        v["source"] = serde_json::json!("claude-cli");
        v["cliAccountId"] = serde_json::json!("sb-cli123");
        let s: SessionSummary = serde_json::from_value(v).unwrap();
        assert_eq!(s.cli_account_id, "sb-cli123");
        let out = serde_json::to_value(&s).unwrap();
        assert_eq!(out["cliAccountId"], "sb-cli123");
        assert!(out.get("cli_account_id").is_none());
    }
}

#[cfg(test)]
mod chat_send_account_tests {
    use super::*;

    #[test]
    fn old_json_without_agy_account_id_still_parses() {
        let req: ChatSendRequest =
            serde_json::from_str(r#"{"prompt":"hi","conversationId":"c1","model":"agy:x"}"#)
                .unwrap();
        assert_eq!(req.agy_account_id, None);
        assert_eq!(req.prompt, "hi");
    }

    #[test]
    fn json_with_agy_account_id_parses() {
        let req: ChatSendRequest =
            serde_json::from_str(r#"{"prompt":"hi","agyAccountId":"work-1"}"#).unwrap();
        assert_eq!(req.agy_account_id.as_deref(), Some("work-1"));
        let null_req: ChatSendRequest =
            serde_json::from_str(r#"{"prompt":"hi","agyAccountId":null}"#).unwrap();
        assert_eq!(null_req.agy_account_id, None);
    }
}
