use super::*;
use std::collections::hash_map::DefaultHasher;
use std::hash::{Hash, Hasher};

/// Một gốc dữ liệu Antigravity (`~/.gemini/antigravity` của tài khoản Main hoặc
/// `<app_data_dir>/agy-sandboxes/<id>/home/.gemini/antigravity` của tài khoản sandbox).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub(super) struct AgyRoot {
    /// Rỗng = tài khoản Main; khác rỗng = mã tài khoản sandbox (`sb-...`).
    pub account_id: String,
    /// Thư mục `.gemini/antigravity` của gốc này.
    pub antigravity_dir: PathBuf,
}

impl AgyRoot {
    pub(super) fn main() -> Self {
        Self {
            account_id: String::new(),
            antigravity_dir: crate::infra::paths::antigravity_dir(),
        }
    }

    pub(super) fn sandbox(account_id: impl Into<String>, antigravity_dir: PathBuf) -> Self {
        Self {
            account_id: account_id.into(),
            antigravity_dir,
        }
    }

    pub(super) fn is_main(&self) -> bool {
        self.account_id.is_empty()
    }

    pub(super) fn brain_dir(&self) -> PathBuf {
        self.antigravity_dir.join("brain")
    }

    pub(super) fn summary_db_path(&self) -> PathBuf {
        self.antigravity_dir.join("conversation_summaries.db")
    }

    pub(super) fn transcript_path(&self, id: &str) -> PathBuf {
        self.brain_dir()
            .join(id)
            .join(".system_generated/logs/transcript.jsonl")
    }

    /// Khóa chỉ mục duy nhất theo gốc cho SQLite (`transcript_meta`, `transcript_state`,
    /// `agy_transcript_lines`, `child_parsed_cache`).
    /// Tài khoản Main giữ nguyên `id` để tương thích tuyệt đối với chỉ mục đã có (không quét lại).
    /// Tài khoản sandbox dùng `<account_id>::<id>` để không bao giờ đè nhau khi trùng `id`.
    pub(super) fn index_key(&self, id: &str) -> String {
        if self.account_id.is_empty() {
            id.to_string()
        } else {
            format!("{}::{id}", self.account_id)
        }
    }
}

/// Kiểm tra mã conversation an toàn khi ghép vào đường dẫn thư mục `brain/`.
pub(super) fn is_safe_session_id(id: &str) -> bool {
    !id.is_empty() && !id.contains(['/', '\\', '\0']) && !id.contains("..")
}

/// Toàn bộ gốc agy cần quét: luôn gồm Main trước, theo sau là mọi tài khoản sandbox đã đăng ký.
/// Gốc sandbox chưa có thư mục hoặc bị xóa khỏi đĩa vẫn nằm trong danh sách và được bỏ qua êm khi đọc.
pub(super) fn all_agy_roots() -> Vec<AgyRoot> {
    let mut roots = vec![AgyRoot::main()];
    let accounts = crate::infra::store::list_agy_sandbox_accounts().unwrap_or_default();
    for row in accounts {
        if let Ok(profile) = crate::agy_sandbox::SandboxProfile::new(&row.id) {
            let dir = profile.antigravity_dir();
            if !roots.iter().any(|r| r.antigravity_dir == dir) {
                roots.push(AgyRoot::sandbox(row.id, dir));
            }
        }
    }
    roots
}

/// Tìm gốc agy tương ứng một `account_id` (`""` = Main; khác rỗng = sandbox).
#[allow(dead_code)] // dùng bởi API `*_for_account` trong `detail.rs`
pub(super) fn agy_root_for_account(account_id: &str) -> Option<AgyRoot> {
    let trimmed = account_id.trim();
    if trimmed.is_empty() {
        return Some(AgyRoot::main());
    }
    let profile = crate::agy_sandbox::SandboxProfile::new(trimmed).ok()?;
    let registered = crate::infra::store::get_agy_sandbox_account(trimmed)
        .ok()
        .flatten()
        .is_some();
    if !registered {
        return None;
    }
    Some(AgyRoot::sandbox(trimmed, profile.antigravity_dir()))
}

/// Xác định gốc agy chứa `session_id` trong danh sách `roots`.
/// Ưu tiên tài khoản đã gắn (`linked_account`) nếu tìm thấy trên đĩa; sau đó tìm theo thứ tự `roots`
/// (Main trước, rồi sandbox): ưu tiên file transcript tồn tại, kế đến thư mục brain, cuối cùng là DB meta.
pub(super) fn resolve_agy_root_in(
    roots: &[AgyRoot],
    session_id: &str,
    linked_account: Option<&str>,
) -> Option<AgyRoot> {
    if !is_safe_session_id(session_id) {
        return None;
    }
    if let Some(acc) = linked_account.filter(|a| !a.is_empty()) {
        if let Some(root) = roots.iter().find(|r| r.account_id == acc) {
            if root.transcript_path(session_id).is_file()
                || root.brain_dir().join(session_id).is_dir()
                || (root.summary_db_path().is_file()
                    && load_summary_meta_for_root(root, &[]).contains_key(session_id))
            {
                return Some(root.clone());
            }
        }
    }
    for root in roots {
        if root.transcript_path(session_id).is_file() {
            return Some(root.clone());
        }
    }
    for root in roots {
        if root.brain_dir().join(session_id).is_dir() {
            return Some(root.clone());
        }
    }
    for root in roots {
        if root.summary_db_path().is_file()
            && load_summary_meta_for_root(root, &[]).contains_key(session_id)
        {
            return Some(root.clone());
        }
    }
    None
}

/// Xác định gốc agy chứa `session_id` trên toàn bộ gốc hiện có (Main + sandbox).
pub(super) fn resolve_agy_root_for_session(session_id: &str) -> Option<AgyRoot> {
    if !is_safe_session_id(session_id) {
        return None;
    }
    let roots = all_agy_roots();
    let linked = if roots.len() > 1 {
        crate::infra::store::get_conversation_agy_account(session_id)
    } else {
        None
    };
    resolve_agy_root_in(&roots, session_id, linked.as_deref())
}

/// Trạng thái cache đọc DB tóm tắt riêng cho từng gốc agy.
#[derive(Default)]
struct RootSummaryCache {
    /// Lần đọc thành công gần nhất: dùng khi bản sao tạm thời không đọc được (agy đang ghi)
    last_good: Option<HashMap<String, DbConversationMeta>>,
    /// Kết quả đọc gần nhất kèm chữ ký file nguồn (`sig == cached_sig` -> không sao chép, không mở DB)
    summary_cache: Option<(String, HashMap<String, DbConversationMeta>)>,
    /// Lúc sao chép DB gần nhất. Agy ghi WAL liên tục khi đang chạy; không sao chép 32MB mỗi lần đổi.
    last_copy: Option<std::time::Instant>,
    /// Id thư mục brain đã kiểm tra sau một lần sao chép mới mà vẫn không có trong DB tóm tắt.
    absent_after_fresh_copy: HashSet<String>,
}

static ROOT_SUMMARY_CACHES: OnceLock<Mutex<HashMap<PathBuf, RootSummaryCache>>> = OnceLock::new();

fn summary_caches() -> &'static Mutex<HashMap<PathBuf, RootSummaryCache>> {
    ROOT_SUMMARY_CACHES.get_or_init(|| Mutex::new(HashMap::new()))
}

const COPY_MIN_INTERVAL: std::time::Duration = std::time::Duration::from_secs(30);
/// Khoảng tối thiểu khi sao chép cưỡng bức vì có conversation mới chưa có trong cache.
/// Ngắn hơn nhiều để subagent vừa tạo không bị coi là session top-level trong 30 giây.
const FORCED_COPY_MIN_INTERVAL: std::time::Duration = std::time::Duration::from_secs(2);

#[cfg(test)]
thread_local! {
    /// Thư mục cache riêng cho unit test (không bao giờ chạm `~/.local/share/muop-agent/cache`).
    static TEST_SUMMARY_CACHE_DIR: std::cell::RefCell<Option<PathBuf>> =
        const { std::cell::RefCell::new(None) };
}

#[cfg(test)]
pub(super) fn with_test_summary_cache_dir<T>(dir: PathBuf, f: impl FnOnce() -> T) -> T {
    TEST_SUMMARY_CACHE_DIR.with(|slot| *slot.borrow_mut() = Some(dir));
    let out = f();
    TEST_SUMMARY_CACHE_DIR.with(|slot| *slot.borrow_mut() = None);
    out
}

fn summary_cache_dir() -> PathBuf {
    #[cfg(test)]
    if let Some(dir) = TEST_SUMMARY_CACHE_DIR.with(|slot| slot.borrow().clone()) {
        return dir;
    }
    crate::infra::paths::app_data_dir().join("cache")
}

/// Dọn cache trong RAM của các gốc sandbox đã bị xóa để giữ ngân sách bộ nhớ gọn.
pub(super) fn prune_summary_cache_roots(active_roots: &[AgyRoot]) {
    let keep: HashSet<PathBuf> = active_roots.iter().map(|r| r.summary_db_path()).collect();
    if let Ok(mut guard) = summary_caches().lock() {
        guard.retain(|k, _| keep.contains(k));
    }
}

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
fn summary_signature_for(src: &Path) -> String {
    let src_wal = PathBuf::from(format!("{}-wal", src.display()));
    let stamp = |p: &Path| {
        fs::metadata(p)
            .ok()
            .map(|m| format!("{}:{:?}", m.len(), m.modified().ok()))
            .unwrap_or_default()
    };
    format!("{}|{}", stamp(src), stamp(&src_wal))
}

/// Tên tệp bản sao cache riêng cho từng gốc agy. Main giữ nguyên tên cũ.
fn cache_db_filename(root: &AgyRoot) -> String {
    if root.is_main() && root.antigravity_dir == crate::infra::paths::antigravity_dir() {
        return "agy-conversation-summaries.db".to_string();
    }
    let mut hasher = DefaultHasher::new();
    root.account_id.hash(&mut hasher);
    root.antigravity_dir.hash(&mut hasher);
    let h = hasher.finish();
    let tag: String = root
        .account_id
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '-')
        .take(32)
        .collect();
    if tag.is_empty() {
        format!("agy-conversation-summaries-root-{h:016x}.db")
    } else {
        format!("agy-conversation-summaries-{tag}-{h:016x}.db")
    }
}

/// Bản sao đọc được của DB tóm tắt của agy. Khi agy đã đóng, SQLite ở chế độ WAL xóa `-shm`/`-wal`,
/// và một kết nối chỉ-đọc không mở được (`unable to open database file`), làm mất project của mọi
/// conversation agy. Nên sao chép DB cùng WAL sang thư mục cache của muop-agent rồi đọc bản sao.
/// Trả về `Some((dst_path, has_wal))`, hoặc `None` khi bị giới hạn tốc độ / không có nguồn.
fn summary_db_copy_for(root: &AgyRoot, force: bool) -> Option<(PathBuf, bool)> {
    let src = root.summary_db_path();
    if !src.is_file() {
        return None;
    }
    let src_wal = PathBuf::from(format!("{}-wal", src.display()));
    let dir = summary_cache_dir();
    fs::create_dir_all(&dir).ok()?;
    let dst = dir.join(cache_db_filename(root));
    let dst_wal = PathBuf::from(format!("{}-wal", dst.display()));
    let dst_shm = PathBuf::from(format!("{}-shm", dst.display()));
    let now = std::time::Instant::now();
    {
        let caches = summary_caches().lock().unwrap_or_else(|e| e.into_inner());
        if let Some(entry) = caches.get(&src) {
            if let Some(t) = entry.last_copy {
                if now.duration_since(t) < copy_min_interval(force) && dst.exists() {
                    return None;
                }
            }
        }
    }
    fs::copy(&src, &dst).ok()?;
    let has_wal =
        if src_wal.is_file() && fs::metadata(&src_wal).map(|m| m.len() > 0).unwrap_or(false) {
            fs::copy(&src_wal, &dst_wal).ok()?;
            true
        } else {
            let _ = fs::remove_file(&dst_wal);
            false
        };
    let _ = fs::remove_file(&dst_shm);
    {
        let mut caches = summary_caches().lock().unwrap_or_else(|e| e.into_inner());
        caches.entry(src).or_default().last_copy = Some(now);
    }
    Some((dst, has_wal))
}

fn sqlite_readonly_immutable_uri(path: &Path) -> String {
    let raw = path.to_string_lossy();
    let mut encoded = String::with_capacity(raw.len() + 32);
    encoded.push_str("file:");
    for ch in raw.chars() {
        match ch {
            '%' => encoded.push_str("%25"),
            '?' => encoded.push_str("%3F"),
            '#' => encoded.push_str("%23"),
            _ => encoded.push(ch),
        }
    }
    encoded.push_str("?mode=ro&immutable=1");
    encoded
}

/// Mở bản sao cache SQLite ở chế độ chỉ đọc (`SQLITE_OPEN_READ_ONLY`).
/// File nguồn trong `~/.gemini/antigravity` không bao giờ bị mở để ghi.
/// Với bản sao WAL có khung `-wal` chưa gộp (thiếu `-shm`), checkpoint cục bộ trên bản sao cache
/// rồi mở lại bằng `SQLITE_OPEN_READ_ONLY` để đọc đủ cả dữ liệu trong WAL.
fn open_summary_db_readonly(dst: &Path, has_wal: bool) -> rusqlite::Result<Connection> {
    let ro_flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
    if let Ok(conn) = Connection::open_with_flags(dst, ro_flags) {
        if conn.prepare("SELECT 1 FROM sqlite_master LIMIT 1").is_ok() {
            return Ok(conn);
        }
    }
    if !has_wal {
        let uri = sqlite_readonly_immutable_uri(dst);
        return Connection::open_with_flags(
            uri,
            OpenFlags::SQLITE_OPEN_READ_ONLY
                | OpenFlags::SQLITE_OPEN_URI
                | OpenFlags::SQLITE_OPEN_NO_MUTEX,
        );
    }
    // Gộp khung WAL trên bản sao cache riêng (không chạm DB gốc) rồi mở chỉ đọc
    if let Ok(rw) = Connection::open_with_flags(
        dst,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    ) {
        let _ = rw.execute_batch("PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode=DELETE;");
    }
    Connection::open_with_flags(dst, ro_flags)
}

pub(super) fn load_conversation_summary_meta() -> HashMap<String, DbConversationMeta> {
    load_summary_meta_for_root(&AgyRoot::main(), &[])
}

/// Như `load_conversation_summary_meta`, nhưng nếu DB đã đổi và cache chưa có một id trong `ids`
/// (subagent hoặc conversation mới của agy vừa được ghi) thì sao chép ngay, bỏ qua giới hạn 30 giây.
/// Không có id nào thiếu thì hành vi giống hệt bản thường.
pub(super) fn load_summary_meta_covering(ids: &[String]) -> HashMap<String, DbConversationMeta> {
    load_summary_meta_for_root(&AgyRoot::main(), ids)
}

/// Đọc DB tóm tắt `conversation_summaries.db` của đúng một gốc agy (Main hoặc sandbox).
/// Gốc không có DB (sandbox mới hoặc bị xóa) trả map rỗng êm, không ảnh hưởng các gốc khác.
pub(super) fn load_summary_meta_for_root(
    root: &AgyRoot,
    ids: &[String],
) -> HashMap<String, DbConversationMeta> {
    let src = root.summary_db_path();
    if !src.is_file() {
        if let Ok(mut caches) = summary_caches().lock() {
            caches.remove(&src);
        }
        return HashMap::new();
    }

    let last_good = || {
        summary_caches()
            .lock()
            .ok()
            .and_then(|g| g.get(&src).and_then(|c| c.last_good.clone()))
            .unwrap_or_default()
    };

    let sig = summary_signature_for(&src);
    let mut force = false;
    {
        let caches = summary_caches().lock().unwrap_or_else(|e| e.into_inner());
        if let Some(entry) = caches.get(&src) {
            if let Some((cached_sig, map)) = entry.summary_cache.as_ref() {
                if *cached_sig == sig {
                    return map.clone();
                }
                force = needs_forced_copy(ids, map, &entry.absent_after_fresh_copy);
            }
        }
    }

    let Some((db, has_wal)) = summary_db_copy_for(root, force) else {
        // Bị giới hạn sao chép hoặc không có nguồn: dùng kết quả đọc gần nhất của đúng gốc này.
        // Phải thả khóa `summary_caches()` TRƯỚC khi gọi `last_good` (nó khóa lại cùng mutex):
        // gộp hai việc trong một câu lệnh giữ guard tạm tới hết câu và tự deadlock khi khởi động.
        let cached = summary_caches()
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&src)
            .and_then(|entry| entry.summary_cache.as_ref().map(|(_, m)| m.clone()));
        return cached.unwrap_or_else(last_good);
    };

    let mut map = HashMap::new();
    let conn = match open_summary_db_readonly(&db, has_wal) {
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
        let mut caches = summary_caches().lock().unwrap_or_else(|e| e.into_inner());
        let entry = caches.entry(src).or_default();
        entry
            .absent_after_fresh_copy
            .retain(|id| !map.contains_key(id));
        if force {
            for id in ids {
                if !map.contains_key(id) {
                    entry.absent_after_fresh_copy.insert(id.clone());
                }
            }
        }
        entry.last_good = Some(map.clone());
        entry.summary_cache = Some((sig, map.clone()));
    }
    map
}

/// Quét các Plan Artifact đang chờ duyệt trong thư mục brain của đúng gốc agy.
pub(super) fn scan_pending_plans_in_root(
    root: &AgyRoot,
    session_id: &str,
) -> Vec<PlanArtifactInfo> {
    if !is_safe_session_id(session_id) {
        return Vec::new();
    }
    if root.is_main() && root.antigravity_dir == crate::infra::paths::antigravity_dir() {
        return scan_pending_plans(session_id);
    }
    let mut plans = Vec::new();
    let brain_dir = root.brain_dir().join(session_id);
    if !brain_dir.is_dir() {
        return plans;
    }
    if let Ok(entries) = fs::read_dir(&brain_dir) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_file() {
                let name = entry.file_name().to_string_lossy().to_string();
                if name.ends_with(".metadata.json") {
                    let artifact_name = name.trim_end_matches(".metadata.json").to_string();
                    let artifact_path = brain_dir.join(&artifact_name);
                    if artifact_path.is_file() {
                        let mut summary = String::new();
                        let mut updated_at = String::new();
                        let mut req_feedback = false;
                        if let Ok(meta_content) = fs::read_to_string(&path) {
                            if let Ok(val) = serde_json::from_str::<Value>(&meta_content) {
                                summary = val
                                    .get("summary")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("")
                                    .to_string();
                                updated_at = val
                                    .get("updatedAt")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("")
                                    .to_string();
                                req_feedback = val
                                    .get("requestFeedback")
                                    .and_then(|v| v.as_bool())
                                    .unwrap_or(false);
                            }
                        }
                        let content = fs::read_to_string(&artifact_path).unwrap_or_default();
                        let title = content
                            .lines()
                            .find(|l| l.starts_with("# "))
                            .map(|l| l.trim_start_matches("# ").trim().to_string())
                            .unwrap_or_else(|| artifact_name.clone());
                        plans.push(PlanArtifactInfo {
                            file_name: artifact_name,
                            file_path: artifact_path.to_string_lossy().to_string(),
                            title,
                            summary,
                            updated_at,
                            request_feedback: req_feedback,
                            content,
                        });
                    }
                }
            }
        }
    }
    plans.sort_by(|a, b| b.updated_at.cmp(&a.updated_at));
    plans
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

    fn temp_root(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "muop-meta-db-{tag}-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn create_summary_db(path: &Path, wal_mode: bool, rows: &[(&str, &str, &str, &str)]) {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).unwrap();
        }
        let conn = Connection::open(path).unwrap();
        if wal_mode {
            conn.execute_batch("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;")
                .unwrap();
        }
        conn.execute_batch(
            "CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT,
                workspace_uris TEXT,
                status TEXT,
                parent_conversation_id TEXT,
                agent_name TEXT
            );",
        )
        .unwrap();
        for (id, title, uri, parent) in rows {
            conn.execute(
                "INSERT INTO conversation_summaries VALUES (?1, ?2, ?3, 'completed', ?4, '')",
                rusqlite::params![id, title, uri, parent],
            )
            .unwrap();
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

    #[test]
    fn index_key_isolates_sandbox_roots_without_changing_main() {
        let main = AgyRoot::sandbox("", PathBuf::from("/main/.gemini/antigravity"));
        let sb_a = AgyRoot::sandbox("sb-a", PathBuf::from("/sb-a/.gemini/antigravity"));
        let sb_b = AgyRoot::sandbox("sb-b", PathBuf::from("/sb-b/.gemini/antigravity"));
        assert_eq!(main.index_key("conv-1"), "conv-1");
        assert_eq!(sb_a.index_key("conv-1"), "sb-a::conv-1");
        assert_eq!(sb_b.index_key("conv-1"), "sb-b::conv-1");
        assert_ne!(main.index_key("conv-1"), sb_a.index_key("conv-1"));
        assert_ne!(sb_a.index_key("conv-1"), sb_b.index_key("conv-1"));
    }

    #[test]
    fn missing_sandbox_root_returns_empty_summary_without_panic() {
        let base = temp_root("missing");
        let missing = AgyRoot::sandbox("sb-gone", base.join("does-not-exist/.gemini/antigravity"));
        let map = with_test_summary_cache_dir(base.join("cache"), || {
            load_summary_meta_for_root(&missing, &["conv-1".to_string()])
        });
        assert!(map.is_empty());
        let _ = fs::remove_dir_all(&base);
    }

    /// Hồi quy: khi sao chép DB bị giới hạn tần suất và chưa có cache (DB rỗng lần đầu nên không ghi cache),
    /// nhánh dự phòng từng khóa `summary_caches()` hai lần trong cùng một câu lệnh và tự deadlock,
    /// làm luồng chính kẹt trước khi bind cổng 8787. Chạy trong luồng riêng, chờ có thời hạn để lỗi
    /// quay lại làm test thất bại thay vì treo cả bộ test.
    #[test]
    fn throttled_copy_without_cache_does_not_deadlock_on_summary_caches() {
        let base = temp_root("throttle");
        let root = AgyRoot::sandbox("sb-throttle", base.join("sb/.gemini/antigravity"));
        create_summary_db(&root.summary_db_path(), false, &[]);
        let cache_dir = base.join("cache");
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let out = with_test_summary_cache_dir(cache_dir, || {
                let first = load_summary_meta_for_root(&root, &[]);
                // Lần hai: chưa có `summary_cache` (DB rỗng) nhưng vừa sao chép nên bị giới hạn tần suất
                let second = load_summary_meta_for_root(&root, &[]);
                (first.len(), second.len())
            });
            let _ = tx.send(out);
        });
        let res = rx.recv_timeout(std::time::Duration::from_secs(20));
        assert_eq!(
            res,
            Ok((0, 0)),
            "load_summary_meta_for_root không được kẹt khi sao chép bị giới hạn và chưa có cache"
        );
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn two_roots_with_same_conversation_id_read_independent_summary_dbs_including_wal() {
        let base = temp_root("wal-two");
        let main = AgyRoot::sandbox("", base.join("main/.gemini/antigravity"));
        let sb = AgyRoot::sandbox("sb-work", base.join("sb-work/.gemini/antigravity"));
        // Main dùng WAL còn khung chưa checkpoint; sandbox dùng SQLite thường
        create_summary_db(
            &main.summary_db_path(),
            true,
            &[("dup-1", "Main Title", r#"["file:///work/proj-main"]"#, "")],
        );
        create_summary_db(
            &sb.summary_db_path(),
            false,
            &[(
                "dup-1",
                "Sandbox Title",
                r#"["file:///work/proj-sandbox"]"#,
                "",
            )],
        );

        let (m_map, s_map) = with_test_summary_cache_dir(base.join("cache"), || {
            let m = load_summary_meta_for_root(&main, &[]);
            let s = load_summary_meta_for_root(&sb, &[]);
            (m, s)
        });
        assert_eq!(m_map.get("dup-1").unwrap().title, "Main Title");
        assert_eq!(m_map.get("dup-1").unwrap().project_name, "proj-main");
        assert_eq!(s_map.get("dup-1").unwrap().title, "Sandbox Title");
        assert_eq!(s_map.get("dup-1").unwrap().project_name, "proj-sandbox");

        prune_summary_cache_roots(&[]);
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn resolve_root_respects_linked_account_when_same_id_in_two_roots() {
        let base = temp_root("resolve");
        let main = AgyRoot::sandbox("", base.join("main/.gemini/antigravity"));
        let sb = AgyRoot::sandbox("sb-work", base.join("sb-work/.gemini/antigravity"));
        for r in [&main, &sb] {
            let p = r.transcript_path("dup-1");
            fs::create_dir_all(p.parent().unwrap()).unwrap();
            fs::write(&p, "{}\n").unwrap();
        }
        let roots = vec![main.clone(), sb.clone()];
        assert_eq!(resolve_agy_root_in(&roots, "dup-1", None), Some(main));
        assert_eq!(
            resolve_agy_root_in(&roots, "dup-1", Some("sb-work")),
            Some(sb)
        );
        assert_eq!(resolve_agy_root_in(&roots, "../escape", None), None);
        let _ = fs::remove_dir_all(&base);
    }
}
