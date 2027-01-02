pub mod attachments;
pub mod context_window;
pub mod handoff;
pub mod handoff_prompt;
pub mod quota_stall;
pub mod recovery;
pub mod retry;
pub mod schedule;
pub mod thread;

use crate::models::{ChatSendRequest, ChatSendResponse, ChatTurnStreamState};
use crate::scanner;
use chrono::Utc;
use serde_json::{json, Value};
use socketioxide::SocketIo;
use std::collections::HashMap;
use std::path::Path;
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::Instant;
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::process::Command;
use tokio::sync::oneshot;
use tokio::time::{timeout, Duration};

/// Lệnh slash do chính CLI xử lý (không phải văn bản cho model): phải là chữ đầu tiên của tin nhắn.
/// Không được chèn khối ngữ cảnh (PM, delta bàn giao) phía trước, nếu không CLI coi đó là chữ thường
/// và model trả lời "tôi không tự chạy được /compact".
pub fn is_cli_passthrough_command(text: &str) -> bool {
    let first = text.split_whitespace().next().unwrap_or("");
    matches!(first, "/compact")
}

/// Tiền tố id model để UI chọn đúng backend (phải khớp với `scanner::default_models`)
pub const AGY_PREFIX: &str = "agy:";
pub const CLAUDE_PREFIX: &str = "claude-cli:";
/// Tiền tố id model của Codex (`codex app-server`)
pub const CODEX_PREFIX: &str = "codex:";

mod acp;
mod agy_cascade;
pub(crate) use agy_cascade::active_turns as agy_active_turns;
pub(crate) use agy_cascade::cascade_busy as agy_cascade_busy;
mod args;
mod claude_channel;
mod codex_session;
pub(crate) mod opencode_session;

/// Từ chối câu hỏi đang chờ của Claude hoặc Codex (nếu có) để lượt không treo; `true` nếu có câu hỏi.
pub(crate) async fn cancel_claude_question(state: &AppState, cid: &str, reason: &str) -> bool {
    if opencode_session::cancel_form(cid).await
        || codex_session::cancel_user_input(state, cid, reason)
    {
        return true;
    }
    claude_channel::cancel_pending(state, cid, reason).await
}
mod claude_session;
mod events;
mod finish;
pub(crate) mod provider;
pub(crate) mod queue;
mod start;
mod state;
mod turn;

pub(crate) use acp::ASK_QUESTION_TOOL;
use acp::*;
pub use args::*;
pub(crate) use claude_channel::answer_plan as answer_claude_plan;
pub(crate) use claude_channel::set_stream_permission as set_acp_stream_permission;
pub(crate) use claude_channel::PlanAnswer;
use claude_channel::*;
pub(crate) use claude_session::session_busy as claude_session_busy;
/// Trả lời yêu cầu quyền dùng tool: Codex trước (yêu cầu của `codex app-server`), còn lại là Claude
pub(crate) use codex_session::answer_permission as answer_claude_permission;
// Chế độ quyền của Codex: API cài đặt quyền (provider `codex`) dùng hai hàm này
#[allow(unused_imports)]
pub use codex_session::{
    allow_pending_approvals as allow_pending_codex_approvals, codex_full_access,
    codex_permission_read, codex_permission_write,
};
use events::*;
pub use finish::*;
pub use provider::*;
pub use start::*;
pub use state::*;
use turn::*;

#[cfg(test)]
mod passthrough_command_tests {
    use super::is_cli_passthrough_command;

    #[test]
    fn compact_is_passthrough_with_or_without_args() {
        assert!(is_cli_passthrough_command("/compact"));
        assert!(is_cli_passthrough_command("  /compact giữ kế hoạch "));
    }

    #[test]
    fn ordinary_text_and_other_slashes_are_not_passthrough() {
        assert!(!is_cli_passthrough_command("hãy /compact giúp tôi"));
        assert!(!is_cli_passthrough_command("/plan làm X"));
        assert!(!is_cli_passthrough_command("/compactor"));
        assert!(!is_cli_passthrough_command(""));
    }
}
