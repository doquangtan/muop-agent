use super::*;

/// Lần đọc thành công gần nhất: dùng khi bản sao tạm thời không đọc được (agy đang ghi)
static LAST_GOOD_SUMMARY_META: Mutex<Option<HashMap<String, DbConversationMeta>>> =
    Mutex::new(None);

/// Kết quả đọc DB tóm tắt gần nhất kèm chữ ký file nguồn (`load_conversation_summary_meta` chỉ đọc lại khi chữ ký đổi)
static SUMMARY_CACHE: Mutex<Option<(String, HashMap<String, DbConversationMeta>)>> =
    Mutex::new(None);
/// Lúc sao chép DB gần nhất. Agy ghi WAL liên tục khi đang chạy; không sao chép 32MB mỗi lần đổi.
static LAST_COPY: Mutex<Option<std::time::Instant>> = Mutex::new(None);
const COPY_MIN_INTERVAL: std::time::Duration = std::time::Duration::from_secs(30);
/// Khoảng tối thiểu khi sao chép cưỡng bức vì có conversation mới chưa có trong cache.
/// Ngắn hơn nhiều để subagent vừa tạo không bị coi là session top-level trong 30 giây.
const FORCED_COPY_MIN_INTERVAL: std::time::Duration = std::time::Duration::from_secs(2);
/// Id thư mục brain đã kiểm tra sau một lần sao chép mới mà vẫn không có trong DB tóm tắt.
/// Không ép sao chép lại cho các id này (tránh sao chép 16MB mỗi lần đổi khi có transcript mồ côi).
static ABSENT_AFTER_FRESH_COPY: Mutex<Option<HashSet<String>>> = Mutex::new(None);

/// Cần sao chép cưỡng bức khi có id trên đĩa mà cache chưa có và chưa từng được xác nhận là vắng mặt.
pub(super) fn needs_forced_copy(
    ids: &[String],
    cached: &HashMap<String, DbConversationMeta>,
    absent: &HashSet<String>,
) -> bool {
    ids.iter()
        .any(|id| !cached.contains_key(id) && !absent.contains(id))
}

/// Khoảng chờ tối thiểu giữa hai lần sao chép theo cờ cưỡng bức
pub(super) fn copy_min_interval(force: bool) -> std::time::Duration {
    if force {
        FORCED_COPY_MIN_INTERVAL
    } else {
        COPY_MIN_INTERVAL
    }
}

/// Chữ ký rẻ của DB nguồn và WAL (kích thước + mtime), không đọc nội dung
fn summary_signature() -> String {
    let src = summary_db_path();
    let src_wal = PathBuf::from(format!("{}-wal", src.display()));
    let stamp = |p: &Path| {
        fs::metadata(p)
            .ok()
            .map(|m| format!("{}:{:?}", m.len(), m.modified().ok()))
            .unwrap_or_default()
    };
    format!("{}|{}", stamp(&src), stamp(&src_wal))
}

/// Bản sao đọc được của DB tóm tắt của agy. Khi agy đã đóng, SQLite ở chế độ WAL xóa `-shm`/`-wal`,
/// và một kết nối chỉ-đọc không mở được (`unable to open database file`), làm mất project của mọi
/// conversation agy. Nên sao chép DB cùng WAL sang thư mục cache của muop-agent rồi đọc bản sao.
/// Sao chép tối đa mỗi `COPY_MIN_INTERVAL`; trả `None` khi bị giới hạn (dùng kết quả đã cache).
fn summary_db_copy(force: bool) -> Option<PathBuf> {
    let src = summary_db_path();
    if !src.exists() {
        return None;
    }
    let src_wal = PathBuf::from(format!("{}-wal", src.display()));
    let dir = crate::infra::paths::app_data_dir().join("cache");
    fs::create_dir_all(&dir).ok()?;
    let dst = dir.join("agy-conversation-summaries.db");
    let dst_wal = PathBuf::from(format!("{}-wal", dst.display()));
    let dst_shm = PathBuf::from(format!("{}-shm", dst.display()));
    let now = std::time::Instant::now();
    let mut last = LAST_COPY.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(t) = *last {
        if now.duration_since(t) < copy_min_interval(force) && dst.exists() {
            return None;
        }
    }
    fs::copy(&src, &dst).ok()?;
    if src_wal.exists() {
        fs::copy(&src_wal, &dst_wal).ok()?;
    } else {
        let _ = fs::remove_file(&dst_wal);
    }
    let _ = fs::remove_file(&dst_shm);
    *last = Some(now);
    Some(dst)
}

pub(super) fn load_conversation_summary_meta() -> HashMap<String, DbConversationMeta> {
    load_summary_meta_covering(&[])
}

/// Như `load_conversation_summary_meta`, nhưng nếu DB đã đổi và cache chưa có một id trong `ids`
/// (subagent hoặc conversation mới của agy vừa được ghi) thì sao chép ngay, bỏ qua giới hạn 30 giây.
/// Không có id nào thiếu thì hành vi giống hệt bản thường.
pub(super) fn load_summary_meta_covering(ids: &[String]) -> HashMap<String, DbConversationMeta> {
    let last_good = || {
        LAST_GOOD_SUMMARY_META
            .lock()
            .ok()
            .and_then(|g| g.clone())
            .unwrap_or_default()
    };
    let sig = summary_signature();
    let mut force = false;
    if let Some((cached_sig, map)) = SUMMARY_CACHE
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .as_ref()
    {
        if *cached_sig == sig {
            return map.clone();
        }
        let absent = ABSENT_AFTER_FRESH_COPY
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
            .unwrap_or_default();
        force = needs_forced_copy(ids, map, &absent);
    }
    let Some(db) = summary_db_copy(force) else {
        // Bị giới hạn sao chép hoặc không có nguồn: dùng kết quả đọc gần nhất
        return SUMMARY_CACHE
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .map(|(_, m)| m.clone())
            .unwrap_or_else(last_good);
    };
    let mut map = HashMap::new();
    let conn = match Connection::open_with_flags(
        &db,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    ) {
        Ok(c) => c,
        Err(_) => return last_good(),
    };

    let mut stmt = match conn.prepare(
        "SELECT conversation_id, COALESCE(title, ''), COALESCE(workspace_uris, '[]'), COALESCE(status, ''), COALESCE(parent_conversation_id, ''), COALESCE(agent_name, '') FROM conversation_summaries",
    ) {
        Ok(s) => s,
        Err(_) => return last_good(),
    };

    let rows = stmt.query_map([], |row| {
        let id: String = row.get(0)?;
        let title: String = row.get(1)?;
        let uris_raw: String = row.get(2)?;
        let status: String = row.get(3)?;
        let parent_id: String = row.get(4)?;
        let agent_name: String = row.get(5)?;
        Ok((id, title, uris_raw, status, parent_id, agent_name))
    });

    if let Ok(iter) = rows {
        for item in iter.flatten() {
            let (id, title, uris_raw, status, parent_id, agent_name) = item;
            let (project_name, project_path) = resolve_project_from_workspace_uris(&uris_raw);
            map.insert(
                id,
                DbConversationMeta {
                    title: title.trim().to_string(),
                    project_name,
                    project_path,
                    status,
                    parent_id: parent_id.trim().to_string(),
                    agent_name: agent_name.trim().to_string(),
                },
            );
        }
    }

    if map.is_empty() {
        return last_good();
    }
    {
        let mut absent_guard = ABSENT_AFTER_FRESH_COPY
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let absent = absent_guard.get_or_insert_with(HashSet::new);
        absent.retain(|id| !map.contains_key(id));
        if force {
            for id in ids {
                if !map.contains_key(id) {
                    absent.insert(id.clone());
                }
            }
        }
    }
    if let Ok(mut g) = LAST_GOOD_SUMMARY_META.lock() {
        *g = Some(map.clone());
    }
    *SUMMARY_CACHE.lock().unwrap_or_else(|e| e.into_inner()) = Some((sig, map.clone()));
    map
}

pub(super) fn resolve_project_from_workspace_uris(uris_json: &str) -> (String, String) {
    if let Ok(Value::Array(arr)) = serde_json::from_str::<Value>(uris_json) {
        if let Some(Value::String(first)) = arr.first() {
            let cleaned = first.replacen("file://", "", 1).trim().to_string();
            if !cleaned.is_empty() {
                return normalize_project_path(&cleaned);
            }
        }
    }
    ("(không rõ project)".to_string(), String::new())
}

pub(super) fn normalize_project_path(raw_path: &str) -> (String, String) {
    let name = raw_path
        .split('/')
        .filter(|s| !s.is_empty())
        .last()
        .unwrap_or("(không rõ project)")
        .to_string();
    if let Some(root) = crate::setup::workspace_root() {
        let candidate = root.join(&name);
        if candidate.exists() {
            return (name, candidate.to_string_lossy().into_owned());
        }
    }
    (name, raw_path.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn meta(parent: &str) -> DbConversationMeta {
        DbConversationMeta {
            title: String::new(),
            project_name: String::new(),
            project_path: String::new(),
            status: String::new(),
            parent_id: parent.to_string(),
            agent_name: "erp-app-agent".to_string(),
        }
    }

    #[test]
    fn forced_copy_when_new_subagent_missing_from_cache() {
        let mut cached = HashMap::new();
        cached.insert("parent-a".to_string(), meta(""));
        let ids = vec!["parent-a".to_string(), "child-new".to_string()];
        assert!(needs_forced_copy(&ids, &cached, &HashSet::new()));
    }

    #[test]
    fn no_forced_copy_when_all_ids_cached() {
        let mut cached = HashMap::new();
        cached.insert("parent-a".to_string(), meta(""));
        cached.insert("child-new".to_string(), meta("parent-a"));
        let ids = vec!["parent-a".to_string(), "child-new".to_string()];
        assert!(!needs_forced_copy(&ids, &cached, &HashSet::new()));
    }

    #[test]
    fn no_forced_copy_for_orphan_already_confirmed_absent() {
        // Transcript mồ côi (không có dòng trong DB): đã kiểm tra sau một lần sao chép mới thì không ép lại
        let cached: HashMap<String, DbConversationMeta> = HashMap::new();
        let ids = vec!["orphan".to_string()];
        let mut absent = HashSet::new();
        absent.insert("orphan".to_string());
        assert!(!needs_forced_copy(&ids, &cached, &absent));
        assert!(needs_forced_copy(&ids, &cached, &HashSet::new()));
    }

    #[test]
    fn forced_copy_interval_is_shorter_than_normal() {
        assert!(copy_min_interval(true) < copy_min_interval(false));
        assert_eq!(copy_min_interval(false), COPY_MIN_INTERVAL);
    }
}
