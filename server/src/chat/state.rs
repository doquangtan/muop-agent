use super::*;
use crate::socket::{conversation_room, legacy_bridge_room};
use std::sync::Weak;

/// Một số callback (job gộp token) đã chạy trên luồng blocking riêng, ngoài runtime.
fn blocking(job: impl FnOnce() + Send + 'static) {
    if let Ok(runtime) = tokio::runtime::Handle::try_current() {
        runtime.spawn_blocking(job);
    } else {
        job();
    }
}

type RootLocks = Arc<Mutex<HashMap<String, Weak<Mutex<()>>>>>;

fn stream_frame(root: &str, stream: &ChatTurnStreamState, seq: u64) -> Value {
    json!({
        "rootId": root,
        "turnId": stream.started_at,
        "streamSeq": seq,
        "stream": stream,
    })
}

/// Khoảng tối thiểu giữa hai lần phát `conversation:stream` của cùng một lượt
pub(super) const STREAM_EMIT_INTERVAL: Duration = Duration::from_millis(120);

#[derive(Default)]
pub(super) struct StreamThrottle {
    pub(super) last: Option<Instant>,
    pub(super) trailing: bool,
}

pub(super) static STREAM_THROTTLE: std::sync::OnceLock<Mutex<HashMap<String, StreamThrottle>>> =
    std::sync::OnceLock::new();

pub(super) fn stream_throttle() -> &'static Mutex<HashMap<String, StreamThrottle>> {
    STREAM_THROTTLE.get_or_init(|| Mutex::new(HashMap::new()))
}

#[derive(Clone)]
pub struct AppState {
    pub io: SocketIo,
    stream_seq: Arc<Mutex<u64>>,
    root_locks: RootLocks,
    pub(crate) interaction_lock: Arc<Mutex<()>>,
    pub active_streams: Arc<Mutex<HashMap<String, ChatTurnStreamState>>>,
    pub running_pids: Arc<Mutex<HashMap<String, u32>>>,
    /// Lượt đang chạy được nhận lại sau khi server khởi động lại: key = conversation_id, value = pid
    /// value = (pid, thời điểm bắt đầu của tiến trình) để nhận diện đúng tiến trình
    pub adopted_turns: Arc<Mutex<HashMap<String, (u32, u64)>>>,
    /// Bản quota đã phát gần nhất (JSON) để chỉ phát `quotas:update` khi có thay đổi
    pub last_quotas_json: Arc<Mutex<String>>,
    /// Câu hỏi từ AI: key = conversation_id, value = danh sách câu hỏi
    pub ai_questions: Arc<Mutex<HashMap<String, Vec<crate::models::AIQuestion>>>>,
    /// Kênh tới tiến trình Claude đang chạy, theo conversation (nhận đáp án cho câu hỏi đang chờ)
    pub claude_channels: ClaudeChannels,
    /// Quay màn hình và phát luồng về app (bật bằng checkbox trên tray)
    pub screen: Arc<crate::screen::ScreenManager>,
    /// Bảo vệ Lớp 3 & Lớp 4: 6 số OTP cục bộ, `Key_X`, `trusted_devices.json`, xác minh chữ ký Ed25519
    pub local_auth: crate::local_auth::LocalAuthManager,
    /// Reverse Tunnel WSS + Yamux từ máy local lên `muop-agent-proxy`
    pub proxy_tunnel: crate::proxy_tunnel::ProxyTunnelManager,
}

impl AppState {
    pub fn new(io: SocketIo) -> Self {
        let screen = crate::screen::ScreenManager::new(io.clone());
        let data_dir = crate::infra::paths::app_data_dir();
        let local_auth = crate::local_auth::LocalAuthManager::new(io.clone(), data_dir.clone());
        let proxy_tunnel =
            crate::proxy_tunnel::ProxyTunnelManager::new_with_io(io.clone(), data_dir);
        Self {
            io,
            stream_seq: Arc::default(),
            root_locks: Arc::default(),
            interaction_lock: Arc::default(),
            screen,
            local_auth,
            proxy_tunnel,
            active_streams: Arc::new(Mutex::new(HashMap::new())),
            running_pids: Arc::new(Mutex::new(HashMap::new())),
            adopted_turns: Arc::new(Mutex::new(HashMap::new())),
            last_quotas_json: Arc::new(Mutex::new(String::new())),
            ai_questions: Arc::new(Mutex::new(HashMap::new())),
            claude_channels: Arc::new(std::sync::Mutex::new(HashMap::new())),
        }
    }

    pub fn broadcast_stream_state(&self, state: &ChatTurnStreamState) {
        let st = self.clone();
        let cid = state.conversation_id.clone();
        let turn = state.started_at.clone();
        let running = state.is_running;
        blocking(move || st.route_stream(&cid, &turn, running, None));
    }

    /// reconcile_adopted_turns đã gỡ stream khỏi map trước khi trả về.
    pub(crate) fn finish_recovered_stream(&self, mut stream: ChatTurnStreamState) {
        stream.is_running = false;
        stream.active_step_type = "done".to_owned();
        self.route_stream(
            &stream.conversation_id,
            &stream.started_at,
            false,
            Some(&stream),
        );
    }

    fn route_stream(
        &self,
        cid: &str,
        turn: &str,
        running: bool,
        recovered: Option<&ChatTurnStreamState>,
    ) {
        let Some(root) = crate::socket::readable_root(cid) else {
            return;
        };
        let member = super::thread::root_of(cid);
        let child = if crate::delegation::is_delegated_child(cid) {
            Some(cid)
        } else if member != cid && crate::delegation::is_delegated_child(&member) {
            Some(member.as_str())
        } else {
            None
        };
        let task = match child {
            Some(id) => match crate::infra::store::delegated_task_by_child(id) {
                Some(row) => Some(row.task_id),
                None => return, // Đã biết là con nhưng worker chưa ghi xong, tuyệt đối không phát như cha.
            },
            None => None,
        };
        // Chốt số thứ tự và phát trong cùng khóa. Đọc lại bản mới nhất sau khi
        // tra DB để job gộp token chạy trễ không thể mở lại lượt đã kết thúc.
        let mut seq = self.stream_seq.lock().unwrap_or_else(|e| e.into_inner());
        let Some(mut stream) = self.active_streams.lock().ok().and_then(|map| {
            map.get(cid)
                .or(recovered)
                .filter(|s| s.started_at == turn && s.is_running == running)
                .cloned()
        }) else {
            return;
        };
        *seq += 1;
        if let Some(task) = task {
            crate::delegation::emit_child_stream(self, &root, &task, &stream, *seq);
            return;
        }
        stream.conversation_id = root.clone();
        if let Some(ns) = self.io.of("/") {
            let _ = ns
                .to(conversation_room(&root))
                .emit("conversation:stream", stream_frame(&root, &stream, *seq));
            let _ = self
                .io
                .to(legacy_bridge_room(&root))
                .emit("chat:stream", &stream);
        }
    }

    /// Phát `conversation:stream` của một lượt đang stream, giới hạn tần suất.
    /// Mỗi token không còn gửi một event (vốn kèm toàn bộ văn bản đã tích lũy):
    /// tối đa một event mỗi `STREAM_EMIT_INTERVAL`, phần còn lại được gom vào một lần phát muộn
    /// với trạng thái mới nhất. Lượt đã kết thúc thì không phát lại.
    pub fn broadcast_stream_throttled(&self, cid: &str) {
        let now = Instant::now();
        let wait = {
            let mut map = match stream_throttle().lock() {
                Ok(m) => m,
                Err(_) => return,
            };
            let entry = map.entry(cid.to_string()).or_default();
            match entry.last {
                Some(last) if now.duration_since(last) < STREAM_EMIT_INTERVAL => {
                    if entry.trailing {
                        return;
                    }
                    entry.trailing = true;
                    Some(STREAM_EMIT_INTERVAL - now.duration_since(last))
                }
                _ => {
                    entry.last = Some(now);
                    None
                }
            }
        };
        match wait {
            None => self.emit_latest_stream(cid),
            Some(delay) => {
                let st = self.clone();
                let cid = cid.to_string();
                let key = format!("stream:{cid}");
                crate::infra::jobs::submit_after(key, delay, move || {
                    if let Ok(mut map) = stream_throttle().lock() {
                        if let Some(entry) = map.get_mut(&cid) {
                            entry.trailing = false;
                            entry.last = Some(Instant::now());
                        }
                    }
                    st.emit_latest_stream(&cid);
                });
            }
        }
    }

    /// Phát trạng thái mới nhất của lượt; bỏ qua nếu lượt đã kết thúc hoặc đã bị xoá
    pub(super) fn emit_latest_stream(&self, cid: &str) {
        let latest = match self.active_streams.lock() {
            Ok(streams) => streams.get(cid).cloned(),
            Err(_) => None,
        };
        if let Some(state) = latest.filter(|s| s.is_running) {
            self.broadcast_stream_state(&state);
        }
    }

    /// Dựng và phát tuần tự theo root, kể cả khi session_watch và lượt chat
    /// cùng cập nhật. Không giữ khóa của root khác khi quét transcript.
    pub fn broadcast_session_update(&self, session_id: &str) {
        if session_id.is_empty() {
            return;
        }
        let st = self.clone();
        let cid = session_id.to_owned();
        blocking(move || {
            let root = crate::conversation_sync::root_id(&cid);
            st.publish_root(&root);
        });
    }

    /// Gọi từ spawn_blocking của watcher hoặc broadcast_session_update.
    pub(crate) fn publish_root(&self, root: &str) {
        if root.is_empty() {
            return;
        }
        let lock = {
            let mut locks = self.root_locks.lock().unwrap_or_else(|e| e.into_inner());
            locks.retain(|_, v| v.strong_count() > 0);
            let lock = locks.get(root).and_then(Weak::upgrade).unwrap_or_default();
            locks.insert(root.to_owned(), Arc::downgrade(&lock));
            lock
        };
        let _guard = lock.lock().unwrap_or_else(|e| e.into_inner());
        if crate::infra::store::hidden_conversation_ids().contains(root)
            || crate::delegation::is_delegated_child(root)
        {
            return;
        }
        let mut streams = self
            .active_streams
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        streams.extend(crate::bridge::active_peer_streams());
        let Some(session) = super::thread::session_view(root, &streams) else {
            return;
        };
        let session = crate::bridge::enrich_local_session_cached(session);
        if session.id != root
            || crate::infra::store::hidden_project_names().contains(&session.project_name)
        {
            return;
        }
        crate::conversation_sync::publish(self, &session);
        if let Some(ns) = self.io.of("/") {
            let summaries = scanner::summarize_sessions(
                std::slice::from_ref(&session),
                &super::thread::root_streams(&streams),
            );
            if let Some(summary) = summaries.first() {
                let _ = ns.emit("session:summary", summary);
            }
            let _ = self
                .io
                .to(legacy_bridge_room(root))
                .emit("session:update", &session);
        }
    }

    /// Các handler REST cũ vẫn gọi ngay sau broadcast_session_update.
    /// filesTouched đã nằm trong metadata của conversation:update ở cùng cursor.
    pub fn emit_session_files_to_room(&self, _session_id: &str) {}

    /// Gửi dữ liệu phụ về cùng root với lịch sử chat. Mảng phải bọc
    /// thêm một cấp để Socket.IO giữ nó trong một đối số, kể cả khi rỗng.
    pub(crate) fn emit_interaction_update<T: serde::Serialize + 'static>(
        &self,
        cid: &str,
        event: &'static str,
        load: fn() -> Vec<T>,
    ) {
        let cid = cid.to_owned();
        let st = self.clone();
        blocking(move || {
            let Some(root) = crate::socket::readable_root(&cid) else {
                return;
            };
            let Some(ns) = st.io.of("/") else { return };
            let _guard = st
                .interaction_lock
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            let items = interaction_items(&root, load());
            let _ = ns.to(conversation_room(&root)).emit(event, (items,));
        });
    }

    pub(crate) fn emit_to_conversation(&self, cid: &str, event: &'static str, data: Value) {
        let io = self.io.clone();
        let cid = cid.to_owned();
        blocking(move || {
            if let Some(root) = crate::socket::readable_root(&cid) {
                if let Some(ns) = io.of("/") {
                    let _ = ns.to(conversation_room(&root)).emit(event, data);
                }
            }
        });
    }

    /// Phát lại danh sách conversation và project sau khi xóa/ẩn (đồng bộ nhiều máy và tab)
    pub fn broadcast_lists_after_change(&self) {
        let streams = self
            .active_streams
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        let sessions = scanner::scan_all_sessions(&streams, None, 500);
        let summaries =
            scanner::summarize_sessions(&sessions, &super::thread::root_streams(&streams));
        let projects = scanner::discover_projects(&sessions);
        if let Some(ns) = self.io.of("/") {
            // Danh sách chỉ có 500 phiên, không suy ra xóa từ việc thiếu trong trang.
            let watched: std::collections::HashSet<_> = self
                .io
                .sockets()
                .unwrap_or_default()
                .into_iter()
                .flat_map(|s| s.rooms().unwrap_or_default())
                .filter_map(|room| room.strip_prefix("conversation:").map(str::to_owned))
                .collect();
            for id in watched {
                if crate::socket::readable_root(&id).is_none() {
                    crate::socket::remove_conversation(&self.io, &id);
                }
            }
            let _ = ns.emit(
                "sessions:list",
                &serde_json::json!({ "sessions": summaries }),
            );
        }
        if let (Some(ns), Ok(val)) = (self.io.of("/"), serde_json::to_value(&projects)) {
            let _ = ns.emit("projects:update", &val);
        }
    }

    /// Phát event cập nhật danh sách projects khi có thay đổi
    pub fn broadcast_projects_update(&self) {
        let streams = self
            .active_streams
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        let sessions = scanner::scan_all_sessions(&streams, None, 500);
        let projects = scanner::discover_projects(&sessions);
        if let Ok(val) = serde_json::to_value(&projects) {
            if let Some(ns) = self.io.of("/") {
                let _ = ns.emit("projects:update", &val);
            }
        }
    }

    /// Lấy quota/limit mới nhất (Antigravity + Claude Code) và chỉ phát `quotas:update` nếu thay đổi.
    /// Payload giống `GET /api/quota`. Hàm có I/O đồng bộ (daemon TCP, curl) nên phải được gọi trong `spawn_blocking`.
    /// Trả về `true` nếu đã phát event.
    pub fn broadcast_quotas_update(&self, force: bool) -> bool {
        let quotas = scanner::quota_snapshot(false);
        let val = match serde_json::to_value(&quotas) {
            Ok(v) => v,
            Err(_) => return false,
        };
        let serialized = val.to_string();
        if let Ok(mut last) = self.last_quotas_json.lock() {
            if !force && *last == serialized {
                return false;
            }
            *last = serialized;
        }
        if let Some(ns) = self.io.of("/") {
            let _ = ns.emit("quotas:update", &val);
        }
        true
    }

    /// Chạy `broadcast_quotas_update` ở thread blocking (an toàn khi gọi từ async context)
    pub fn spawn_quotas_update(&self, invalidate_cache: bool, force: bool) {
        let st = self.clone();
        tokio::task::spawn_blocking(move || {
            if invalidate_cache {
                scanner::invalidate_quota_cache();
            }
            st.broadcast_quotas_update(force);
        });
    }
}

pub(crate) fn interaction_items<T: serde::Serialize>(root: &str, items: Vec<T>) -> Vec<Value> {
    items
        .into_iter()
        .filter_map(|item| serde_json::to_value(item).ok())
        .filter(|item| {
            item["conversationId"]
                .as_str()
                .is_some_and(|id| id == root || crate::conversation_sync::root_id(id) == root)
        })
        .collect()
}
