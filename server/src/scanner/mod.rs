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

/// Mọi thư mục `.gemini/antigravity` của agy: tài khoản chính trước, rồi từng tài khoản sandbox đã đăng ký.
/// Dùng khi phải xóa hoặc tìm dữ liệu của một conversation mà chưa biết nó nằm ở gốc nào.
pub fn agy_antigravity_dirs() -> Vec<PathBuf> {
    meta_db::all_agy_roots()
        .into_iter()
        .map(|root| root.antigravity_dir)
        .collect()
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

/// Gốc agy chứa `id`, thử Main trước bằng một lệnh `stat` (đường nóng, không chạm SQLite);
/// chỉ khi Main không có mới tra các gốc sandbox.
fn agy_root_fast(id: &str) -> Option<AgyRoot> {
    if !is_safe_session_id(id) {
        return None;
    }
    let main = AgyRoot::main();
    if main.brain_dir().join(id).is_dir() {
        return Some(main);
    }
    resolve_agy_root_for_session(id).filter(|r| !r.is_main() && r.brain_dir().join(id).is_dir())
}

/// Resolve agy child IDs without opening or parsing the child transcript.
/// Tìm trên cả gốc Main lẫn gốc sandbox: id chỉ có trong gốc sandbox vẫn tra được cha.
pub(crate) fn agy_parent(id: &str) -> Option<String> {
    let root = agy_root_fast(id)?;
    let cache = load_summary_meta_for_root(&root, &[]);
    let parent = &cache.get(id)?.parent_id;
    (!parent.is_empty()).then(|| parent.clone())
}

/// Conversation agy `id` có transcript trên đĩa ở bất kỳ gốc nào (Main hoặc sandbox) không.
pub(crate) fn agy_transcript_exists(id: &str) -> bool {
    if !is_safe_session_id(id) {
        return false;
    }
    AgyRoot::main().transcript_path(id).is_file()
        || resolve_agy_root_for_session(id).is_some_and(|r| r.transcript_path(id).is_file())
}

/// Khóa chỉ mục SQLite (`transcript_state`) của conversation agy: Main giữ nguyên `id`,
/// sandbox là `<account>::<id>`. Không tìm thấy gốc nào thì dùng `id` (Main).
pub(crate) fn agy_index_key(id: &str) -> String {
    agy_root_fast(id)
        .map(|r| r.index_key(id))
        .unwrap_or_else(|| id.to_string())
}
