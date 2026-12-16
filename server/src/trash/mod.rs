//! Thùng rác: xóa vĩnh viễn conversation và project đã ẩn.
//!
//! Đây là thao tác XÓA FILE THẬT (transcript agy/Claude, thư mục project) và không hoàn tác được.
//! Mọi đường dẫn đều được kiểm tra trước khi xóa: id và tên phải hợp lệ, không được là liên kết mềm,
//! thư mục project phải nằm trong thư mục project đã chọn và không phải điểm mount.

use std::fs;
use std::path::{Path, PathBuf};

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
) -> Result<usize, String> {
    if !is_safe_conversation_id(cid) {
        return Err("Conversation id không hợp lệ".to_string());
    }
    let paths = conversation_paths_in(cid, brain, conversations, claude_projects);
    for p in &paths {
        remove_path(p)?;
    }
    Ok(paths.len())
}

/// Thư mục project được phép xóa. `Ok(None)` khi thư mục không còn trên đĩa (không có gì để xóa).
/// Trả về đường dẫn đã canonical để xóa đúng đích đã kiểm tra.
pub fn project_dir_for_purge(
    root: &Path,
    name: &str,
    is_mount: bool,
) -> Result<Option<PathBuf>, String> {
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
    if is_mount {
        return Err("Project đang mount từ máy khác, hãy gỡ mount trước khi xóa".to_string());
    }
    let root_real = root
        .canonicalize()
        .map_err(|e| format!("Không đọc được thư mục project: {e}"))?;
    let real = candidate
        .canonicalize()
        .map_err(|e| format!("Không đọc được project: {e}"))?;
    if real == root_real || !real.starts_with(&root_real) {
        return Err("Project nằm ngoài thư mục project đã chọn, không xóa".to_string());
    }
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

        let n = purge_conversation_in("cid-1", &brain, &conv, &claude).unwrap();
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
    fn purge_refuses_unsafe_id_without_touching_disk() {
        let t = TempDir::new("unsafe");
        let brain = t.path().join("brain");
        fs::create_dir_all(&brain).unwrap();
        fs::write(t.path().join("keep.txt"), b"x").unwrap();
        let r = purge_conversation_in("../", &brain, t.path(), t.path());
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
        let r = purge_conversation_in("cid-9", &brain, t.path(), t.path());
        assert!(r.is_err());
        assert!(
            target.join("data.txt").exists(),
            "đích của symlink không được xóa"
        );
    }

    #[test]
    fn project_guard_accepts_inside_root_and_refuses_root_outside_and_mount() {
        let t = TempDir::new("project");
        let root = t.path().join("root");
        fs::create_dir_all(root.join("demo")).unwrap();
        let ok = project_dir_for_purge(&root, "demo", false).unwrap();
        assert_eq!(ok, Some(root.join("demo").canonicalize().unwrap()));
        assert_eq!(
            project_dir_for_purge(&root, "missing", false).unwrap(),
            None
        );
        assert!(project_dir_for_purge(&root, "..", false).is_err());
        assert!(project_dir_for_purge(&root, "demo", true).is_err());

        #[cfg(unix)]
        {
            let outside = t.path().join("outside");
            fs::create_dir_all(&outside).unwrap();
            std::os::unix::fs::symlink(&outside, root.join("linked")).unwrap();
            assert!(project_dir_for_purge(&root, "linked", false).is_err());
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
