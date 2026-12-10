//! Client HTTP gọi `/api/fs/*` của máy có project. Dùng bản blocking vì callback FUSE chạy trên luồng
//! thường (không phải task async). Mọi lỗi được đổi thành errno để trả thẳng cho kernel.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use fuser::Errno;
use reqwest::blocking::{Client, RequestBuilder, Response};
use serde_json::{json, Value};

use super::health::Health;

/// Thời gian chờ mỗi lần gọi tới máy gửi. Ngắn để một máy mất kết nối không làm treo thao tác file
/// (Finder, explorer) quá lâu; lượt đọc file lớn vẫn đủ thời gian với đường truyền LAN.
const CALL_TIMEOUT: Duration = Duration::from_secs(10);
/// Thời gian chờ cho thao tác metadata (`stat`, `list`): ngắn để liệt kê thư mục không treo lâu
const META_CALL_TIMEOUT: Duration = Duration::from_secs(4);
/// Thời gian chờ thiết lập kết nối TCP
const CONNECT_TIMEOUT: Duration = Duration::from_secs(2);
/// Cache cũ hơn TTL vẫn được dùng khi máy không liên lạc được, tối đa khoảng này
const STALE_MAX: Duration = Duration::from_secs(300);
/// Cỡ mỗi lần đọc khi tải toàn bộ file (máy gửi tự giới hạn tối đa 16MB mỗi lần)
const READ_CHUNK: u64 = 8 * 1024 * 1024;
/// Giới hạn kích thước file đưa vào bộ nhớ khi ghi (cả file được ghi lại mỗi lần lưu)
pub const MAX_FILE_BYTES: usize = 512 * 1024 * 1024;
/// Dữ liệu tối đa trong một request `patch` (tách lô khi đẩy nhiều đoạn ghi)
const PATCH_BATCH: usize = 8 * 1024 * 1024;
/// Thời gian giữ thuộc tính và danh sách thư mục. Ngắn để thay đổi do agent trên máy gửi
/// tự làm vẫn hiện sau vài giây; trong lúc quét cây (`git status`, `find`) thì tiết kiệm được
/// phần lớn các lượt gọi qua mạng.
const META_TTL: Duration = Duration::from_secs(2);
/// Số mục tối đa giữ trong cache; vượt thì xóa sạch để bộ nhớ không phình
const META_MAX_ENTRIES: usize = 20_000;

/// Cache thuộc tính và danh sách thư mục của một mount. Không phụ thuộc mạng nên kiểm thử được.
/// Mọi thao tác ghi làm xóa sạch cache: đổi tên hoặc xóa thư mục ảnh hưởng cả cây con, xóa theo
/// đường dẫn dễ sót.
#[derive(Default)]
pub struct MetaCache {
    stats: HashMap<String, (Instant, Value)>,
    lists: HashMap<String, (Instant, Vec<Value>)>,
}

impl MetaCache {
    pub fn stat(&self, rel: &str, now: Instant) -> Option<Value> {
        self.stats
            .get(rel)
            .filter(|(at, _)| now.duration_since(*at) < META_TTL)
            .map(|(_, v)| v.clone())
    }

    pub fn list(&self, rel: &str, now: Instant) -> Option<Vec<Value>> {
        self.lists
            .get(rel)
            .filter(|(at, _)| now.duration_since(*at) < META_TTL)
            .map(|(_, v)| v.clone())
    }

    pub fn put_stat(&mut self, rel: &str, value: Value, now: Instant) {
        self.bound();
        self.stats.insert(rel.to_string(), (now, value));
    }

    /// Lưu danh sách thư mục và, nhờ đó, thuộc tính của từng mục con (không phải gọi `stat` lại)
    pub fn put_list(&mut self, rel: &str, entries: Vec<Value>, now: Instant) {
        self.bound();
        for entry in &entries {
            if let Some(name) = entry["name"].as_str() {
                self.stats.insert(join_rel(rel, name), (now, entry.clone()));
            }
        }
        self.lists.insert(rel.to_string(), (now, entries));
    }

    /// Cache đã cũ nhưng còn trong `max_age`: chỉ dùng khi máy gửi không liên lạc được
    pub fn stat_stale(&self, rel: &str, now: Instant, max_age: Duration) -> Option<Value> {
        self.stats
            .get(rel)
            .filter(|(at, _)| now.duration_since(*at) < max_age)
            .map(|(_, v)| v.clone())
    }

    pub fn list_stale(&self, rel: &str, now: Instant, max_age: Duration) -> Option<Vec<Value>> {
        self.lists
            .get(rel)
            .filter(|(at, _)| now.duration_since(*at) < max_age)
            .map(|(_, v)| v.clone())
    }

    pub fn clear(&mut self) {
        self.stats.clear();
        self.lists.clear();
    }

    fn bound(&mut self) {
        if self.stats.len() + self.lists.len() >= META_MAX_ENTRIES {
            self.clear();
        }
    }
}

/// Đường dẫn tương đối của `name` trong `dir` (gốc là chuỗi rỗng)
fn join_rel(dir: &str, name: &str) -> String {
    if dir.is_empty() {
        name.to_string()
    } else {
        format!("{dir}/{name}")
    }
}

pub struct Remote {
    http: Client,
    base: String,
    root: String,
    meta: Mutex<MetaCache>,
    health: Arc<Health>,
}

impl Remote {
    /// `base` là `http://IP:PORT`; `root` là đường dẫn tuyệt đối của project trên máy gửi
    pub fn new(base: &str, root: &str, timeout: Duration) -> Result<Self, String> {
        let http = Client::builder()
            .timeout(timeout)
            .connect_timeout(CONNECT_TIMEOUT)
            .build()
            .map_err(|e| format!("không tạo được client HTTP: {e}"))?;
        Ok(Self {
            http,
            base: base.trim_end_matches('/').to_string(),
            root: root.trim_end_matches('/').to_string(),
            meta: Mutex::new(MetaCache::default()),
            health: Arc::new(Health::default()),
        })
    }

    /// Trạng thái liên lạc của mount này (chia sẻ với watchdog)
    pub fn health(&self) -> Arc<Health> {
        self.health.clone()
    }

    /// Gửi một request. Máy đang bị ngắt thì lỗi ngay; lỗi kết nối thì ghi nhận để các thao tác sau
    /// không chờ timeout lại. Lỗi HTTP (404, 409...) không tính là máy mất kết nối.
    fn send(&self, req: RequestBuilder) -> Result<Response, Errno> {
        if self.health.is_down(Instant::now()) {
            return Err(Errno::EIO);
        }
        match req.send() {
            Ok(resp) => {
                self.health.mark_ok();
                Ok(resp)
            }
            Err(e) => {
                self.health.mark_failed(Instant::now());
                tracing::warn!("fsmount: không gọi được máy gửi: {e}");
                Err(Errno::EIO)
            }
        }
    }

    fn meta(&self) -> MutexGuard<'_, MetaCache> {
        self.meta.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Xóa cache sau mọi thao tác ghi (kể cả khi lỗi: trạng thái trên máy gửi có thể đã đổi một phần)
    fn invalidate(&self) {
        self.meta().clear();
    }

    pub fn with_default_timeout(base: &str, root: &str) -> Result<Self, String> {
        Self::new(base, root, CALL_TIMEOUT)
    }

    /// Đường dẫn tuyệt đối trên máy gửi của một đường dẫn tương đối
    pub fn abs(&self, rel: &str) -> String {
        if rel.is_empty() {
            self.root.clone()
        } else {
            format!("{}/{}", self.root, rel)
        }
    }

    fn url(&self, route: &str) -> String {
        format!("{}{}", self.base, route)
    }

    /// Thuộc tính của một đường dẫn (cùng dạng JSON với `GET /api/fs/stat`). Có cache ngắn hạn.
    pub fn stat(&self, rel: &str) -> Result<Value, Errno> {
        let now = Instant::now();
        let hit = self.meta().stat(rel, now);
        if let Some(value) = hit {
            return Ok(value);
        }
        let req = self
            .http
            .get(self.url("/api/fs/stat"))
            .query(&[("path", self.abs(rel))])
            .timeout(META_CALL_TIMEOUT);
        let resp = match self.send(req) {
            Ok(resp) => resp,
            // Máy gửi không liên lạc được: dùng bản cache cũ còn trong STALE_MAX thay vì lỗi
            Err(e) => return self.meta().stat_stale(rel, now, STALE_MAX).ok_or(e),
        };
        let value = json_of(check(resp)?)?;
        self.meta().put_stat(rel, value.clone(), Instant::now());
        Ok(value)
    }

    /// Danh sách entry của thư mục (`entries` trong `GET /api/fs/list`). Có cache ngắn hạn;
    /// các mục con cũng được lưu thuộc tính để `lookup`/`getattr` sau đó không gọi mạng.
    pub fn list(&self, rel: &str) -> Result<Vec<Value>, Errno> {
        let now = Instant::now();
        let hit = self.meta().list(rel, now);
        if let Some(entries) = hit {
            return Ok(entries);
        }
        let req = self
            .http
            .get(self.url("/api/fs/list"))
            .query(&[("path", self.abs(rel))])
            .timeout(META_CALL_TIMEOUT);
        let resp = match self.send(req) {
            Ok(resp) => resp,
            Err(e) => return self.meta().list_stale(rel, now, STALE_MAX).ok_or(e),
        };
        let body = json_of(check(resp)?)?;
        let entries = body["entries"].as_array().cloned().unwrap_or_default();
        self.meta().put_list(rel, entries.clone(), Instant::now());
        Ok(entries)
    }

    /// Đọc một đoạn file. Trả về dữ liệu và cờ đã chạm cuối file (`X-Fs-Eof`).
    pub fn read(&self, rel: &str, offset: u64, length: u64) -> Result<(Vec<u8>, bool), Errno> {
        let req = self.http.get(self.url("/api/fs/read")).query(&[
            ("path", self.abs(rel)),
            ("offset", offset.to_string()),
            ("length", length.to_string()),
        ]);
        let resp = check(self.send(req)?)?;
        let eof = resp
            .headers()
            .get("X-Fs-Eof")
            .and_then(|v| v.to_str().ok())
            .map(|v| v == "true")
            .unwrap_or(false);
        let data = resp.bytes().map_err(transport_err)?.to_vec();
        Ok((data, eof))
    }

    /// Đọc toàn bộ file
    pub fn read_all(&self, rel: &str) -> Result<Vec<u8>, Errno> {
        let mut out = Vec::new();
        loop {
            let (chunk, eof) = self.read(rel, out.len() as u64, READ_CHUNK)?;
            out.extend_from_slice(&chunk);
            if out.len() > MAX_FILE_BYTES {
                return Err(Errno::EFBIG);
            }
            if eof || chunk.is_empty() {
                return Ok(out);
            }
        }
    }

    /// Chạy một thao tác ghi rồi xóa cache, kể cả khi thao tác lỗi
    fn mutate<T>(&self, op: impl FnOnce() -> Result<T, Errno>) -> Result<T, Errno> {
        let result = op();
        self.invalidate();
        result
    }

    /// Ghi (tạo hoặc thay thế) toàn bộ nội dung file
    pub fn write(&self, rel: &str, data: Vec<u8>) -> Result<(), Errno> {
        self.mutate(|| {
            let req = self
                .http
                .put(self.url("/api/fs/write"))
                .query(&[("path", self.abs(rel))])
                .body(data);
            check(self.send(req)?).map(drop)
        })
    }

    /// Ghi từng đoạn vào file đang có, không gửi lại cả file. `truncate` đặt kích thước trước khi ghi.
    /// Mỗi đoạn là `(offset, dữ liệu)`; khung nhị phân khớp `parse_patch_frames` của máy gửi.
    pub fn patch(
        &self,
        rel: &str,
        truncate: Option<u64>,
        writes: &[(u64, &[u8])],
    ) -> Result<(), Errno> {
        let total: usize = writes.iter().map(|(_, d)| 12 + d.len()).sum();
        let mut body = Vec::with_capacity(total);
        for (off, data) in writes {
            body.extend_from_slice(&off.to_le_bytes());
            body.extend_from_slice(&(data.len() as u32).to_le_bytes());
            body.extend_from_slice(data);
        }
        let mut query = vec![("path", self.abs(rel))];
        if let Some(size) = truncate {
            query.push(("truncate", size.to_string()));
        }
        self.mutate(|| {
            let req = self
                .http
                .put(self.url("/api/fs/patch"))
                .query(&query)
                .body(body);
            check(self.send(req)?).map(drop)
        })
    }

    /// Đẩy các đoạn ghi chờ theo lô (tối đa `PATCH_BATCH` byte mỗi request), giữ nguyên thứ tự ghi.
    /// Lỗi thì trả về lỗi cùng các đoạn chưa gửi để lần sau thử lại.
    pub fn patch_batched(
        &self,
        rel: &str,
        pending: Vec<(u64, Vec<u8>)>,
    ) -> Result<(), (Errno, Vec<(u64, Vec<u8>)>)> {
        let mut start = 0;
        while start < pending.len() {
            let mut end = start;
            let mut bytes = 0usize;
            while end < pending.len()
                && (end == start || bytes + pending[end].1.len() <= PATCH_BATCH)
            {
                bytes += pending[end].1.len();
                end += 1;
            }
            let result = {
                let writes: Vec<(u64, &[u8])> = pending[start..end]
                    .iter()
                    .map(|(off, data)| (*off, data.as_slice()))
                    .collect();
                self.patch(rel, None, &writes)
            };
            if let Err(e) = result {
                return Err((e, pending.into_iter().skip(start).collect()));
            }
            start = end;
        }
        Ok(())
    }

    pub fn mkdir(&self, rel: &str) -> Result<(), Errno> {
        self.post("/api/fs/mkdir", json!({ "path": self.abs(rel) }))
    }

    pub fn delete(&self, rel: &str, recursive: bool) -> Result<(), Errno> {
        self.post(
            "/api/fs/delete",
            json!({ "path": self.abs(rel), "recursive": recursive }),
        )
    }

    pub fn rename(&self, from: &str, to: &str, overwrite: bool) -> Result<(), Errno> {
        self.post(
            "/api/fs/rename",
            json!({ "from": self.abs(from), "to": self.abs(to), "overwrite": overwrite }),
        )
    }

    fn post(&self, route: &str, body: Value) -> Result<(), Errno> {
        self.mutate(|| {
            let req = self.http.post(self.url(route)).json(&body);
            check(self.send(req)?).map(drop)
        })
    }
}

fn transport_err(e: reqwest::Error) -> Errno {
    tracing::warn!("fsmount: không gọi được máy gửi: {e}");
    Errno::EIO
}

fn json_of(resp: Response) -> Result<Value, Errno> {
    resp.json::<Value>().map_err(transport_err)
}

/// Thành công thì trả lại response; lỗi thì đổi mã `code` của máy gửi sang errno
fn check(resp: Response) -> Result<Response, Errno> {
    if resp.status().is_success() {
        return Ok(resp);
    }
    let status = resp.status().as_u16();
    let code = resp
        .json::<Value>()
        .ok()
        .and_then(|v| v["code"].as_str().map(str::to_owned));
    Err(match code {
        Some(code) => errno_for_code(&code),
        None => errno_for_status(status),
    })
}

/// Mã lỗi `code` của `/api/fs/*` (xem `fsops.rs`) → errno
pub fn errno_for_code(code: &str) -> Errno {
    match code {
        "invalid" => Errno::EINVAL,
        "outside_root" => Errno::EACCES,
        "not_found" => Errno::ENOENT,
        "exists" => Errno::EEXIST,
        "not_empty" => Errno::ENOTEMPTY,
        "is_dir" => Errno::EISDIR,
        "not_dir" => Errno::ENOTDIR,
        _ => Errno::EIO,
    }
}

fn errno_for_status(status: u16) -> Errno {
    match status {
        400 => Errno::EINVAL,
        403 => Errno::EACCES,
        404 => Errno::ENOENT,
        409 => Errno::EEXIST,
        _ => Errno::EIO,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn maps_remote_codes_to_errno() {
        assert_eq!(errno_for_code("not_found"), Errno::ENOENT);
        assert_eq!(errno_for_code("not_empty"), Errno::ENOTEMPTY);
        assert_eq!(errno_for_code("is_dir"), Errno::EISDIR);
        assert_eq!(errno_for_code("outside_root"), Errno::EACCES);
        assert_eq!(errno_for_code("cái gì đó lạ"), Errno::EIO);
    }

    #[test]
    fn meta_cache_hits_within_ttl_and_expires_after() {
        let mut cache = MetaCache::default();
        let t0 = Instant::now();
        cache.put_stat("a.txt", json!({"isDir": false, "size": 3}), t0);
        assert_eq!(cache.stat("a.txt", t0).unwrap()["size"], json!(3));
        let later = t0 + META_TTL + Duration::from_millis(1);
        assert!(cache.stat("a.txt", later).is_none());
    }

    #[test]
    fn listing_primes_child_stats_under_joined_paths() {
        let mut cache = MetaCache::default();
        let t0 = Instant::now();
        let entries = vec![json!({"name": "main.dart", "isDir": false, "size": 10})];
        cache.put_list("lib", entries, t0);
        assert_eq!(cache.list("lib", t0).map(|v| v.len()), Some(1));
        assert_eq!(cache.stat("lib/main.dart", t0).unwrap()["size"], json!(10));
        // Thư mục gốc: tên không có tiền tố
        cache.put_list("", vec![json!({"name": "README.md"})], t0);
        assert!(cache.stat("README.md", t0).is_some());
    }

    #[test]
    fn clear_drops_every_entry() {
        let mut cache = MetaCache::default();
        let t0 = Instant::now();
        cache.put_stat("x", json!({}), t0);
        cache.put_list("d", vec![json!({"name": "y"})], t0);
        cache.clear();
        assert!(cache.stat("x", t0).is_none());
        assert!(cache.list("d", t0).is_none());
        assert!(cache.stat("d/y", t0).is_none());
    }

    #[test]
    fn stale_cache_serves_expired_entries_only_within_limit() {
        let mut cache = MetaCache::default();
        let t0 = Instant::now();
        cache.put_stat("a.txt", json!({"size": 7}), t0);
        let later = t0 + META_TTL + Duration::from_secs(1);
        assert!(cache.stat("a.txt", later).is_none());
        assert_eq!(
            cache.stat_stale("a.txt", later, STALE_MAX).unwrap()["size"],
            json!(7)
        );
        let too_old = t0 + STALE_MAX + Duration::from_secs(1);
        assert!(cache.stat_stale("a.txt", too_old, STALE_MAX).is_none());
    }

    #[test]
    fn joins_relative_paths_under_the_remote_root() {
        let r = Remote::with_default_timeout("http://10.0.0.2:8787/", "/home/john/p/").unwrap();
        assert_eq!(r.abs(""), "/home/john/p");
        assert_eq!(r.abs("lib/main.dart"), "/home/john/p/lib/main.dart");
        assert_eq!(r.url("/api/fs/stat"), "http://10.0.0.2:8787/api/fs/stat");
    }
}
