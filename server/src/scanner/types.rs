use super::*;

/// Gốc dữ liệu hội thoại của Claude Code hoặc Codex (tài khoản chính hoặc tài khoản sandbox).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct CliRoot {
    /// `None` = tài khoản chính (Main); `Some(id)` = mã tài khoản sandbox (`sb-...`).
    pub account_id: Option<String>,
    /// Claude: `<home>/.claude/projects`; Codex: `<home>/.codex` (hoặc `$CODEX_HOME` cho Main).
    pub root: PathBuf,
}

impl CliRoot {
    pub fn main(root: PathBuf) -> Self {
        Self {
            account_id: None,
            root,
        }
    }

    pub fn sandbox(account_id: impl Into<String>, root: PathBuf) -> Self {
        let id = account_id.into();
        let trimmed = id.trim();
        Self {
            account_id: (!trimmed.is_empty()).then(|| trimmed.to_string()),
            root,
        }
    }

    pub fn is_main(&self) -> bool {
        self.account_id.is_none()
    }

    /// Mã tài khoản dạng chuỗi cho DTO (`""` = Main; `"sb-..."` = sandbox).
    pub fn account_id_str(&self) -> &str {
        self.account_id.as_deref().unwrap_or("")
    }

    /// Khóa chỉ mục duy nhất theo gốc: Main giữ nguyên `id`, sandbox dùng `<account_id>::<id>`
    /// (đồng nhất quy ước với `AgyRoot::index_key`).
    pub fn index_key(&self, id: &str) -> String {
        match self.account_id.as_deref() {
            Some(acc) if !acc.is_empty() => format!("{acc}::{id}"),
            _ => id.to_string(),
        }
    }
}

#[derive(Debug, Clone)]
pub(super) struct DbConversationMeta {
    pub title: String,
    pub project_name: String,
    pub project_path: String,
    #[allow(dead_code)]
    pub status: String,
    pub parent_id: String,
    pub agent_name: String,
}

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub(super) struct SpawnedSubagentMeta {
    pub id: String,
    pub name: String,
    pub role: String,
    pub prompt: String,
    pub step_index: usize,
    /// Thời điểm bước gọi (RFC 3339). `serde(default)`: state cũ chưa có, `sync` sẽ dựng lại
    #[serde(default)]
    pub created_at: String,
    pub status: String,
    pub last_action: String,
    pub tool_name: String,
    /// Model yêu cầu khi gọi `invoke_subagent` (nếu có)
    #[serde(default)]
    pub model: String,
}

/// Bước cuối của transcript: đủ để xác định trạng thái và việc agy có bị cắt không
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub(super) struct LastStepMeta {
    pub step_type: String,
    pub status: String,
    pub has_tool_calls: bool,
}

/// Metadata của một transcript agy, lưu trong SQLite (bảng `transcript_meta`). Không chứa các bước hội
/// thoại: chúng nằm trong transcript gốc và chỉ được nạp khi cần.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub(super) struct TranscriptMeta {
    /// Tiêu đề lấy từ prompt đầu tiên (chưa gộp với tiêu đề trong DB)
    pub first_prompt_title: String,
    pub created_at: String,
    pub updated_at: String,
    pub last_step: Option<LastStepMeta>,
    pub has_verify: bool,
    pub has_edit_or_parallel: bool,
    pub spawned_subagents: Vec<SpawnedSubagentMeta>,
    pub turn_spawn_start: usize,
    pub total_input_tokens: u64,
    pub total_output_tokens: u64,
    pub total_cache_tokens: u64,
    pub total_steps: usize,
    /// Repo đầu tiên trong danh sách tệp đã sửa (dùng khi conversation không có project)
    pub fallback_repo: String,
    /// Id conversation con xuất hiện trong các dòng spawn/invoke (dùng để nhận diện subagent)
    pub referenced_ids: Vec<String>,
}

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub(super) struct ParsedTranscript {
    pub id: String,
    pub title: String,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
    pub status: String,
    pub current_phase: String,
    pub steps: Vec<AgentStep>,
    pub files_touched: Vec<FileTouchRecord>,
    pub commands_run: Vec<CommandExecutionRecord>,
    pub spawned_subagents: Vec<SpawnedSubagentMeta>,
    /// Chỉ số đầu tiên trong `spawned_subagents` thuộc lượt hiện tại; các lượt trước chỉ là lịch sử
    pub turn_spawn_start: usize,
    pub total_input_tokens: u64,
    pub total_output_tokens: u64,
    pub total_cache_tokens: u64,
    pub project_name: String,
    pub project_path: String,
    pub total_steps: usize,
    /// Loại bước cuối (dùng để nhận diện lượt bị cắt); None khi không có bước nào
    pub last_step_type: Option<String>,
    /// Id conversation con được nhắc trong transcript (xem `TranscriptMeta::referenced_ids`)
    pub referenced_ids: Vec<String>,
}
