//! Thùng rác: xóa vĩnh viễn conversation và project đã ẩn.
//!
//! Đây là thao tác XÓA FILE THẬT (transcript agy/Claude/Codex, thư mục project) và không hoàn tác được.
//! Mọi đường dẫn đều được kiểm tra trước khi xóa: id và tên phải hợp lệ, không được là liên kết mềm.
//! Không còn giới hạn theo thư mục project hay điểm mount: người dùng tự chịu trách nhiệm.

use crate::scanner::codex_rollout;
use std::path::{Path, PathBuf};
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
}
