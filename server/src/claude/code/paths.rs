use super::*;
use crate::cli_sandbox::CliKind;
use sha2::{Digest, Sha256};

/// Số file session tối đa được quét (mới nhất trước)
pub(super) const MAX_SESSION_FILES: usize = 200;
/// Số step tối đa gửi kèm trong snapshot (giống session Antigravity)
pub(super) const SNAPSHOT_STEP_LIMIT: usize = 100;

pub(super) fn home_dir() -> PathBuf {
    crate::infra::paths::home_dir()
}

/// Thư mục `~/.claude/projects` của tài khoản chính (Main).
pub fn projects_dir() -> PathBuf {
    home_dir().join(".claude/projects")
}

/// Thư mục HOME của tài khoản Claude (`None`, `""` hoặc `"main"` = HOME tài khoản chính Main;
/// `Some("sb-...")` = `<app_data>/claude-sandboxes/<id>/home`).
/// Trả `None` nếu `account` không hợp lệ hoặc không dựng được profile (không rơi về Main).
pub fn claude_home_for(account: Option<&str>) -> Option<PathBuf> {
    let Some(id) = cli::normalize_account_id(account) else {
        return Some(home_dir());
    };
    let profile = crate::cli_sandbox::profile_for(CliKind::Claude, id).ok()?;
    Some(profile.home_dir().to_path_buf())
}

/// Thư mục `.claude` bên trong HOME của tài khoản (`<home>/.claude`).
#[allow(dead_code)]
pub fn claude_dir_for(account: Option<&str>) -> Option<PathBuf> {
    claude_home_for(account).map(|h| h.join(".claude"))
}

/// Thư mục `projects/` bên trong `.claude` của tài khoản (`<home>/.claude/projects`).
pub fn projects_dir_for(account: Option<&str>) -> Option<PathBuf> {
    claude_home_for(account).map(|h| h.join(".claude/projects"))
}

/// Thư mục `plans/` bên trong `.claude` của tài khoản (`<home>/.claude/plans`).
#[allow(dead_code)]
pub fn plans_dir_for(account: Option<&str>) -> Option<PathBuf> {
    claude_home_for(account).map(|h| h.join(".claude/plans"))
}

/// Xác định `account_id` tương ứng với thư mục gốc `projects_root` (`None` = Main).
/// Ưu tiên khớp chính xác trong `scanner::cli_roots(CliKind::Claude)`, sau đó nhận diện
/// bố cục chuẩn `<...>/claude-sandboxes/<id>/home/.claude/projects`.
pub(crate) fn infer_account_id(projects_root: &Path) -> Option<String> {
    if projects_root == projects_dir() {
        return None;
    }
    if let Some(found) = crate::scanner::cli_roots(CliKind::Claude)
        .into_iter()
        .find(|r| r.root == projects_root)
    {
        return found.account_id;
    }
    let is_projects = projects_root.file_name().and_then(|n| n.to_str()) == Some("projects");
    let dot_claude = projects_root.parent()?;
    let is_dot_claude = dot_claude.file_name().and_then(|n| n.to_str()) == Some(".claude");
    let home = dot_claude.parent()?;
    let is_home = home.file_name().and_then(|n| n.to_str()) == Some("home");
    let profile_dir = home.parent()?;
    let sandboxes_dir = profile_dir.parent()?;
    let is_claude_sb =
        sandboxes_dir.file_name().and_then(|n| n.to_str()) == Some(CliKind::Claude.dir_name());
    if is_projects && is_dot_claude && is_home && is_claude_sb {
        let id = profile_dir.file_name()?.to_str()?;
        if crate::cli_sandbox::validate_id(id).is_ok() {
            return Some(id.to_string());
        }
    }
    None
}

/// Khóa chỉ mục SQLite duy nhất theo `(projects_root, account_id, id)`:
/// - Main giữ nguyên `id` (tương thích hoàn toàn chỉ mục hiện có, không buộc dựng lại).
/// - Sandbox dùng `<account_id>::<id>` (đồng nhất `CliRoot::index_key` và `AgyRoot::index_key`).
/// - Gốc tùy ý khác Main chưa rõ tài khoản dùng tiền tố băm ổn định `root-<hex>::<id>`
///   để hai gốc cùng `session_id` không bao giờ ghi đè nhau.
pub(crate) fn index_key_in_root(
    projects_root: &Path,
    id: &str,
    account_id: Option<&str>,
) -> String {
    if let Some(acc) = cli::normalize_account_id(account_id) {
        return format!("{acc}::{id}");
    }
    if let Some(acc) = infer_account_id(projects_root) {
        return format!("{acc}::{id}");
    }
    if projects_root != projects_dir() {
        let digest = hex::encode(Sha256::digest(projects_root.to_string_lossy().as_bytes()));
        return format!("root-{}::{id}", &digest[..12]);
    }
    id.to_string()
}

/// Suy thư mục gốc `projects/` từ đường dẫn file session (hoặc file subagent trong `<id>/subagents/`).
pub(super) fn projects_root_of_session_path(path: &Path, is_subagent: bool) -> Option<&Path> {
    if is_subagent {
        // <projects_root>/<slug>/<session_id>/subagents/agent-<aid>.jsonl
        let subagents = path.parent()?;
        if subagents.file_name().and_then(|n| n.to_str()) == Some("subagents") {
            return subagents.parent()?.parent()?.parent();
        }
    }
    // <projects_root>/<slug>/<session_id>.jsonl
    path.parent()?.parent()
}

/// Suy thư mục HOME (`<home>`) từ thư mục gốc `projects/` (`<home>/.claude/projects`).
pub(crate) fn claude_home_from_projects_root(projects_root: &Path) -> Option<PathBuf> {
    let dot_claude = projects_root.parent()?;
    if dot_claude.file_name().and_then(|n| n.to_str()) == Some(".claude") {
        return dot_claude.parent().map(Path::to_path_buf);
    }
    None
}

/// Suy `(effective_account_id, db_key)` cho một file transcript Claude tại `path`.
pub(super) fn resolve_account_and_key(
    projects_root: Option<&Path>,
    path: &Path,
    is_subagent: bool,
    account_id: Option<&str>,
) -> Option<(Option<String>, String)> {
    let id = session_id_of(path)?;
    let root = projects_root.or_else(|| projects_root_of_session_path(path, is_subagent));
    let effective = cli::normalize_account_id(account_id)
        .map(str::to_string)
        .or_else(|| root.and_then(infer_account_id));
    let db_key = match root {
        Some(r) => index_key_in_root(r, &id, effective.as_deref()),
        None => match effective.as_deref() {
            Some(acc) => format!("{acc}::{id}"),
            None => id,
        },
    };
    Some((effective, db_key))
}
