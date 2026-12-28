use super::*;
use crate::cli_sandbox::CliKind;
use crate::scanner::CliRoot;

pub(crate) fn fingerprint(path: &Path) -> Option<(u64, u64)> {
    let meta = fs::metadata(path).ok()?;
    let mtime = meta
        .modified()
        .ok()?
        .duration_since(UNIX_EPOCH)
        .ok()?
        .as_millis() as u64;
    Some((mtime, meta.len()))
}

/// Fingerprint của cả session, gồm transcript của sub-agent để cache làm mới khi sub-agent chạy
pub(super) fn session_fingerprint(path: &Path) -> Option<(u64, u64)> {
    let (mut mtime, mut size) = fingerprint(path)?;
    if let Ok(entries) = fs::read_dir(subagent_dir(path)) {
        for entry in entries.flatten() {
            if let Some((m, s)) = fingerprint(&entry.path()) {
                mtime = mtime.max(m);
                size += s;
            }
        }
    }
    Some((mtime, size))
}

pub(super) fn subagent_dir(session_path: &Path) -> PathBuf {
    session_path.with_extension("").join("subagents")
}

/// Liệt kê file session `.jsonl` mới nhất trong thư mục `projects_root` chỉ định.
/// Gốc không tồn tại trả về rỗng, không lỗi.
pub(super) fn list_session_files_in_root(projects_root: &Path) -> Vec<(PathBuf, (u64, u64))> {
    let mut files: Vec<(PathBuf, (u64, u64))> = Vec::new();
    let Ok(dirs) = fs::read_dir(projects_root) else {
        return files;
    };
    for dir in dirs.flatten() {
        let Ok(entries) = fs::read_dir(dir.path()) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("jsonl") {
                continue;
            }
            if let Some(fp) = session_fingerprint(&path) {
                files.push((path, fp));
            }
        }
    }
    files.sort_by(|a, b| b.1 .0.cmp(&a.1 .0));
    files.truncate(MAX_SESSION_FILES);
    files
}

/// Liệt kê file session `.jsonl` mới nhất trong toàn bộ thư mục projects của Main.
#[allow(dead_code)]
pub(super) fn list_session_files() -> Vec<(PathBuf, (u64, u64))> {
    list_session_files_in_root(&projects_dir())
}

/// Liệt kê file session `.jsonl` mới nhất của tài khoản chỉ định (`None` = Main).
#[allow(dead_code)]
pub(super) fn list_session_files_for(account: Option<&str>) -> Vec<(PathBuf, (u64, u64))> {
    projects_dir_for(account)
        .map(|root| list_session_files_in_root(&root))
        .unwrap_or_default()
}

fn is_safe_session_id(session_id: &str) -> bool {
    !session_id.is_empty()
        && !session_id.contains('/')
        && !session_id.contains('\\')
        && !session_id.contains("..")
}

/// Tìm file `<session-id>.jsonl` trong các thư mục project dưới `projects_root`.
pub(crate) fn find_session_file_in_root(projects_root: &Path, session_id: &str) -> Option<PathBuf> {
    if !is_safe_session_id(session_id) {
        return None;
    }
    let file_name = format!("{}.jsonl", session_id);
    let dirs = fs::read_dir(projects_root).ok()?;
    for dir in dirs.flatten() {
        let candidate = dir.path().join(&file_name);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

/// Tìm file `<session-id>.jsonl` trong các thư mục project của Main.
pub(crate) fn find_session_file(session_id: &str) -> Option<PathBuf> {
    find_session_file_in_root(&projects_dir(), session_id)
}

/// Tìm file `<session-id>.jsonl` theo tài khoản (`None` = Main, `Some(id)` = sandbox).
#[allow(dead_code)]
pub(crate) fn find_session_file_for(account: Option<&str>, session_id: &str) -> Option<PathBuf> {
    let root = projects_dir_for(account)?;
    find_session_file_in_root(&root, session_id)
}

/// Tìm `(CliRoot, path)` của `session_id` trên mọi gốc Claude đã đăng ký:
/// - Nếu conversation đã liên kết với một tài khoản sandbox trong store: chỉ tìm ở đúng gốc đó,
///   không rơi về Main khi thiếu.
/// - Nếu chưa liên kết: tìm theo thứ tự `scanner::cli_roots(CliKind::Claude)` (Main trước, rồi sandbox).
pub(crate) fn resolve_root_of(session_id: &str) -> Option<(CliRoot, PathBuf)> {
    if !is_safe_session_id(session_id) {
        return None;
    }
    if let Some(linked) = crate::infra::store::get_conversation_cli_account(session_id)
        .filter(|r| r.provider == CliKind::Claude.provider_key())
    {
        let root = projects_dir_for(Some(&linked.account_id))?;
        let path = find_session_file_in_root(&root, session_id)?;
        return Some((CliRoot::sandbox(linked.account_id, root), path));
    }
    let main_root = projects_dir();
    if let Some(path) = find_session_file_in_root(&main_root, session_id) {
        return Some((CliRoot::main(main_root), path));
    }
    for root in crate::scanner::cli_roots(CliKind::Claude) {
        if root.is_main() {
            continue;
        }
        if let Some(path) = find_session_file_in_root(&root.root, session_id) {
            return Some((root, path));
        }
    }
    None
}

/// Tìm file `<session-id>.jsonl` kèm mã tài khoản trên mọi gốc Claude (ưu tiên tài khoản liên kết).
#[allow(dead_code)]
pub(crate) fn find_session_file_any_root(session_id: &str) -> Option<(Option<String>, PathBuf)> {
    resolve_root_of(session_id).map(|(root, path)| (root.account_id, path))
}
