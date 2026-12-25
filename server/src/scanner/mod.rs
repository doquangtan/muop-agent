use crate::models::{
    AgentStep, ChatTurnStreamState, CommandExecutionRecord, ConversationSession, CustomAgentSpec,
    FileTouchRecord, GitSyncStatus, ModelQuotaBucket, ModelQuotaGroup, PlanArtifactInfo,
    ProjectWorkspace, QuotaReport, QuotaSnapshot, SessionStepsPageResponse, SubagentLane,
    ToolCallInfo,
};
use chrono::{DateTime, Utc};
use regex::Regex;
use rusqlite::{Connection, OpenFlags};
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime};

pub const DEFAULT_PORT: u16 = 8787;

/// Cổng server đang lắng nghe: biến `PORT` nếu hợp lệ, không thì `DEFAULT_PORT`
pub fn listen_port() -> u16 {
    std::env::var("PORT")
        .ok()
        .and_then(|s| s.parse::<u16>().ok())
        .unwrap_or(DEFAULT_PORT)
}
/// Thư mục brain của Antigravity (theo HOME của user đang chạy server)
pub fn brain_root() -> PathBuf {
    crate::infra::paths::antigravity_dir().join("brain")
}

/// SQLite tóm tắt conversation của Antigravity
pub fn summary_db_path() -> PathBuf {
    crate::infra::paths::antigravity_dir().join("conversation_summaries.db")
}

mod agy_turns;
mod catalog;
pub mod codex_rollout;
mod detail;
mod git_sync;
mod list;
mod meta_db;
mod plans;
mod projects;
pub mod quota_refresh;
mod quotas;
mod running;
mod subagents;
mod summary;
mod system;
mod text;
mod transcript;
pub(crate) use transcript::transcript_path as agy_transcript_path;
mod transcript_index;
pub(crate) use transcript_index::agy_sync_range;
mod types;
mod watch;

pub use agy_turns::*;
pub use catalog::*;
pub use detail::*;
pub use git_sync::*;
pub use list::*;
use meta_db::*;
pub use plans::*;
pub use projects::*;
pub use quotas::*;
pub use running::*;
use subagents::*;
pub use subagents::{agy_subagent_detail, agy_subagent_detail_by_child};
pub use summary::*;
pub use system::*;
use text::*;
use transcript::*;
use types::*;
pub use watch::*;

/// Resolve agy child IDs without opening or parsing the child transcript.
pub(crate) fn agy_parent(id: &str) -> Option<String> {
    if !brain_root().join(id).is_dir() {
        return None;
    }
    let cache = load_conversation_summary_meta();
    let parent = &cache.get(id)?.parent_id;
    (!parent.is_empty()).then(|| parent.clone())
}
