use super::*;
use crate::scanner::CliRoot;

/// Kết quả so sánh thay đổi file session Claude Code giữa hai lần quét
#[derive(Debug, Default)]
pub struct ClaudeChanges {
    pub changed_ids: Vec<String>,
    pub removed: bool,
    /// Id các session đã bị xoá khỏi đĩa
    pub removed_ids: Vec<String>,
    pub added: bool,
}

fn plain_id(key: &str) -> &str {
    key.split_once("::").map(|(_, id)| id).unwrap_or(key)
}

/// Danh sách `(session_id, (mtime_ms, size))` của mọi session Claude dưới gốc `root` (cho watcher).
/// Gốc không tồn tại trả về rỗng, không lỗi.
#[allow(dead_code)] // điểm móc TODO(CL3) trong scanner/watch.rs
pub fn list_session_fingerprints_in_root(root: &Path) -> Vec<(String, (u64, u64))> {
    if !root.is_dir() {
        return Vec::new();
    }
    list_session_files_in_root(root)
        .into_iter()
        .filter_map(|(path, fp)| {
            let id = path.file_stem()?.to_str()?.to_string();
            Some((id, fp))
        })
        .collect()
}

/// So sánh fingerprint hiện tại của tài khoản chính Main với lần trước (lưu trong `fingerprints`).
pub fn detect_changes(fingerprints: &mut HashMap<String, (u64, u64)>) -> ClaudeChanges {
    let main = CliRoot::main(projects_dir());
    detect_changes_in_roots(&[main], fingerprints)
}

/// So sánh fingerprint trên toàn bộ danh sách gốc Claude đang theo dõi từ `scanner::watch`.
#[allow(dead_code)]
pub fn detect_changes_all_roots(fingerprints: &mut HashMap<String, (u64, u64)>) -> ClaudeChanges {
    let roots = crate::scanner::watch::current_cli_roots().claude;
    detect_changes_in_roots(&roots, fingerprints)
}

/// So sánh fingerprint trên danh sách gốc `roots` với khóa tách theo từng gốc (`CliRoot::index_key`).
/// Hai gốc trùng `session_id` không ghi đè fingerprint nhau; chỉ báo `removed_ids` khi không còn
/// gốc nào giữ cùng `session_id`.
pub fn detect_changes_in_roots(
    roots: &[CliRoot],
    fingerprints: &mut HashMap<String, (u64, u64)>,
) -> ClaudeChanges {
    let mut changes = ClaudeChanges::default();
    let mut seen_keys: HashSet<String> = HashSet::new();
    let mut changed_ids: HashSet<String> = HashSet::new();

    for root in roots {
        if !root.root.is_dir() {
            continue;
        }
        for (id, fp) in list_session_fingerprints_in_root(&root.root) {
            let key = root.index_key(&id);
            seen_keys.insert(key.clone());
            match fingerprints.get(&key) {
                Some(prev) if *prev == fp => {}
                Some(_) => {
                    changed_ids.insert(id);
                }
                None => {
                    changes.added = true;
                    changed_ids.insert(id);
                }
            }
            fingerprints.insert(key, fp);
        }
    }

    let removed_keys: Vec<String> = fingerprints
        .keys()
        .filter(|k| !seen_keys.contains(*k))
        .cloned()
        .collect();
    if !removed_keys.is_empty() {
        fingerprints.retain(|k, _| seen_keys.contains(k));
        let still_present: HashSet<&str> = seen_keys.iter().map(|k| plain_id(k)).collect();
        let mut removed_ids: Vec<String> = removed_keys
            .iter()
            .map(|k| plain_id(k))
            .filter(|id| !still_present.contains(id))
            .map(str::to_string)
            .collect();
        removed_ids.sort();
        removed_ids.dedup();
        if !removed_ids.is_empty() {
            changes.removed = true;
            changes.removed_ids = removed_ids;
        }
    }

    let mut sorted_changed: Vec<String> = changed_ids.into_iter().collect();
    sorted_changed.sort();
    changes.changed_ids = sorted_changed;
    changes
}

#[cfg(test)]
mod watch_multi_root_tests {
    use super::*;

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "muop-claude-watch-{tag}-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn multi_root_watch_isolates_same_id_and_skips_missing_root() {
        let base = temp_dir("roots");
        let main_root = base.join("main/.claude/projects");
        let sb_root = base.join("sb/.claude/projects");
        let missing_root = base.join("missing/.claude/projects");

        let main_file = main_root.join("p").join("same-id.jsonl");
        let sb_file = sb_root.join("p").join("same-id.jsonl");
        fs::create_dir_all(main_file.parent().unwrap()).unwrap();
        fs::create_dir_all(sb_file.parent().unwrap()).unwrap();
        fs::write(&main_file, "{}\n").unwrap();
        fs::write(&sb_file, "{}\n").unwrap();

        let roots = vec![
            CliRoot::main(main_root.clone()),
            CliRoot::sandbox("sb-aabbccddeeff", sb_root.clone()),
            CliRoot::sandbox("sb-000000000000", missing_root),
        ];

        let mut fps = HashMap::new();
        let c1 = detect_changes_in_roots(&roots, &mut fps);
        assert!(c1.added);
        assert_eq!(c1.changed_ids, vec!["same-id".to_string()]);
        assert!(fps.contains_key("same-id"));
        assert!(fps.contains_key("sb-aabbccddeeff::same-id"));

        // Không đổi -> không báo thay đổi
        let c2 = detect_changes_in_roots(&roots, &mut fps);
        assert!(!c2.added);
        assert!(!c2.removed);
        assert!(c2.changed_ids.is_empty());

        // Sửa riêng bản sandbox -> báo changed_ids và giữ fingerprint Main nguyên vẹn
        let main_fp_before = fps["same-id"];
        fs::write(&sb_file, "{\"extra\":1}\n").unwrap();
        let c3 = detect_changes_in_roots(&roots, &mut fps);
        assert_eq!(c3.changed_ids, vec!["same-id".to_string()]);
        assert_eq!(fps["same-id"], main_fp_before);

        // Xóa bản sandbox khi Main vẫn còn -> không báo removed_ids
        fs::remove_file(&sb_file).unwrap();
        let c4 = detect_changes_in_roots(&roots, &mut fps);
        assert!(!c4.removed);
        assert!(c4.removed_ids.is_empty());
        assert!(!fps.contains_key("sb-aabbccddeeff::same-id"));
        assert!(fps.contains_key("same-id"));

        // Xóa nốt bản Main -> báo removed_ids
        fs::remove_file(&main_file).unwrap();
        let c5 = detect_changes_in_roots(&roots, &mut fps);
        assert!(c5.removed);
        assert_eq!(c5.removed_ids, vec!["same-id".to_string()]);

        let _ = fs::remove_dir_all(&base);
    }
}
