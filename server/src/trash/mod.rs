//! Thùng rác: xóa vĩnh viễn conversation và project đã ẩn.
//!
//! Đây là thao tác XÓA FILE THẬT (transcript agy/Claude/Codex, thư mục project) và không hoàn tác được.
//! Mọi đường dẫn đều được kiểm tra trước khi xóa: id và tên phải hợp lệ, không được là liên kết mềm.
//! Không giới hạn theo thư mục project: người dùng tự chịu trách nhiệm.

use crate::scanner::{codex_rollout, CliRoot};
use std::ffi::OsStr;
use std::path::{Path, PathBuf};
use std::time::Duration;
use std::{fs, io};

/// Conversation id hợp lệ: chỉ chữ/số, `-`, `_`; tối đa 128 ký tự. Chặn path traversal khi ghép đường dẫn.
pub fn is_safe_conversation_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 128
        && id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
}

/// Tên project hợp lệ: một thành phần thư mục thật, không phải `.`/`..`, không có `/`, `\` hay ký tự điều khiển.
pub fn is_safe_project_name(name: &str) -> bool {
    !name.is_empty()
        && name != "."
        && name != ".."
        && !name
            .chars()
            .any(|c| c == '/' || c == '\\' || c.is_control())
}

/// Mọi đường dẫn trên đĩa thuộc một conversation, theo các thư mục gốc đã cho (để kiểm thử được).
/// Chỉ trả về đường dẫn tồn tại (kể cả liên kết mềm, để việc xóa từ chối rõ ràng thay vì bỏ qua).
pub fn conversation_paths_in(
    cid: &str,
    brain: &Path,
    conversations: &Path,
    claude_projects: &Path,
) -> Vec<PathBuf> {
    let mut candidates = vec![brain.join(cid)];
    for suffix in ["db", "db-wal", "db-shm"] {
        candidates.push(conversations.join(format!("{cid}.{suffix}")));
    }
    if let Ok(dirs) = fs::read_dir(claude_projects) {
        for entry in dirs.flatten() {
            let dir = entry.path();
            if !dir.is_dir() {
                continue;
            }
            candidates.push(dir.join(format!("{cid}.jsonl")));
            candidates.push(dir.join(cid));
        }
    }
    candidates
        .into_iter()
        .filter(|p| fs::symlink_metadata(p).is_ok())
        .collect()
}

/// File phụ của agy theo conversation ngoài `brain/` và `conversations/`: ghi chú (`annotations/<id>.pbtxt`)
/// và khóa hiện diện (`presence/<id>.lock`). Chỉ trả về đường dẫn tồn tại.
pub fn agy_extra_paths(antigravity: &Path, cid: &str) -> Vec<PathBuf> {
    [
        antigravity.join("annotations").join(format!("{cid}.pbtxt")),
        antigravity.join("presence").join(format!("{cid}.lock")),
    ]
    .into_iter()
    .filter(|p| fs::symlink_metadata(p).is_ok())
    .collect()
}

/// Xóa dữ liệu agy của một conversation trong MỘT gốc `.gemini/antigravity` (Main hoặc sandbox):
/// brain, DB hội thoại, ghi chú, khóa hiện diện. Trả về số đường dẫn đã xóa.
pub fn purge_agy_root(antigravity: &Path, cid: &str) -> Result<usize, String> {
    if !is_safe_conversation_id(cid) {
        return Err("Conversation id không hợp lệ".to_string());
    }
    let mut paths = conversation_paths_in(
        cid,
        &antigravity.join("brain"),
        &antigravity.join("conversations"),
        // Không có thư mục project Claude trong gốc agy
        &antigravity.join("__no_claude_projects__"),
    );
    paths.extend(agy_extra_paths(antigravity, cid));
    for p in &paths {
        remove_path(p)?;
    }
    Ok(paths.len())
}

/// Khóa chỉ mục SQLite theo gốc tài khoản: Main giữ nguyên `cid`, sandbox dùng `<account_id>::<cid>`
/// (đồng nhất với `CliRoot::index_key` và `AgyRoot::index_key`).
pub fn cli_index_key(account_id: Option<&str>, cid: &str) -> String {
    match account_id.map(str::trim).filter(|a| !a.is_empty()) {
        Some(acc) => format!("{acc}::{cid}"),
        None => cid.to_string(),
    }
}

/// Tên tệp/thư mục trong `todos/` hoặc `tool-results/` có thuộc đúng conversation `cid` không.
/// Chặn khớp tiền tố nhầm (ví dụ `cid-1` không khớp `cid-10.json` hay `cid-1-extra.json`).
fn is_claude_aux_entry_for(name: &OsStr, cid: &str) -> bool {
    let Some(s) = name.to_str() else {
        return false;
    };
    if s == cid {
        return true;
    }
    let Some(rest) = s.strip_prefix(cid) else {
        return false;
    };
    rest == ".json" || rest == ".jsonl" || rest.starts_with("-agent-")
}

fn collect_claude_aux_dir(dir: &Path, cid: &str, paths: &mut Vec<PathBuf>) -> Result<(), String> {
    let meta = match fs::symlink_metadata(dir) {
        Ok(m) => m,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(format!("Không đọc được {}: {e}", dir.display())),
    };
    if meta.file_type().is_symlink() {
        // Chỉ báo lỗi nếu bên trong liên kết mềm thực sự có mục trùng `cid`.
        if let Ok(entries) = fs::read_dir(dir) {
            for entry in entries.flatten() {
                if is_claude_aux_entry_for(&entry.file_name(), cid) {
                    return Err(format!(
                        "{} là liên kết mềm, không xóa để tránh xóa nhầm nơi khác",
                        dir.display()
                    ));
                }
            }
        }
        return Ok(());
    }
    if !meta.is_dir() {
        return Ok(());
    }
    let entries =
        fs::read_dir(dir).map_err(|e| format!("Không đọc được {}: {e}", dir.display()))?;
    for entry in entries {
        let entry = entry.map_err(|e| format!("Không đọc được {}: {e}", dir.display()))?;
        if is_claude_aux_entry_for(&entry.file_name(), cid) {
            let path = entry.path();
            let entry_meta = fs::symlink_metadata(&path)
                .map_err(|e| format!("Không đọc được {}: {e}", path.display()))?;
            if entry_meta.file_type().is_symlink() {
                return Err(format!(
                    "{} là liên kết mềm, không xóa để tránh xóa nhầm nơi khác",
                    path.display()
                ));
            }
            paths.push(path);
        }
    }
    Ok(())
}

/// Tìm mọi đường dẫn Claude của `cid` trong MỘT gốc `<home>/.claude/projects`:
/// - `projects/<slug>/<cid>.jsonl`
/// - `projects/<slug>/<cid>/` (gồm `subagents/`, `tool-results/` bên trong session)
/// - `<home>/.claude/todos/` và `<home>/.claude/tool-results/` khớp `cid` (nếu nằm cạnh `projects/`)
///
/// Từ chối đi theo liên kết mềm nếu phát hiện mục trùng `cid` qua symlink.
pub fn claude_root_paths(claude_projects: &Path, cid: &str) -> Result<Vec<PathBuf>, String> {
    let mut paths = Vec::new();
    match fs::symlink_metadata(claude_projects) {
        Ok(meta) => {
            if meta.file_type().is_symlink() {
                return Err(format!(
                    "{} là liên kết mềm, không xóa để tránh xóa nhầm nơi khác",
                    claude_projects.display()
                ));
            }
            if meta.is_dir() {
                let entries = fs::read_dir(claude_projects)
                    .map_err(|e| format!("Không đọc được {}: {e}", claude_projects.display()))?;
                for entry in entries {
                    let entry = entry.map_err(|e| {
                        format!("Không đọc được {}: {e}", claude_projects.display())
                    })?;
                    let dir = entry.path();
                    let dir_meta = fs::symlink_metadata(&dir)
                        .map_err(|e| format!("Không đọc được {}: {e}", dir.display()))?;
                    let candidates = [dir.join(format!("{cid}.jsonl")), dir.join(cid)];
                    if dir_meta.file_type().is_symlink() {
                        if candidates.iter().any(|p| fs::symlink_metadata(p).is_ok()) {
                            return Err(format!(
                                "{} là liên kết mềm, không xóa để tránh xóa nhầm nơi khác",
                                dir.display()
                            ));
                        }
                        continue;
                    }
                    if !dir_meta.is_dir() {
                        continue;
                    }
                    for candidate in candidates {
                        if let Ok(m) = fs::symlink_metadata(&candidate) {
                            if m.file_type().is_symlink() {
                                return Err(format!(
                                    "{} là liên kết mềm, không xóa để tránh xóa nhầm nơi khác",
                                    candidate.display()
                                ));
                            }
                            paths.push(candidate);
                        }
                    }
                }
            }
        }
        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
        Err(e) => {
            return Err(format!("Không đọc được {}: {e}", claude_projects.display()));
        }
    }

    if claude_projects.file_name() == Some(OsStr::new("projects")) {
        if let Some(claude_dir) = claude_projects.parent() {
            collect_claude_aux_dir(&claude_dir.join("todos"), cid, &mut paths)?;
            collect_claude_aux_dir(&claude_dir.join("tool-results"), cid, &mut paths)?;
        }
    }
    Ok(paths)
}

/// Xóa dữ liệu Claude của một conversation trong MỘT gốc `<home>/.claude/projects` (Main hoặc sandbox).
/// Kiểm tra hết đường dẫn và symlink trước khi xóa để không xóa dở khi gặp symlink.
pub fn purge_claude_root(claude_projects: &Path, cid: &str) -> Result<usize, String> {
    if !is_safe_conversation_id(cid) {
        return Err("Conversation id không hợp lệ".to_string());
    }
    let paths = claude_root_paths(claude_projects, cid)?;
    for p in &paths {
        remove_path(p)?;
    }
    Ok(paths.len())
}

/// Xóa rollout Codex của một conversation trong MỘT gốc `CODEX_HOME` (Main hoặc sandbox):
/// gồm cả `sessions/` và `archived_sessions/`.
pub fn purge_codex_root(codex_home: &Path, cid: &str) -> Result<usize, String> {
    if !is_safe_conversation_id(cid) {
        return Err("Conversation id không hợp lệ".to_string());
    }
    let paths = codex_rollout_paths(cid, codex_home)?;
    for p in &paths {
        remove_path(p)?;
    }
    Ok(paths.len())
}

fn purge_cli_roots_for_account(
    roots: &[CliRoot],
    account_id: Option<&str>,
    cid: &str,
    purge_one: fn(&Path, &str) -> Result<usize, String>,
) -> Result<usize, String> {
    if !is_safe_conversation_id(cid) {
        return Err("Conversation id không hợp lệ".to_string());
    }
    let target = account_id.map(str::trim).filter(|a| !a.is_empty());
    let mut removed = 0usize;
    for root in roots {
        if root.account_id.as_deref() != target {
            continue;
        }
        removed += purge_one(&root.root, cid)?;
    }
    Ok(removed)
}

/// Xóa dữ liệu Claude chỉ ở các gốc thuộc đúng `account_id` (`None` = Main, `Some(id)` = sandbox).
pub fn purge_claude_roots_for_account(
    roots: &[CliRoot],
    account_id: Option<&str>,
    cid: &str,
) -> Result<usize, String> {
    purge_cli_roots_for_account(roots, account_id, cid, purge_claude_root)
}

/// Xóa dữ liệu Codex chỉ ở các gốc thuộc đúng `account_id` (`None` = Main, `Some(id)` = sandbox).
pub fn purge_codex_roots_for_account(
    roots: &[CliRoot],
    account_id: Option<&str>,
    cid: &str,
) -> Result<usize, String> {
    purge_cli_roots_for_account(roots, account_id, cid, purge_codex_root)
}

fn table_exists(conn: &rusqlite::Connection, name: &str) -> Result<bool, String> {
    conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1)",
        rusqlite::params![name],
        |r| r.get::<_, i64>(0),
    )
    .map(|v| v != 0)
    .map_err(|e| format!("Không kiểm tra được bảng {name}: {e}"))
}

/// Xóa chỉ mục SQLite cho đúng một khóa `(kind, index_key)` trong file DB chỉ định.
/// Không ảnh hưởng khóa của tài khoản khác (ví dụ xóa `sb-a::cid` giữ nguyên `cid` của Main và `sb-b::cid`).
pub fn remove_transcript_index_in(
    db_path: &Path,
    kind: &str,
    index_key: &str,
) -> Result<usize, String> {
    let lines_table = match kind {
        "agy" => "agy_transcript_lines",
        "claude" => "claude_transcript_lines",
        "codex" => "codex_transcript_lines",
        _ => return Err(format!("Loại chỉ mục không hợp lệ: {kind}")),
    };
    if index_key.trim().is_empty() || !db_path.exists() {
        return Ok(0);
    }
    let mut conn = rusqlite::Connection::open(db_path)
        .map_err(|e| format!("Không mở được chỉ mục {}: {e}", db_path.display()))?;
    conn.busy_timeout(Duration::from_secs(5))
        .map_err(|e| format!("Không đặt được busy_timeout: {e}"))?;
    let tx = conn
        .transaction()
        .map_err(|e| format!("Không mở được transaction chỉ mục: {e}"))?;
    let mut removed = 0usize;
    if table_exists(&tx, "transcript_meta")? {
        removed += tx
            .execute(
                "DELETE FROM transcript_meta WHERE kind = ?1 AND conversation_id = ?2",
                rusqlite::params![kind, index_key],
            )
            .map_err(|e| format!("Không xóa được transcript_meta: {e}"))?;
    }
    if table_exists(&tx, "transcript_state")? {
        removed += tx
            .execute(
                "DELETE FROM transcript_state WHERE kind = ?1 AND conversation_id = ?2",
                rusqlite::params![kind, index_key],
            )
            .map_err(|e| format!("Không xóa được transcript_state: {e}"))?;
    }
    if table_exists(&tx, lines_table)? {
        removed += tx
            .execute(
                &format!("DELETE FROM {lines_table} WHERE conversation_id = ?1"),
                rusqlite::params![index_key],
            )
            .map_err(|e| format!("Không xóa được {lines_table}: {e}"))?;
    }
    tx.commit()
        .map_err(|e| format!("Không commit được xóa chỉ mục: {e}"))?;
    Ok(removed)
}

/// Tìm mọi rollout trùng UUID, kể cả bản lưu trữ và bản trùng tên phiên ở ngày khác.
fn codex_rollout_paths(cid: &str, home: &Path) -> Result<Vec<PathBuf>, String> {
    let mut paths = Vec::new();
    if !codex_rollout::is_uuid(cid) {
        return Ok(paths);
    }
    for folder in ["sessions", "archived_sessions"] {
        collect_codex_rollouts(cid, &home.join(folder), 0, false, &mut paths)?;
    }
    Ok(paths)
}

fn collect_codex_rollouts(
    cid: &str,
    dir: &Path,
    depth: usize,
    through_link: bool,
    paths: &mut Vec<PathBuf>,
) -> Result<(), String> {
    let read_error = |e| format!("Không đọc được {}: {e}", dir.display());
    let meta = match fs::symlink_metadata(dir) {
        Ok(meta) => meta,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(read_error(e)),
    };
    let through_link = through_link || meta.is_symlink();
    let entries = fs::read_dir(dir).map_err(read_error)?;
    for entry in entries {
        let entry = entry.map_err(read_error)?;
        let path = entry.path();
        let kind = entry.file_type().map_err(read_error)?;
        if kind.is_dir() || (kind.is_symlink() && path.is_dir()) {
            if depth < codex_rollout::MAX_WALK_DEPTH {
                collect_codex_rollouts(cid, &path, depth + 1, through_link, paths)?;
            }
        } else if path.extension().is_some_and(|ext| ext == "jsonl")
            && codex_rollout::session_id_from_file_name(&path).as_deref() == Some(cid)
        {
            if through_link || !kind.is_file() {
                return Err(format!(
                    "{} không phải tệp rollout an toàn để xóa",
                    path.display()
                ));
            }
            paths.push(path);
        }
    }
    Ok(())
}

/// Xóa một file hoặc thư mục. Liên kết mềm bị từ chối (không theo vào đích để không xóa nhầm nơi khác).
pub fn remove_path(path: &Path) -> Result<(), String> {
    let meta = fs::symlink_metadata(path)
        .map_err(|e| format!("Không đọc được {}: {e}", path.display()))?;
    if meta.file_type().is_symlink() {
        return Err(format!(
            "{} là liên kết mềm, không xóa để tránh xóa nhầm nơi khác",
            path.display()
        ));
    }
    let result = if meta.is_dir() {
        fs::remove_dir_all(path)
    } else {
        fs::remove_file(path)
    };
    result.map_err(|e| format!("Không xóa được {}: {e}", path.display()))
}

/// Xóa toàn bộ dấu vết trên đĩa của một conversation. Trả về số đường dẫn đã xóa.
/// Dừng ở lỗi đầu tiên để không xóa dở rồi báo thành công.
pub fn purge_conversation_in(
    cid: &str,
    brain: &Path,
    conversations: &Path,
    claude_projects: &Path,
    codex_home: &Path,
) -> Result<usize, String> {
    if !is_safe_conversation_id(cid) {
        return Err("Conversation id không hợp lệ".to_string());
    }
    let mut paths = codex_rollout_paths(cid, codex_home)?;
    paths.extend(conversation_paths_in(
        cid,
        brain,
        conversations,
        claude_projects,
    ));
    for p in &paths {
        remove_path(p)?;
    }
    Ok(paths.len())
}

/// Thư mục project được phép xóa. `Ok(None)` khi thư mục không còn trên đĩa (không có gì để xóa).
/// Trả về đường dẫn đã canonical để xóa đúng đích đã kiểm tra.
pub fn project_dir_for_purge(root: &Path, name: &str) -> Result<Option<PathBuf>, String> {
    if !is_safe_project_name(name) {
        return Err("Tên project không hợp lệ".to_string());
    }
    let candidate = root.join(name);
    let meta = match fs::symlink_metadata(&candidate) {
        Ok(m) => m,
        Err(_) => return Ok(None),
    };
    if meta.file_type().is_symlink() {
        return Err("Thư mục project là liên kết mềm, không xóa".to_string());
    }
    if !meta.is_dir() {
        return Err("Đường dẫn project không phải thư mục".to_string());
    }
    let real = candidate
        .canonicalize()
        .map_err(|e| format!("Không đọc được project: {e}"))?;
    Ok(Some(real))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Thư mục tạm duy nhất, dọn khi drop
    struct TempDir(PathBuf);
    impl TempDir {
        fn new(tag: &str) -> Self {
            let p = std::env::temp_dir().join(format!(
                "muop-trash-test-{tag}-{}-{}",
                std::process::id(),
                uuid_like()
            ));
            fs::create_dir_all(&p).unwrap();
            TempDir(p)
        }
        fn path(&self) -> &Path {
            &self.0
        }
    }
    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    fn uuid_like() -> u128 {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    }

    #[test]
    fn rejects_unsafe_ids_and_names() {
        assert!(is_safe_conversation_id("0eef652c-8452_ab"));
        assert!(!is_safe_conversation_id(""));
        assert!(!is_safe_conversation_id("../etc"));
        assert!(!is_safe_conversation_id("a/b"));
        assert!(!is_safe_conversation_id("a b"));
        assert!(is_safe_project_name("muop-agent"));
        assert!(!is_safe_project_name(".."));
        assert!(!is_safe_project_name("a/b"));
        assert!(!is_safe_project_name("a\\b"));
        assert!(!is_safe_project_name(""));
    }

    #[test]
    fn purges_only_this_conversation_files() {
        let t = TempDir::new("purge");
        let brain = t.path().join("brain");
        let conv = t.path().join("conversations");
        let claude = t.path().join("projects");
        fs::create_dir_all(brain.join("cid-1/.system_generated")).unwrap();
        fs::create_dir_all(brain.join("cid-2")).unwrap();
        fs::create_dir_all(&conv).unwrap();
        fs::write(conv.join("cid-1.db"), b"x").unwrap();
        fs::write(conv.join("cid-2.db"), b"x").unwrap();
        let proj = claude.join("-home-x-proj");
        fs::create_dir_all(proj.join("cid-1/subagents")).unwrap();
        fs::write(proj.join("cid-1.jsonl"), b"{}").unwrap();
        fs::write(proj.join("cid-2.jsonl"), b"{}").unwrap();

        let n = purge_conversation_in("cid-1", &brain, &conv, &claude, t.path()).unwrap();
        assert_eq!(n, 4); // brain dir, cid-1.db, cid-1.jsonl, cid-1 subagent dir
        assert!(!brain.join("cid-1").exists());
        assert!(!conv.join("cid-1.db").exists());
        assert!(!proj.join("cid-1.jsonl").exists());
        assert!(!proj.join("cid-1").exists());
        // Conversation khác không bị đụng
        assert!(brain.join("cid-2").exists());
        assert!(conv.join("cid-2.db").exists());
        assert!(proj.join("cid-2.jsonl").exists());
    }

    #[test]
    fn purges_sandbox_agy_root_including_annotations_and_presence() {
        // Gốc agy của tài khoản sandbox: mô phỏng `<home>/.gemini/antigravity`
        let t = TempDir::new("sandbox-root");
        let root = t.path().join("antigravity");
        fs::create_dir_all(root.join("brain/cid-1/.system_generated")).unwrap();
        fs::create_dir_all(root.join("brain/cid-2")).unwrap();
        fs::create_dir_all(root.join("conversations")).unwrap();
        fs::create_dir_all(root.join("annotations")).unwrap();
        fs::create_dir_all(root.join("presence")).unwrap();
        for ext in ["db", "db-wal", "db-shm"] {
            fs::write(root.join(format!("conversations/cid-1.{ext}")), b"x").unwrap();
        }
        fs::write(root.join("conversations/cid-2.db"), b"x").unwrap();
        fs::write(root.join("annotations/cid-1.pbtxt"), b"x").unwrap();
        fs::write(root.join("annotations/cid-2.pbtxt"), b"x").unwrap();
        fs::write(root.join("presence/cid-1.lock"), b"").unwrap();

        // brain + 3 file db + annotation + presence
        assert_eq!(purge_agy_root(&root, "cid-1").unwrap(), 6);
        assert!(!root.join("brain/cid-1").exists());
        assert!(!root.join("conversations/cid-1.db").exists());
        assert!(!root.join("annotations/cid-1.pbtxt").exists());
        assert!(!root.join("presence/cid-1.lock").exists());
        // Conversation khác và lần xóa lặp lại đều an toàn
        assert!(root.join("brain/cid-2").exists());
        assert!(root.join("annotations/cid-2.pbtxt").exists());
        assert_eq!(purge_agy_root(&root, "cid-1").unwrap(), 0);
        // Gốc không tồn tại (tài khoản bị xóa khỏi đĩa) không phải lỗi
        assert_eq!(
            purge_agy_root(&t.path().join("khong-co"), "cid-1").unwrap(),
            0
        );
        assert!(purge_agy_root(&root, "../etc").is_err());
    }

    #[test]
    fn purges_codex_rollouts_from_sessions_and_archive() {
        let t = TempDir::new("codex");
        let cid = "01900000-0000-7000-8000-000000000001";
        let name = format!("rollout-2026-12-23T12-00-00-{cid}.jsonl");
        let active = t.path().join("sessions/2026/12/23").join(&name);
        let duplicate = t.path().join("sessions/2026/12/22").join(&name);
        let archived = t.path().join("archived_sessions").join(&name);
        for path in [&active, &duplicate, &archived] {
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, b"{}").unwrap();
        }
        let unrelated = active.with_file_name(
            "rollout-2026-12-23T12-00-00-01900000-0000-7000-8000-000000000002.jsonl",
        );
        fs::write(&unrelated, b"{}").unwrap();

        let other = t.path().join("other");
        let n = purge_conversation_in(cid, &other, &other, &other, t.path()).unwrap();
        assert_eq!(n, 3);
        assert!(!active.exists());
        assert!(!duplicate.exists());
        assert!(!archived.exists());
        assert!(unrelated.exists());
        assert_eq!(
            purge_conversation_in(cid, &other, &other, &other, t.path()).unwrap(),
            0
        );
    }

    #[cfg(unix)]
    #[test]
    fn refuses_codex_rollout_in_symlinked_directory() {
        let t = TempDir::new("codex-symlink");
        let cid = "01900000-0000-7000-8000-000000000001";
        let sessions = t.path().join("sessions");
        let outside = t.path().join("outside");
        fs::create_dir_all(&sessions).unwrap();
        fs::create_dir_all(&outside).unwrap();
        let target = outside.join(format!("rollout-2026-12-23T12-00-00-{cid}.jsonl"));
        fs::write(&target, b"keep").unwrap();
        std::os::unix::fs::symlink(&outside, sessions.join("2026")).unwrap();

        let other = t.path().join("other");
        assert!(purge_conversation_in(cid, &other, &other, &other, t.path()).is_err());
        assert!(target.exists());
    }

    #[test]
    fn purge_refuses_unsafe_id_without_touching_disk() {
        let t = TempDir::new("unsafe");
        let brain = t.path().join("brain");
        fs::create_dir_all(&brain).unwrap();
        fs::write(t.path().join("keep.txt"), b"x").unwrap();
        let r = purge_conversation_in("../", &brain, t.path(), t.path(), t.path());
        assert!(r.is_err());
        assert!(t.path().join("keep.txt").exists());
    }

    #[cfg(unix)]
    #[test]
    fn symlink_is_refused_not_followed() {
        let t = TempDir::new("symlink");
        let target = t.path().join("precious");
        fs::create_dir_all(&target).unwrap();
        fs::write(target.join("data.txt"), b"keep").unwrap();
        let brain = t.path().join("brain");
        fs::create_dir_all(&brain).unwrap();
        std::os::unix::fs::symlink(&target, brain.join("cid-9")).unwrap();
        let r = purge_conversation_in("cid-9", &brain, t.path(), t.path(), t.path());
        assert!(r.is_err());
        assert!(
            target.join("data.txt").exists(),
            "đích của symlink không được xóa"
        );
    }

    #[test]
    fn project_guard_accepts_dirs_and_refuses_symlinks_and_bad_names() {
        let t = TempDir::new("project");
        let root = t.path().join("root");
        fs::create_dir_all(root.join("demo")).unwrap();
        let ok = project_dir_for_purge(&root, "demo").unwrap();
        assert_eq!(ok, Some(root.join("demo").canonicalize().unwrap()));
        assert_eq!(project_dir_for_purge(&root, "missing").unwrap(), None);
        assert!(project_dir_for_purge(&root, "..").is_err());

        #[cfg(unix)]
        {
            let outside = t.path().join("outside");
            fs::create_dir_all(&outside).unwrap();
            std::os::unix::fs::symlink(&outside, root.join("linked")).unwrap();
            assert!(project_dir_for_purge(&root, "linked").is_err());
        }
    }

    #[test]
    fn remove_path_deletes_file_and_dir() {
        let t = TempDir::new("remove");
        let f = t.path().join("a.txt");
        fs::write(&f, b"x").unwrap();
        remove_path(&f).unwrap();
        assert!(!f.exists());
        let d = t.path().join("dir");
        fs::create_dir_all(d.join("sub")).unwrap();
        fs::write(d.join("sub/x"), b"x").unwrap();
        remove_path(&d).unwrap();
        assert!(!d.exists());
    }

    #[test]
    fn purges_claude_sandbox_root_only_and_preserves_main_and_other_sandbox() {
        let t = TempDir::new("claude-sandbox");
        let cid = "01900000-0000-7000-8000-0000000000aa";
        let main_projects = t.path().join("main/.claude/projects");
        let sb_a_projects = t.path().join("sb-a/.claude/projects");
        let sb_b_projects = t.path().join("sb-b/.claude/projects");

        let seed = |projects: &Path| {
            let claude_dir = projects.parent().unwrap();
            let p1 = projects.join("-work-alpha");
            let p2 = projects.join("-work-beta");
            fs::create_dir_all(p1.join(cid).join("subagents")).unwrap();
            fs::create_dir_all(p1.join(cid).join("tool-results")).unwrap();
            fs::create_dir_all(&p2).unwrap();
            fs::write(p1.join(format!("{cid}.jsonl")), b"{}").unwrap();
            fs::write(p1.join(cid).join("subagents/agent-1.jsonl"), b"{}").unwrap();
            fs::write(p1.join(cid).join("tool-results/call-1.txt"), b"out").unwrap();
            fs::write(p2.join(format!("{cid}.jsonl")), b"{}").unwrap();
            // Conversation khác có tiền tố gần giống không được đụng
            fs::write(p1.join(format!("{cid}2.jsonl")), b"keep").unwrap();
            fs::create_dir_all(claude_dir.join("todos")).unwrap();
            fs::write(claude_dir.join(format!("todos/{cid}.json")), b"[]").unwrap();
            fs::write(
                claude_dir.join(format!("todos/{cid}-agent-sub1.json")),
                b"[]",
            )
            .unwrap();
            fs::write(claude_dir.join(format!("todos/{cid}2.json")), b"keep").unwrap();
            fs::write(claude_dir.join(format!("todos/{cid}-extra.json")), b"keep").unwrap();
            fs::create_dir_all(claude_dir.join("tool-results").join(cid)).unwrap();
            fs::write(claude_dir.join(format!("tool-results/{cid}/res.txt")), b"r").unwrap();
            fs::create_dir_all(claude_dir.join("tool-results").join(format!("{cid}2"))).unwrap();
        };
        seed(&main_projects);
        seed(&sb_a_projects);
        seed(&sb_b_projects);

        let roots = vec![
            CliRoot::main(main_projects.clone()),
            CliRoot::sandbox("sb-aaaaaaaaaaaa", sb_a_projects.clone()),
            CliRoot::sandbox("sb-bbbbbbbbbbbb", sb_b_projects.clone()),
        ];

        // 2 file jsonl + 1 thư mục session (gồm subagents + tool-results) + 2 file todos + 1 thư mục tool-results
        let removed = purge_claude_roots_for_account(&roots, Some("sb-aaaaaaaaaaaa"), cid).unwrap();
        assert_eq!(removed, 6);

        // sb-a đã xóa đúng dữ liệu của cid
        let sb_a_claude = sb_a_projects.parent().unwrap();
        assert!(!sb_a_projects
            .join("-work-alpha")
            .join(format!("{cid}.jsonl"))
            .exists());
        assert!(!sb_a_projects.join("-work-alpha").join(cid).exists());
        assert!(!sb_a_projects
            .join("-work-beta")
            .join(format!("{cid}.jsonl"))
            .exists());
        assert!(!sb_a_claude.join(format!("todos/{cid}.json")).exists());
        assert!(!sb_a_claude
            .join(format!("todos/{cid}-agent-sub1.json"))
            .exists());
        assert!(!sb_a_claude.join("tool-results").join(cid).exists());

        // Conversation khác tiền tố giống trong sb-a giữ nguyên
        assert!(sb_a_projects
            .join("-work-alpha")
            .join(format!("{cid}2.jsonl"))
            .exists());
        assert!(sb_a_claude.join(format!("todos/{cid}2.json")).exists());
        assert!(sb_a_claude.join(format!("todos/{cid}-extra.json")).exists());
        assert!(sb_a_claude
            .join("tool-results")
            .join(format!("{cid}2"))
            .exists());

        // Main và sb-b trùng id còn nguyên vẹn 100%
        for keep_projects in [&main_projects, &sb_b_projects] {
            let keep_claude = keep_projects.parent().unwrap();
            assert!(keep_projects
                .join("-work-alpha")
                .join(format!("{cid}.jsonl"))
                .exists());
            assert!(keep_projects
                .join("-work-alpha")
                .join(cid)
                .join("subagents/agent-1.jsonl")
                .exists());
            assert!(keep_projects
                .join("-work-alpha")
                .join(cid)
                .join("tool-results/call-1.txt")
                .exists());
            assert!(keep_claude.join(format!("todos/{cid}.json")).exists());
            assert!(keep_claude.join("tool-results").join(cid).exists());
        }

        // Xóa lặp lại an toàn và gốc không tồn tại không lỗi
        assert_eq!(
            purge_claude_roots_for_account(&roots, Some("sb-aaaaaaaaaaaa"), cid).unwrap(),
            0
        );
        assert_eq!(
            purge_claude_root(&t.path().join("missing/projects"), cid).unwrap(),
            0
        );
    }

    #[cfg(unix)]
    #[test]
    fn claude_purge_refuses_symlinked_project_or_todos_without_partial_delete() {
        let t = TempDir::new("claude-symlink");
        let cid = "cid-sym";
        let projects = t.path().join("home/.claude/projects");
        let claude_dir = projects.parent().unwrap();
        let outside = t.path().join("outside");
        fs::create_dir_all(projects.join("-real")).unwrap();
        fs::write(projects.join(format!("-real/{cid}.jsonl")), b"keep").unwrap();
        fs::create_dir_all(&outside).unwrap();
        fs::write(outside.join(format!("{cid}.json")), b"precious").unwrap();
        std::os::unix::fs::symlink(&outside, claude_dir.join("todos")).unwrap();

        assert!(purge_claude_root(&projects, cid).is_err());
        assert!(outside.join(format!("{cid}.json")).exists());
        assert!(
            projects.join(format!("-real/{cid}.jsonl")).exists(),
            "lỗi symlink không được xóa dở file hợp lệ trước đó"
        );
    }

    #[test]
    fn purges_codex_sandbox_root_only_and_preserves_main_and_other_sandbox() {
        let t = TempDir::new("codex-sandbox");
        let cid = "01900000-0000-7000-8000-0000000000bb";
        let name = format!("rollout-2026-12-28T10-00-00-{cid}.jsonl");
        let main_home = t.path().join("main/.codex");
        let sb_a_home = t.path().join("sb-a/.codex");
        let sb_b_home = t.path().join("sb-b/.codex");

        for home in [&main_home, &sb_a_home, &sb_b_home] {
            let active = home.join("sessions/2026/12/28").join(&name);
            let archived = home.join("archived_sessions").join(&name);
            for p in [&active, &archived] {
                fs::create_dir_all(p.parent().unwrap()).unwrap();
                fs::write(p, b"{}").unwrap();
            }
            let other = active.with_file_name(
                "rollout-2026-12-28T10-00-00-01900000-0000-7000-8000-0000000000cc.jsonl",
            );
            fs::write(other, b"{}").unwrap();
        }

        let roots = vec![
            CliRoot::main(main_home.clone()),
            CliRoot::sandbox("sb-aaaaaaaaaaaa", sb_a_home.clone()),
            CliRoot::sandbox("sb-bbbbbbbbbbbb", sb_b_home.clone()),
        ];

        assert_eq!(
            purge_codex_roots_for_account(&roots, Some("sb-aaaaaaaaaaaa"), cid).unwrap(),
            2
        );
        assert!(!sb_a_home.join("sessions/2026/12/28").join(&name).exists());
        assert!(!sb_a_home.join("archived_sessions").join(&name).exists());
        assert!(sb_a_home
            .join("sessions/2026/12/28/rollout-2026-12-28T10-00-00-01900000-0000-7000-8000-0000000000cc.jsonl")
            .exists());
        for keep_home in [&main_home, &sb_b_home] {
            assert!(keep_home.join("sessions/2026/12/28").join(&name).exists());
            assert!(keep_home.join("archived_sessions").join(&name).exists());
        }
    }

    #[test]
    fn remove_transcript_index_isolates_sandbox_key_from_main_and_other_sandbox() {
        let t = TempDir::new("index-isolate");
        let db = t.path().join("idx.db");
        let conn = rusqlite::Connection::open(&db).unwrap();
        conn.execute_batch(
            "CREATE TABLE transcript_meta (kind TEXT NOT NULL, conversation_id TEXT NOT NULL, fingerprint TEXT, meta_json TEXT, updated_at TEXT, PRIMARY KEY (kind, conversation_id));
             CREATE TABLE transcript_state (kind TEXT NOT NULL, conversation_id TEXT NOT NULL, state_json TEXT, PRIMARY KEY (kind, conversation_id));
             CREATE TABLE claude_transcript_lines (conversation_id TEXT NOT NULL, step_index INTEGER NOT NULL, PRIMARY KEY (conversation_id, step_index));
             CREATE TABLE codex_transcript_lines (conversation_id TEXT NOT NULL, step_index INTEGER NOT NULL, PRIMARY KEY (conversation_id, step_index));",
        )
        .unwrap();

        let cid = "01900000-0000-7000-8000-0000000000dd";
        let main_key = cli_index_key(None, cid);
        let sb_a_key = cli_index_key(Some("sb-aaaaaaaaaaaa"), cid);
        let sb_b_key = cli_index_key(Some("sb-bbbbbbbbbbbb"), cid);

        for kind in ["claude", "codex"] {
            let table = if kind == "claude" {
                "claude_transcript_lines"
            } else {
                "codex_transcript_lines"
            };
            for key in [&main_key, &sb_a_key, &sb_b_key] {
                conn.execute(
                    "INSERT INTO transcript_meta VALUES (?1, ?2, 'fp', '{}', 'now')",
                    rusqlite::params![kind, key],
                )
                .unwrap();
                conn.execute(
                    "INSERT INTO transcript_state VALUES (?1, ?2, '{}')",
                    rusqlite::params![kind, key],
                )
                .unwrap();
                conn.execute(
                    &format!("INSERT INTO {table} VALUES (?1, 0)"),
                    rusqlite::params![key],
                )
                .unwrap();
            }
        }
        drop(conn);

        assert_eq!(
            remove_transcript_index_in(&db, "claude", &sb_a_key).unwrap(),
            3
        );
        assert_eq!(
            remove_transcript_index_in(&db, "codex", &sb_a_key).unwrap(),
            3
        );

        let conn = rusqlite::Connection::open(&db).unwrap();
        let count = |sql: &str, params: &[&dyn rusqlite::ToSql]| -> i64 {
            conn.query_row(sql, params, |r| r.get(0)).unwrap()
        };
        for kind in ["claude", "codex"] {
            let table = if kind == "claude" {
                "claude_transcript_lines"
            } else {
                "codex_transcript_lines"
            };
            assert_eq!(
                count(
                    "SELECT COUNT(*) FROM transcript_meta WHERE kind=?1 AND conversation_id=?2",
                    &[&kind, &sb_a_key]
                ),
                0
            );
            assert_eq!(
                count(
                    "SELECT COUNT(*) FROM transcript_state WHERE kind=?1 AND conversation_id=?2",
                    &[&kind, &sb_a_key]
                ),
                0
            );
            assert_eq!(
                count(
                    &format!("SELECT COUNT(*) FROM {table} WHERE conversation_id=?1"),
                    &[&sb_a_key]
                ),
                0
            );
            for keep in [&main_key, &sb_b_key] {
                assert_eq!(
                    count(
                        "SELECT COUNT(*) FROM transcript_meta WHERE kind=?1 AND conversation_id=?2",
                        &[&kind, keep]
                    ),
                    1
                );
                assert_eq!(
                    count(
                        &format!("SELECT COUNT(*) FROM {table} WHERE conversation_id=?1"),
                        &[keep]
                    ),
                    1
                );
            }
        }
        // Loại sai bị từ chối; DB chưa tồn tại trả về 0
        assert!(remove_transcript_index_in(&db, "invalid", &sb_a_key).is_err());
        assert_eq!(
            remove_transcript_index_in(&t.path().join("missing.db"), "codex", &sb_a_key).unwrap(),
            0
        );
    }
}
