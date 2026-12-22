pub mod attachments;
pub mod context_window;
pub mod handoff;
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

/// Tiền tố id model để UI chọn đúng backend (phải khớp với `scanner::default_models`)
pub const AGY_PREFIX: &str = "agy:";
pub const CLAUDE_PREFIX: &str = "claude-cli:";

mod acp;
mod agy_cascade;
pub(crate) use agy_cascade::active_turns as agy_active_turns;
pub(crate) use agy_cascade::cascade_busy as agy_cascade_busy;
mod args;
mod claude_channel;

/// Từ chối câu hỏi đang chờ của Claude (nếu có) để lượt không treo; `true` nếu có câu hỏi.
pub(crate) async fn cancel_claude_question(state: &AppState, cid: &str, reason: &str) -> bool {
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
pub(crate) use claude_channel::answer_permission as answer_claude_permission;
pub(crate) use claude_channel::answer_plan as answer_claude_plan;
pub(crate) use claude_channel::set_stream_permission as set_acp_stream_permission;
pub(crate) use claude_channel::PlanAnswer;
pub(crate) use claude_channel::PERMISSION_WAIT;
use claude_channel::*;
use events::*;
pub use finish::*;
pub use provider::*;
pub use start::*;
pub use state::*;
use turn::*;
