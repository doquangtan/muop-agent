use super::*;

/// Mốc thời gian sửa file tính bằng mili giây (0 nếu không đọc được)
fn mtime_ms(meta: &fs::Metadata) -> u64 {
    meta.modified()
        .unwrap_or(SystemTime::UNIX_EPOCH)
        .duration_since(SystemTime::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// Id conversation thật từ khóa theo dõi (`<account>::<id>` của sandbox, hoặc `<id>` của Main)
fn plain_id(key: &str) -> &str {
    key.split_once("::").map(|(_, id)| id).unwrap_or(key)
}

/// Thư mục conversation trong `brain/` của một gốc: bỏ `tempmediaStorage` và thư mục ẩn.
/// Gốc thiếu thư mục `brain/` (sandbox mới tạo hoặc đã bị xóa) cho kết quả rỗng, không lỗi.
fn brain_entries(root: &AgyRoot) -> Vec<(String, PathBuf)> {
    let Ok(rd) = fs::read_dir(root.brain_dir()) else {
        return Vec::new();
    };
    rd.flatten()
        .filter(|e| e.path().is_dir())
        .filter_map(|e| {
            let id = e.file_name().to_str()?.to_string();
            (id != "tempmediaStorage" && !id.starts_with('.')).then(|| (id, e.path()))
        })
        .collect()
}

/// Danh sách gốc Claude Code và Codex đang được watcher theo dõi động.
/// Được nạp lười ở lần gọi đầu và làm mới ngay khi gọi [`refresh_roots`].
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct WatchedCliRoots {
    pub claude: Vec<CliRoot>,
    pub codex: Vec<CliRoot>,
}

impl WatchedCliRoots {
    pub fn from_store() -> Self {
        Self {
            claude: cli_roots(crate::cli_sandbox::CliKind::Claude),
            codex: cli_roots(crate::cli_sandbox::CliKind::Codex),
        }
    }
}

static WATCHED_CLI_ROOTS: OnceLock<Mutex<Option<WatchedCliRoots>>> = OnceLock::new();

fn watched_cli_roots_slot() -> &'static Mutex<Option<WatchedCliRoots>> {
    WATCHED_CLI_ROOTS.get_or_init(|| Mutex::new(None))
}

/// Làm mới danh sách gốc theo dõi động từ store (gọi khi thêm/xóa tài khoản CLI sandbox).
pub fn refresh_roots() -> WatchedCliRoots {
    refresh_roots_from(WatchedCliRoots::from_store)
}

pub(crate) fn refresh_roots_from(load: impl FnOnce() -> WatchedCliRoots) -> WatchedCliRoots {
    let fresh = load();
    if let Ok(mut guard) = watched_cli_roots_slot().lock() {
        *guard = Some(fresh.clone());
    }
    fresh
}

/// Lấy bản chụp danh sách gốc Claude Code và Codex đang được theo dõi.
/// Tự nạp từ store nếu chưa từng gọi [`refresh_roots`].
pub fn current_cli_roots() -> WatchedCliRoots {
    if let Ok(guard) = watched_cli_roots_slot().lock() {
        if let Some(existing) = guard.as_ref() {
            return existing.clone();
        }
    }
    refresh_roots()
}

/// Kết quả phát hiện thay đổi trên một tập gốc Claude/Codex.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct CliRootChanges {
    pub changed_ids: Vec<String>,
    pub removed_ids: Vec<String>,
    pub added: bool,
}

/// Theo dõi danh sách gốc `roots` của Claude/Codex bằng khóa `<account>::<id>` (Main giữ nguyên `<id>`).
/// - Gốc không tồn tại trên đĩa được bỏ qua êm.
/// - Hai gốc trùng `id` có hai khóa riêng biệt nên không đè fingerprint nhau.
/// - Khi gỡ một gốc khỏi `roots`, các khóa của gốc đó bị xóa và chỉ báo `removed_ids` nếu
///   không còn gốc nào khác giữ cùng `id`.
pub(crate) fn detect_cli_changes_in_roots<F>(
    roots: &[CliRoot],
    fingerprints: &mut HashMap<String, (u64, u64)>,
    mut list_root: F,
) -> CliRootChanges
where
    F: FnMut(&CliRoot) -> Vec<(String, (u64, u64))>,
{
    let mut changes = CliRootChanges::default();
    let mut seen_keys: HashSet<String> = HashSet::new();
    let mut changed_ids: HashSet<String> = HashSet::new();

    for root in roots {
        if !root.root.is_dir() {
            continue;
        }
        for (id, fp) in list_root(root) {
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

    let mut sorted_changed: Vec<String> = changed_ids.into_iter().collect();
    sorted_changed.sort();
    changes.changed_ids = sorted_changed;
    changes.removed_ids = removed_ids;
    changes
}

/// Bộ theo dõi dấu vết thay đổi từng session độc lập để phát event nhỏ gọn (Granular Events)
#[derive(Debug, Clone, Default)]
pub struct SessionChangeTracker {
    /// Khóa = `AgyRoot::index_key(id)`: Main giữ nguyên `id`, sandbox là `<account>::<id>`
    /// (hai gốc trùng `id` không đè nhau). Giá trị = (mtime_ms, file_size).
    pub transcript_fingerprints: HashMap<String, (u64, u64)>,
    pub sqlite_mtime: u64,
    /// mtime DB tóm tắt của từng gốc sandbox, theo mã tài khoản
    pub sandbox_sqlite_mtimes: HashMap<String, u64>,
    /// Fingerprint (mtime, size) của các file session Claude Code CLI (Main)
    pub claude_fingerprints: HashMap<String, (u64, u64)>,
    /// Fingerprint (mtime, size) của các file session Claude Code CLI sandbox (`<account>::<id>`)
    pub claude_sandbox_fingerprints: HashMap<String, (u64, u64)>,
    /// Fingerprint (mtime, size) của các rollout Codex (Main), theo session id
    pub codex_fingerprints: HashMap<String, (u64, u64)>,
    /// Fingerprint (mtime, size) của các rollout Codex sandbox (`<account>::<id>`)
    pub codex_sandbox_fingerprints: HashMap<String, (u64, u64)>,
}

pub fn init_session_change_tracker() -> SessionChangeTracker {
    init_tracker_in_roots(&all_agy_roots())
}

fn init_tracker_in_roots(roots: &[AgyRoot]) -> SessionChangeTracker {
    let mut tracker = SessionChangeTracker::default();
    for root in roots {
        for (id, path) in brain_entries(&root) {
            if let Ok(meta) = fs::metadata(path.join(".system_generated/logs/transcript.jsonl")) {
                tracker
                    .transcript_fingerprints
                    .insert(root.index_key(&id), (mtime_ms(&meta), meta.len()));
            }
        }
        if let Ok(meta) = fs::metadata(root.summary_db_path()) {
            if root.is_main() {
                tracker.sqlite_mtime = mtime_ms(&meta);
            } else {
                tracker
                    .sandbox_sqlite_mtimes
                    .insert(root.account_id.clone(), mtime_ms(&meta));
            }
        }
    }
    tracker
}

/// Kết quả phát hiện thay đổi của watcher: mỗi loại thay đổi map vào một event riêng
#[derive(Debug, Clone, Default)]
pub struct DetectedChanges {
    /// Các conversation top-level có thay đổi -> `session:update` cho từng conversation
    pub changed_sessions: Vec<String>,
    /// Id các conversation bị xoá khỏi đĩa
    pub removed_ids: Vec<String>,
    /// Metadata project thay đổi -> `projects:update`
    pub projects_changed: bool,
}

/// Xoá cache quota agy (TTL 10 giây) để lần đọc kế tiếp lấy snapshot DB mới nhất.
/// Quota Claude và Codex không có cache đọc: ghi DB do `scanner::quota_refresh` đảm nhiệm.
pub fn invalidate_quota_cache() {
    if let Some(cache) = QUOTA_CACHE.get() {
        if let Ok(mut guard) = cache.lock() {
            guard.at = Instant::now() - Duration::from_secs(3600);
        }
    }
}

/// Phát hiện danh sách các conversation có thay đổi thực tế (chỉ scan và gửi event mỗi conversation đó).
/// Theo dõi cả gốc Main lẫn mọi gốc sandbox: danh sách gốc được đọc lại mỗi lần nên gốc mới tạo/bị xóa
/// được nhận ngay không cần restart; gốc thiếu thư mục bị bỏ qua êm.
pub fn detect_changed_sessions(tracker: &mut SessionChangeTracker) -> DetectedChanges {
    let roots = all_agy_roots();
    // Máy chỉ dùng Claude/Codex có thể chưa có brain/ của agy.
    let mut changes = detect_agy_changes_in_roots(tracker, &roots).unwrap_or_default();
    let mut changed_top_ids: HashSet<String> = changes.changed_sessions.drain(..).collect();

    // Thư mục projects/ có thể chỉ xuất hiện sau lượt đầu, sau lần thêm tài khoản.
    let cli_watched = refresh_roots();

    // 1c. Session của Claude Code CLI (Main + mọi gốc sandbox đang theo dõi động)
    let claude_changes = crate::claude::code::detect_changes(&mut tracker.claude_fingerprints);
    changed_top_ids.extend(claude_changes.changed_ids);
    let claude_sb_roots: Vec<CliRoot> = cli_watched
        .claude
        .into_iter()
        .filter(|r| !r.is_main())
        .collect();
    let claude_sb_changes = detect_cli_changes_in_roots(
        &claude_sb_roots,
        &mut tracker.claude_sandbox_fingerprints,
        |root| crate::claude::code::list_session_fingerprints_in_root(&root.root),
    );
    changed_top_ids.extend(claude_sb_changes.changed_ids);
    let claude_still_present: HashSet<&str> = tracker
        .claude_fingerprints
        .keys()
        .chain(tracker.claude_sandbox_fingerprints.keys())
        .map(|k| plain_id(k))
        .collect();
    if claude_changes.removed {
        changes.removed_ids.extend(
            claude_changes
                .removed_ids
                .into_iter()
                .filter(|id| !claude_still_present.contains(id.as_str())),
        );
    }
    changes.removed_ids.extend(
        claude_sb_changes
            .removed_ids
            .into_iter()
            .filter(|id| !claude_still_present.contains(id.as_str())),
    );
    if claude_changes.added || claude_sb_changes.added {
        changes.projects_changed = true;
    }

    // 1d. Rollout của Codex (Main + mọi gốc sandbox đang theo dõi động)
    let codex_changes = codex_rollout::detect_changes(&mut tracker.codex_fingerprints);
    changed_top_ids.extend(codex_changes.changed_ids);
    let codex_sb_roots: Vec<CliRoot> = cli_watched
        .codex
        .into_iter()
        .filter(|r| !r.is_main())
        .collect();
    let codex_sb_changes = detect_cli_changes_in_roots(
        &codex_sb_roots,
        &mut tracker.codex_sandbox_fingerprints,
        |root| codex_rollout::list_rollout_fingerprints_in_root(&root.root),
    );
    changed_top_ids.extend(codex_sb_changes.changed_ids);
    let codex_still_present: HashSet<&str> = tracker
        .codex_fingerprints
        .keys()
        .chain(tracker.codex_sandbox_fingerprints.keys())
        .map(|k| plain_id(k))
        .collect();
    changes.removed_ids.extend(
        codex_changes
            .removed_ids
            .into_iter()
            .filter(|id| !codex_still_present.contains(id.as_str())),
    );
    changes.removed_ids.extend(
        codex_sb_changes
            .removed_ids
            .into_iter()
            .filter(|id| !codex_still_present.contains(id.as_str())),
    );
    if codex_changes.added || codex_sb_changes.added {
        changes.projects_changed = true;
    }

    changes.changed_sessions = changed_top_ids.into_iter().collect();
    changes
}

/// Phần agy của [`detect_changed_sessions`] trên danh sách gốc `roots` (Main + sandbox).
/// `None` khi không gốc nào có `brain/` và cũng không còn gì của sandbox để báo xóa (hành vi cũ:
/// không quét gì cả).
fn detect_agy_changes_in_roots(
    tracker: &mut SessionChangeTracker,
    roots: &[AgyRoot],
) -> Option<DetectedChanges> {
    let mut changed_top_ids: HashSet<String> = HashSet::new();
    let mut projects_changed = false;
    let mut seen_keys: HashSet<String> = HashSet::new();

    let any_brain = roots.iter().any(|r| r.brain_dir().exists());
    let tracking_sandbox = tracker
        .transcript_fingerprints
        .keys()
        .any(|k| k.contains("::"))
        || !tracker.sandbox_sqlite_mtimes.is_empty();
    if !any_brain && !tracking_sandbox {
        return None;
    }
    // Dọn cache RAM của gốc sandbox đã bị xóa
    prune_summary_cache_roots(roots);
    tracker
        .sandbox_sqlite_mtimes
        .retain(|acc, _| roots.iter().any(|r| &r.account_id == acc));

    let delegated = crate::infra::store::delegated_child_roots();

    for root in roots {
        let entries = brain_entries(root);
        if entries.is_empty() && !root.brain_dir().exists() {
            continue;
        }
        // Id thư mục brain hiện có: nếu DB tóm tắt chưa có id nào trong số này (subagent mới) thì phải
        // sao chép lại ngay, nếu không watcher sẽ đẩy subagent như một session top-level.
        let brain_ids: Vec<String> = entries.iter().map(|(id, _)| id.clone()).collect();
        let db_meta_map = load_summary_meta_for_root(root, &brain_ids);

        // Map to quickly find parent ID for subagents
        let mut child_to_parent: HashMap<String, String> = HashMap::new();
        let mut subagent_ids: HashSet<String> = HashSet::new();
        for (id, m) in &db_meta_map {
            if !m.parent_id.is_empty() {
                child_to_parent.insert(id.clone(), m.parent_id.clone());
                subagent_ids.insert(id.clone());
            } else if !m.agent_name.is_empty()
                && m.agent_name != "Coordinator"
                && m.agent_name != "user"
            {
                subagent_ids.insert(id.clone());
            }
        }
        for (child_id, root_id) in &delegated {
            child_to_parent.insert(child_id.clone(), root_id.clone());
            subagent_ids.insert(child_id.clone());
        }

        let mut changed_child_ids: Vec<String> = Vec::new();

        // 1. Quét các directory trong brain
        for (id, path) in &entries {
            let transcript_path = path.join(".system_generated/logs/transcript.jsonl");
            let Ok(meta) = fs::metadata(&transcript_path) else {
                continue;
            };
            let key = root.index_key(id);
            seen_keys.insert(key.clone());
            let mtime = mtime_ms(&meta);
            let size = meta.len();

            let changed = match tracker.transcript_fingerprints.get(&key) {
                Some(&(old_mtime, old_size)) => old_mtime != mtime || old_size != size,
                None => true,
            };
            if !changed {
                continue;
            }
            tracker.transcript_fingerprints.insert(key, (mtime, size));
            // Nếu id là subagent (kể cả agent cháu đa tầng), leo lên tới session gốc để phát session:update
            if subagent_ids.contains(id) {
                changed_child_ids.push(id.clone());
            }
            if child_to_parent.contains_key(id) {
                let mut cur = id.as_str();
                let mut visited = HashSet::new();
                visited.insert(cur);
                for _ in 0..4 {
                    let Some(next) = child_to_parent.get(cur) else {
                        break;
                    };
                    if !visited.insert(next.as_str()) {
                        break;
                    }
                    cur = next.as_str();
                }
                changed_top_ids.insert(cur.to_string());
            } else if !subagent_ids.contains(id) {
                // Nếu là top-level session
                changed_top_ids.insert(id.clone());
            }
        }

        // 2. Kiểm tra SQLite db mtime của gốc này
        if let Ok(meta) = fs::metadata(root.summary_db_path()) {
            let db_mtime = mtime_ms(&meta);
            let slot = if root.is_main() {
                &mut tracker.sqlite_mtime
            } else {
                tracker
                    .sandbox_sqlite_mtimes
                    .entry(root.account_id.clone())
                    .or_insert(0)
            };
            if *slot != db_mtime {
                *slot = db_mtime;
                for (id, m) in &db_meta_map {
                    if m.parent_id.is_empty()
                        && (m.agent_name.is_empty() || m.agent_name == "Coordinator")
                        && !tracker
                            .transcript_fingerprints
                            .contains_key(&root.index_key(id))
                    {
                        changed_top_ids.insert(id.clone());
                    }
                }
                projects_changed = true;
            }
        }

        // Transcript con vừa đổi: parse sẵn để lần mở chi tiết không phải parse (giới hạn mỗi lần quét).
        // `prewarm_child_transcripts` chỉ phục vụ gốc Main; gốc sandbox parse khi mở chi tiết.
        if root.is_main() {
            super::subagents::prewarm_child_transcripts(&changed_child_ids, &db_meta_map);
        }
    }

    // 1b. Phát hiện conversation đã bị xoá khỏi đĩa (kể cả khi cả gốc sandbox bị xóa).
    // Id vẫn còn ở gốc khác thì không báo xóa.
    let removed_keys: Vec<String> = tracker
        .transcript_fingerprints
        .keys()
        .filter(|k| !seen_keys.contains(*k))
        .cloned()
        .collect();
    tracker
        .transcript_fingerprints
        .retain(|k, _| seen_keys.contains(k));
    let still_present: HashSet<&str> = seen_keys.iter().map(|k| plain_id(k)).collect();
    let mut removed_ids: Vec<String> = removed_keys
        .iter()
        .map(|k| plain_id(k))
        .filter(|id| !still_present.contains(id))
        .map(str::to_string)
        .collect();
    removed_ids.sort();
    removed_ids.dedup();

    Some(DetectedChanges {
        changed_sessions: changed_top_ids.into_iter().collect(),
        removed_ids,
        projects_changed,
    })
}

#[cfg(test)]
mod sandbox_watch_tests {
    use super::*;

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "muop-watch-{tag}-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write_transcript(root: &AgyRoot, id: &str, lines: usize) {
        let path = root.transcript_path(id);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        let mut out = String::new();
        for i in 0..lines {
            out.push_str(&format!(
                "{{\"step_index\":{i},\"source\":\"USER\",\"type\":\"USER_INPUT\",\"status\":\"DONE\",\"content\":\"hi {i}\",\"created_at\":\"2026-12-20T10:00:0{i}Z\"}}\n"
            ));
        }
        fs::write(path, out).unwrap();
    }

    fn sorted(mut v: Vec<String>) -> Vec<String> {
        v.sort();
        v
    }

    #[test]
    fn sandbox_root_changes_are_seen_without_restart_and_main_is_untouched() {
        let base = temp_dir("sandbox");
        let main = AgyRoot::sandbox("", base.join("main/.gemini/antigravity"));
        let sb = AgyRoot::sandbox("sb-w", base.join("sb-w/.gemini/antigravity"));
        write_transcript(&main, "m1", 1);

        super::super::meta_db::with_test_summary_cache_dir(base.join("cache"), || {
            // Server khởi động khi sandbox chưa có thư mục: bỏ qua êm
            let mut tracker = init_tracker_in_roots(std::slice::from_ref(&main));
            let both = vec![main.clone(), sb.clone()];
            let first = detect_agy_changes_in_roots(&mut tracker, &both).unwrap();
            assert!(first.changed_sessions.is_empty());
            assert!(first.removed_ids.is_empty());

            // Gốc sandbox mới có hội thoại: nhận ngay ở lần quét kế tiếp, Main không bị báo đổi
            write_transcript(&sb, "s1", 1);
            let c = detect_agy_changes_in_roots(&mut tracker, &both).unwrap();
            assert_eq!(c.changed_sessions, vec!["s1".to_string()]);
            assert!(detect_agy_changes_in_roots(&mut tracker, &both)
                .unwrap()
                .changed_sessions
                .is_empty());

            // Transcript sandbox đổi kích thước: báo đổi đúng id đó
            write_transcript(&sb, "s1", 3);
            let c = detect_agy_changes_in_roots(&mut tracker, &both).unwrap();
            assert_eq!(c.changed_sessions, vec!["s1".to_string()]);

            // Cùng id ở hai gốc: khóa theo gốc nên không đè nhau
            write_transcript(&sb, "m1", 2);
            let c = detect_agy_changes_in_roots(&mut tracker, &both).unwrap();
            assert_eq!(c.changed_sessions, vec!["m1".to_string()]);
            assert!(tracker.transcript_fingerprints.contains_key("m1"));
            assert!(tracker.transcript_fingerprints.contains_key("sb-w::m1"));

            // Xóa bản sandbox của `m1`: Main vẫn còn nên KHÔNG báo xóa `m1`
            fs::remove_dir_all(sb.brain_dir().join("m1")).unwrap();
            let c = detect_agy_changes_in_roots(&mut tracker, &both).unwrap();
            assert!(c.removed_ids.is_empty(), "removed: {:?}", c.removed_ids);

            // Tài khoản sandbox bị xóa khỏi danh sách gốc: báo xóa hội thoại của nó
            let c = detect_agy_changes_in_roots(&mut tracker, std::slice::from_ref(&main)).unwrap();
            assert_eq!(sorted(c.removed_ids), vec!["s1".to_string()]);
            assert!(tracker
                .transcript_fingerprints
                .keys()
                .all(|k| !k.contains("::")));
        });
    }

    #[test]
    fn sandbox_summary_db_change_flags_projects_and_new_conversation() {
        let base = temp_dir("db");
        let main = AgyRoot::sandbox("", base.join("main/.gemini/antigravity"));
        let sb = AgyRoot::sandbox("sb-d", base.join("sb-d/.gemini/antigravity"));
        fs::create_dir_all(main.brain_dir()).unwrap();

        super::super::meta_db::with_test_summary_cache_dir(base.join("cache"), || {
            let roots = vec![main.clone(), sb.clone()];
            let mut tracker = init_tracker_in_roots(&roots);

            fs::create_dir_all(sb.brain_dir()).unwrap();
            let conn = Connection::open(sb.summary_db_path()).unwrap();
            conn.execute_batch(
                "CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, title TEXT, workspace_uris TEXT, status TEXT, parent_conversation_id TEXT, agent_name TEXT);
                 INSERT INTO conversation_summaries VALUES ('s9','T','[]','completed','','');",
            )
            .unwrap();
            drop(conn);

            let c = detect_agy_changes_in_roots(&mut tracker, &roots).unwrap();
            assert!(c.projects_changed);
            assert_eq!(c.changed_sessions, vec!["s9".to_string()]);
            assert!(tracker.sandbox_sqlite_mtimes.contains_key("sb-d"));

            // Không đổi gì nữa: yên lặng
            let c = detect_agy_changes_in_roots(&mut tracker, &roots).unwrap();
            assert!(!c.projects_changed);
            assert!(c.changed_sessions.is_empty());
        });
    }

    #[test]
    fn nothing_on_disk_keeps_old_noop_behavior() {
        let base = temp_dir("noop");
        let main = AgyRoot::sandbox("", base.join("main/.gemini/antigravity"));
        let sb = AgyRoot::sandbox("sb-x", base.join("sb-x/.gemini/antigravity"));
        let mut tracker = SessionChangeTracker::default();
        assert!(detect_agy_changes_in_roots(&mut tracker, &[main, sb]).is_none());
    }

    #[test]
    fn cli_watch_refresh_adds_and_removes_roots_without_mixing_same_id() {
        let base = temp_dir("cli-watch");
        let main_dir = base.join("main");
        let sb_dir = base.join("sb-w");
        let missing_dir = base.join("missing");
        fs::create_dir_all(&main_dir).unwrap();
        fs::create_dir_all(&sb_dir).unwrap();

        let main = CliRoot::main(main_dir);
        let sb = CliRoot::sandbox("sb-w", sb_dir);
        let missing = CliRoot::sandbox("sb-gone", missing_dir);

        // Lưu lại trạng thái slot toàn cục để test không ảnh hưởng test khác
        let prev = watched_cli_roots_slot().lock().unwrap().clone();

        // 1. Refresh chỉ có Main
        let initial = refresh_roots_from(|| WatchedCliRoots {
            claude: vec![main.clone()],
            codex: Vec::new(),
        });
        assert_eq!(initial.claude, vec![main.clone()]);
        assert_eq!(current_cli_roots().claude, vec![main.clone()]);

        let mut fps: HashMap<String, (u64, u64)> = HashMap::new();
        let c1 = detect_cli_changes_in_roots(&initial.claude, &mut fps, |root| {
            if root.is_main() {
                vec![("shared".to_string(), (100, 10))]
            } else {
                Vec::new()
            }
        });
        assert!(c1.added);
        assert_eq!(c1.changed_ids, vec!["shared".to_string()]);
        assert!(fps.contains_key("shared"));

        // 2. Thêm tài khoản sandbox + gốc thiếu: refresh cập nhật ngay, gốc thiếu bị bỏ qua
        let with_sb = refresh_roots_from(|| WatchedCliRoots {
            claude: vec![main.clone(), sb.clone(), missing.clone()],
            codex: Vec::new(),
        });
        assert_eq!(current_cli_roots().claude.len(), 3);
        let c2 = detect_cli_changes_in_roots(&with_sb.claude, &mut fps, |root| {
            match root.account_id.as_deref() {
                None => vec![("shared".to_string(), (100, 10))],
                Some("sb-w") => vec![
                    ("shared".to_string(), (200, 20)),
                    ("sb-only".to_string(), (300, 30)),
                ],
                Some(_) => panic!("missing root must be skipped"),
            }
        });
        assert!(c2.added);
        assert_eq!(
            c2.changed_ids,
            vec!["sb-only".to_string(), "shared".to_string()]
        );
        assert!(fps.contains_key("shared"));
        assert!(fps.contains_key("sb-w::shared"));
        assert!(fps.contains_key("sb-w::sb-only"));

        // 3. Gỡ gốc sandbox: khóa sandbox bị dọn, `shared` còn ở Main nên KHÔNG báo xóa `shared`
        let after_remove = refresh_roots_from(|| WatchedCliRoots {
            claude: vec![main.clone()],
            codex: Vec::new(),
        });
        assert_eq!(current_cli_roots().claude, vec![main.clone()]);
        let c3 = detect_cli_changes_in_roots(&after_remove.claude, &mut fps, |root| {
            if root.is_main() {
                vec![("shared".to_string(), (100, 10))]
            } else {
                Vec::new()
            }
        });
        assert_eq!(c3.removed_ids, vec!["sb-only".to_string()]);
        assert!(fps.contains_key("shared"));
        assert!(!fps.contains_key("sb-w::shared"));
        assert!(!fps.contains_key("sb-w::sb-only"));

        // Khôi phục slot
        if let Ok(mut guard) = watched_cli_roots_slot().lock() {
            *guard = prev;
        }
        let _ = fs::remove_dir_all(&base);
    }
}
