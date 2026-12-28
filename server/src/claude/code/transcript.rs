use super::*;

/// Sub-agent được gọi trong session (tool `Agent`/`Task`), ghép với transcript con sau khi parse
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub(super) struct SpawnedAgent {
    pub(super) tool_use_id: String,
    pub(super) name: String,
    pub(super) role: String,
    pub(super) prompt: String,
    pub(super) agent_id: Option<String>,
    pub(super) completed: bool,
    /// Bước (assistant) chứa tool gọi subagent trong transcript cha. `default`: state đã lưu trước trường này
    /// vẫn đọc được (chỉ số bằng 0 cho đến khi chỉ mục được dựng lại, xem `INDEX_VERSION`)
    #[serde(default)]
    pub(super) step_index: usize,
    /// Thời điểm dòng transcript chứa lần gọi (RFC 3339), dùng để gắn lane vào đúng lượt
    #[serde(default)]
    pub(super) created_at: String,
    /// Model yêu cầu khi gọi tool `Agent`/`Task` (nếu có)
    #[serde(default)]
    pub(super) model: String,
}

/// Parse một file session thành `ConversationSession` (tối đa `TAIL_STEPS` bước cuối, có lanes) trong bộ nhớ,
/// không ghi vào SQLite. Chỉ dùng cho kiểm thử; đường dùng thật dùng chỉ mục (`session_indexed`).
#[cfg(test)]
pub(super) fn parse_session_file(path: &Path, is_subagent: bool) -> Option<ConversationSession> {
    parse_in_memory(path, is_subagent).map(|(session, _)| session)
}

/// Session và các sub-agent mà file này gọi (tool `Agent`/`Task`), dựng từ chỉ mục SQLite.
/// Dùng để dựng cây sub-agent: agent con có thể spawn agent cháu.
#[allow(dead_code)]
pub(super) fn parse_session_parts(
    path: &Path,
    is_subagent: bool,
) -> Option<(ConversationSession, Vec<SpawnedAgent>)> {
    parse_session_parts_in_root(None, path, is_subagent, None)
}

/// Như [`parse_session_parts`] nhưng khóa chỉ mục SQLite theo đúng gốc `root` và `account_id`.
pub(super) fn parse_session_parts_in_root(
    root: Option<&Path>,
    path: &Path,
    is_subagent: bool,
    account_id: Option<&str>,
) -> Option<(ConversationSession, Vec<SpawnedAgent>)> {
    session_indexed_in_root(
        root,
        path,
        is_subagent,
        !is_subagent,
        TAIL_STEPS,
        account_id,
    )
}
