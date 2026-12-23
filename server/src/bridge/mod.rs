//! Bridge: server máy B kết nối tới server máy A (Socket.IO) để
//! - gửi lệnh tới agent đang chạy trên A (`chat:send`, `chat:stop`),
//! - trả lời câu hỏi / duyệt plan của agent trên A (REST của A),
//! - nhận tóm tắt conversation của A (`session:summary`) và các sự kiện toàn cục khác, chuyển tiếp cho
//!   client của B dưới tên `bridge:<sự kiện>`,
//! - đăng ký room `conversation:<root>` trên A (`conversation:watch`, một kết nối mỗi conversation) cho
//!   những conversation đang có người xem trên B, rồi gộp thay đổi và stream vào room của root cục bộ.
//!   Mất kết nối thì đăng ký lại từ mốc đã áp dụng để bù phần thiếu.
//!
//! Đọc file của A thì B gọi thẳng REST `/api/files/*`, `/api/git/*` của A; bridge không proxy phần đó.
//! Địa chỉ máy A lưu trong `app_settings` (khoá `bridge_peer_url`).

mod client;
pub mod continuation;
mod protocol;
pub(crate) mod verify;

pub use continuation::{
    active_peer_streams, commit_peer_delta, continue_chat, enrich_local_session_cached,
    enrich_local_session_live, is_peer_stream_running, linked_peer_ids, take_peer_delta_for_local,
    BridgeContinueRequest, PeerDelta,
};

use crate::chat::AppState;
use crate::infra::store;
use crate::scanner;
use client::SessionEnd;
use serde::Serialize;
use serde_json::{json, Value};
use socketioxide::SocketIo;
use std::collections::{HashMap, HashSet};
use std::sync::{Mutex, OnceLock};
use std::time::Duration;
use tokio::sync::{broadcast, mpsc, oneshot, watch};

const SETTING_KEY: &str = "bridge_peer_url";
const ACK_TIMEOUT: Duration = Duration::from_secs(30);
const HTTP_TIMEOUT: Duration = Duration::from_secs(15);
const RECONNECT_MIN: Duration = Duration::from_secs(1);
const RECONNECT_MAX: Duration = Duration::from_secs(30);

/// Sự kiện toàn cục của máy A mà B nhận. Chi tiết conversation (`conversation:update`,
/// `conversation:stream`) chỉ đến qua phiên watch của từng room, không qua kênh này. `chat:stream` và
/// `session:update` chỉ còn để đọc máy A bản cũ chưa có giao thức room. Bỏ `sessions:list`, `meta:update`
/// vì payload rất lớn (hàng trăm KB) và B có thể tự yêu cầu khi cần.
const FORWARDED_EVENTS: &[&str] = &[
    "session:summary",
    "chat:stream",
    "session:update",
    "ai-question:answered",
    "retry:update",
    "quotas:update",
    "fsmount:update",
];

#[derive(Debug, Clone)]
pub(crate) struct PeerEvent {
    pub name: String,
    pub data: Value,
}

pub(crate) enum Command {
    Emit {
        name: String,
        payload: Value,
        reply: oneshot::Sender<Result<Value, String>>,
    },
}

#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PeerStatus {
    /// Địa chỉ máy A đã lưu (rỗng nếu chưa cấu hình)
    pub url: String,
    pub connected: bool,
    /// Lỗi của lần kết nối gần nhất (rỗng khi đang kết nối tốt)
    pub error: String,
}

struct Bridge {
    io: SocketIo,
    state: AppState,
    rt: tokio::runtime::Handle,
    /// Địa chỉ máy A hiện tại; rỗng nghĩa là không kết nối
    url_tx: watch::Sender<String>,
    cmd_tx: mpsc::UnboundedSender<Command>,
    events: broadcast::Sender<PeerEvent>,
    status: Mutex<PeerStatus>,
}

static BRIDGE: OnceLock<Bridge> = OnceLock::new();

fn bridge() -> Option<&'static Bridge> {
    BRIDGE.get()
}

/// Khởi động bridge: nạp địa chỉ máy A đã lưu và chạy vòng kết nối nền.
pub fn start(io: SocketIo, state: AppState) {
    let saved = store::get_app_setting(SETTING_KEY).unwrap_or_default();
    let (url_tx, url_rx) = watch::channel(saved.clone());
    let (cmd_tx, cmd_rx) = mpsc::unbounded_channel();
    let (events, _) = broadcast::channel(512);
    let bridge = Bridge {
        io,
        state,
        rt: tokio::runtime::Handle::current(),
        url_tx,
        cmd_tx,
        events,
        status: Mutex::new(PeerStatus {
            url: saved,
            connected: false,
            error: String::new(),
        }),
    };
    if BRIDGE.set(bridge).is_err() {
        return;
    }
    let b = bridge_ref();
    tokio::spawn(run_loop(url_rx, cmd_rx));
    tokio::spawn(forward_events(b.events.subscribe()));
}

fn bridge_ref() -> &'static Bridge {
    BRIDGE.get().expect("bridge chưa khởi động")
}

/// Vòng kết nối: giữ một phiên tới máy A, tự kết nối lại với backoff khi mất kết nối.
async fn run_loop(
    mut url_rx: watch::Receiver<String>,
    mut cmd_rx: mpsc::UnboundedReceiver<Command>,
) {
    let b = bridge_ref();
    let mut backoff = RECONNECT_MIN;
    loop {
        let url = url_rx.borrow_and_update().clone();
        if url.is_empty() {
            update_status(b, |s| {
                s.connected = false;
                s.error.clear();
            });
            if url_rx.changed().await.is_err() {
                return;
            }
            backoff = RECONNECT_MIN;
            continue;
        }

        let end = client::run_session(b, &url, &mut url_rx, &mut cmd_rx).await;
        update_status(b, |s| s.connected = false);
        match end {
            SessionEnd::UrlChanged => backoff = RECONNECT_MIN,
            SessionEnd::Closed(why) => {
                tracing::warn!("bridge: {why}");
                update_status(b, |s| s.error = why);
                tokio::select! {
                    _ = tokio::time::sleep(backoff) => {}
                    _ = url_rx.changed() => {
                        backoff = RECONNECT_MIN;
                        continue;
                    }
                }
                backoff = (backoff * 2).min(RECONNECT_MAX);
            }
        }
    }
}

/// Đổi trạng thái và phát `bridge:status` cho client của B.
fn update_status(b: &Bridge, change: impl FnOnce(&mut PeerStatus)) {
    let snapshot = {
        let mut status = b.status.lock().unwrap_or_else(|e| e.into_inner());
        change(&mut status);
        status.clone()
    };
    if let Some(ns) = b.io.of("/") {
        let _ = ns.emit("bridge:status", &snapshot);
    }
}

/// Thời gian chờ trước khi quyết định chuyển tiếp tóm tắt của một conversation máy phụ chưa liên kết.
/// Lượt tiếp tục vừa bắt đầu: máy phụ phát event trước khi máy chính nhận ack và lưu liên kết
/// (đã đo: chênh ~50 ms). Nếu chuyển tiếp ngay, client hiện thêm một conversation trùng với conversation
/// cục bộ cho tới khi tải lại.
const LINK_GRACE: Duration = Duration::from_secs(5);

fn io_emit(event: &str, data: &Value) {
    if let Some(ns) = bridge().and_then(|b| b.io.of("/")) {
        let _ = ns.emit(event.to_owned(), data);
    }
}

fn room_emit(room: String, event: &str, data: &Value) {
    if let Some(ns) = bridge().and_then(|b| b.io.of("/")) {
        let _ = ns.to(room).emit(event.to_owned(), data);
    }
}

/// Room trên B của những socket đang xem trực tiếp một conversation của máy phụ (chưa liên kết)
pub(crate) fn native_room(peer_cid: &str) -> String {
    format!("bridge-peer:{peer_cid}")
}

/// Chuyển tiếp tóm tắt của conversation máy phụ chưa liên kết sau `LINK_GRACE`. Nếu trong lúc chờ đã có
/// liên kết thì làm mới conversation cục bộ thay vì chuyển tiếp conversation máy phụ thô.
async fn forward_unlinked_summary_later(data: Value) {
    tokio::time::sleep(LINK_GRACE).await;
    let linked = data
        .get("id")
        .and_then(Value::as_str)
        .and_then(store::find_local_by_peer_conversation);
    if let Some(row) = linked {
        schedule_refresh(row.local_conversation_id);
        return;
    }
    // Conversation máy phụ chạy cho một project của máy này: chuyển về project đó; còn lại bỏ
    let Some(mapped) = map_peer_session(&data) else {
        return;
    };
    io_emit("bridge:session:summary", &mapped);
}

fn on_peer_summary(data: Value) {
    let Some(peer_cid) = data.get("id").and_then(Value::as_str) else {
        return;
    };
    if let Some(row) = store::find_local_by_peer_conversation(peer_cid) {
        let running = data
            .get("isRunning")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        if !running {
            continuation::settle_peer_stream(&row.local_conversation_id);
        }
        schedule_refresh(row.local_conversation_id);
        return;
    }
    // Chưa liên kết: có thể là lượt tiếp tục vừa bắt đầu, và event đến trước khi
    // `continue_chat` nhận ack và lưu liên kết. Chờ rồi kiểm tra lại.
    tokio::spawn(forward_unlinked_summary_later(data));
}

/// Máy A bản cũ (chưa có giao thức room) vẫn phát `chat:stream` vào socket này: đưa vào room của root cục bộ.
fn on_legacy_stream(data: &Value) {
    if let Some(remapped) = continuation::remap_peer_stream_event(data) {
        emit_local_stream(&remapped, remapped["startedAt"].clone(), json!(0));
        if remapped.get("isRunning") == Some(&json!(false)) {
            if let Some(local) = remapped["conversationId"].as_str() {
                schedule_refresh(local.to_owned());
            }
        }
    }
}

/// Máy A bản cũ phát `session:update` đầy đủ: cập nhật bản sao và công bố conversation cục bộ đã gộp.
fn on_legacy_session(data: Value) {
    let Some(peer_cid) = data.get("id").and_then(Value::as_str).map(str::to_owned) else {
        return;
    };
    if let Some(row) = store::find_local_by_peer_conversation(&peer_cid) {
        let cached = map_peer_session(&data).unwrap_or_else(|| data.clone());
        if let Ok(json) = serde_json::to_string(&cached) {
            let updated_at = cached
                .get("updatedAt")
                .and_then(Value::as_str)
                .unwrap_or(&row.updated_at)
                .to_string();
            store::update_bridge_continuation_cache(&peer_cid, &json, &updated_at);
        }
        publish_local(row.local_conversation_id);
        return;
    }
    tokio::spawn(async move {
        tokio::time::sleep(LINK_GRACE).await;
        if store::find_local_by_peer_conversation(&peer_cid).is_some() {
            return;
        }
        let Some(mapped) = map_peer_session(&data) else {
            return;
        };
        if let Ok(session) = serde_json::from_value::<crate::models::ConversationSession>(mapped) {
            if let Some(summary) = scanner::summarize_sessions(&[session], &HashMap::new()).first()
            {
                if let Ok(value) = serde_json::to_value(summary) {
                    io_emit("bridge:session:summary", &value);
                }
            }
        }
    });
}

async fn forward_events(mut rx: broadcast::Receiver<PeerEvent>) {
    loop {
        match rx.recv().await {
            Ok(ev) if FORWARDED_EVENTS.contains(&ev.name.as_str()) => match ev.name.as_str() {
                "session:summary" => on_peer_summary(ev.data),
                "chat:stream" => on_legacy_stream(&ev.data),
                "session:update" => on_legacy_session(ev.data),
                name => io_emit(&format!("bridge:{name}"), &ev.data),
            },
            Ok(_) => {}
            Err(broadcast::error::RecvError::Lagged(n)) => {
                tracing::warn!("bridge: bỏ {n} sự kiện do chậm");
            }
            Err(broadcast::error::RecvError::Closed) => return,
        }
    }
}

/// Phát stream của lượt chạy trên máy phụ vào room của root cục bộ. `stream.conversationId` đã được
/// đổi về id cục bộ; frame mang id root để client chỉ nhận khi đang xem đúng root.
fn emit_local_stream(stream: &Value, turn_id: Value, seq: Value) {
    let Some(local) = stream["conversationId"].as_str() else {
        return;
    };
    let root = crate::conversation_sync::root_id(local);
    if root.is_empty() {
        return;
    }
    let mut stream = stream.clone();
    stream["conversationId"] = json!(root);
    let frame = json!({"rootId": root, "turnId": turn_id, "streamSeq": seq, "stream": stream});
    room_emit(
        crate::socket::conversation_room(&root),
        "conversation:stream",
        &frame,
    );
}

/// Công bố conversation cục bộ đã gộp (room của root + tóm tắt cho sidebar) bằng bản sao đang có.
fn publish_local(local_cid: String) {
    let st = bridge_ref().state.clone();
    bridge_ref().rt.spawn_blocking(move || {
        let root = crate::conversation_sync::root_id(&local_cid);
        st.publish_root(&root);
    });
}

static REFRESHING: OnceLock<Mutex<HashMap<String, bool>>> = OnceLock::new();

/// Lấy lại bản sao các conversation máy phụ của `local_cid` rồi công bố. Nhiều yêu cầu đến dồn dập (mỗi
/// token) gộp thành một vòng chạy nối tiếp: yêu cầu đến khi đang chạy chỉ đánh dấu cần chạy lại.
fn schedule_refresh(local_cid: String) {
    let Some(b) = bridge() else { return };
    {
        let mut map = REFRESHING
            .get_or_init(Default::default)
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if let Some(dirty) = map.get_mut(&local_cid) {
            *dirty = true;
            return;
        }
        map.insert(local_cid.clone(), false);
    }
    b.rt.spawn(async move {
        loop {
            refresh_local(&local_cid).await;
            let mut map = REFRESHING
                .get_or_init(Default::default)
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            match map.get_mut(&local_cid) {
                Some(dirty) if *dirty => *dirty = false,
                _ => {
                    map.remove(&local_cid);
                    return;
                }
            }
        }
    });
}

async fn refresh_local(local_cid: &str) {
    let rows = tokio::task::spawn_blocking({
        let id = local_cid.to_owned();
        move || store::list_bridge_continuations_for_local(&id)
    })
    .await
    .unwrap_or_default();
    for row in &rows {
        let _ = continuation::fetch_or_cached_peer_session(row, true).await;
    }
    let st = bridge_ref().state.clone();
    let id = local_cid.to_owned();
    let _ = tokio::task::spawn_blocking(move || {
        let root = crate::conversation_sync::root_id(&id);
        st.publish_root(&root);
    })
    .await;
}

// ---------------------------------------------------------------------------------------------
// Đăng ký room bên máy phụ

/// (địa chỉ máy phụ, id conversation trên máy phụ): id có thể trùng giữa hai máy nên luôn đi kèm địa chỉ
type Target = (String, String);

struct WatchEntry {
    refs: usize,
    stop: watch::Sender<bool>,
}

#[derive(Default)]
struct Registry {
    /// Người xem trên B: khóa (socket) → (root cục bộ hoặc id máy phụ, các phiên watch cần giữ)
    views: HashMap<String, (String, HashSet<Target>)>,
    entries: HashMap<Target, WatchEntry>,
}

static REGISTRY: OnceLock<Mutex<Registry>> = OnceLock::new();
static CURSORS: OnceLock<Mutex<HashMap<Target, String>>> = OnceLock::new();

fn registry() -> std::sync::MutexGuard<'static, Registry> {
    REGISTRY
        .get_or_init(Default::default)
        .lock()
        .unwrap_or_else(|e| e.into_inner())
}

/// Mốc đã áp dụng gần nhất của một room máy phụ (chỉ trong bộ nhớ). Có mốc thì lần đăng ký sau nhận phần
/// thay đổi thay vì tải lại.
pub(crate) fn watch_cursor(url: &str, peer_cid: &str) -> Option<String> {
    CURSORS
        .get_or_init(Default::default)
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(&(url.to_owned(), peer_cid.to_owned()))
        .cloned()
}

pub(crate) fn set_watch_cursor(url: &str, peer_cid: &str, cursor: &str) {
    let mut map = CURSORS
        .get_or_init(Default::default)
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    if map.len() >= 512 {
        map.clear();
    }
    map.insert((url.to_owned(), peer_cid.to_owned()), cursor.to_owned());
}

fn acquire(b: &'static Bridge, reg: &mut Registry, target: &Target) {
    if let Some(entry) = reg.entries.get_mut(target) {
        entry.refs += 1;
        return;
    }
    let (stop, stop_rx) = watch::channel(false);
    reg.entries
        .insert(target.clone(), WatchEntry { refs: 1, stop });
    b.rt.spawn(client::run_watch(
        target.0.clone(),
        target.1.clone(),
        stop_rx,
        b.url_tx.subscribe(),
    ));
}

fn release(reg: &mut Registry, target: &Target) {
    let Some(entry) = reg.entries.get_mut(target) else {
        return;
    };
    entry.refs = entry.refs.saturating_sub(1);
    if entry.refs == 0 {
        let _ = entry.stop.send(true);
        reg.entries.remove(target);
    }
}

fn apply_view(key: &str, owner: Option<&str>, targets: HashSet<Target>) {
    let Some(b) = bridge() else { return };
    let mut reg = registry();
    let old = reg
        .views
        .remove(key)
        .map(|(_, targets)| targets)
        .unwrap_or_default();
    for target in targets.difference(&old) {
        acquire(b, &mut reg, target);
    }
    for target in old.difference(&targets) {
        release(&mut reg, target);
    }
    if let Some(owner) = owner {
        reg.views
            .insert(key.to_owned(), (owner.to_owned(), targets));
    }
}

/// Các room máy phụ cần giữ cho một root cục bộ: conversation máy phụ đã liên kết với root, cùng địa chỉ
/// máy phụ đang cấu hình.
fn peer_targets(root: &str) -> HashSet<Target> {
    let url = status().url;
    if url.is_empty() {
        return HashSet::new();
    }
    store::list_all_bridge_continuations()
        .into_iter()
        .filter(|r| {
            r.peer_url == url && crate::conversation_sync::root_id(&r.local_conversation_id) == root
        })
        .map(|r| (url.clone(), r.peer_conversation_id))
        .collect()
}

/// Một ChatView (khóa = socket) vừa vào room của `root`: đăng ký các room tương ứng bên máy phụ. Hàm đồng
/// bộ (đọc SQLite), gọi từ luồng blocking.
pub fn view_attach(key: &str, root: &str) {
    if bridge().is_none() {
        return;
    }
    apply_view(key, Some(root), peer_targets(root));
}

/// ChatView rời root: bỏ đăng ký của chat. Room máy phụ chỉ đóng khi người xem cuối rời đi.
pub fn view_detach_chat(key: &str) {
    if bridge().is_some() {
        apply_view(key, None, HashSet::new());
    }
}

/// Socket ngắt kết nối: bỏ cả đăng ký chat lẫn đăng ký xem trực tiếp máy phụ.
pub fn view_detach(key: &str) {
    view_detach_chat(key);
    native_detach(key);
}

/// Socket xem trực tiếp một conversation của máy phụ chưa liên kết (`bridge:watch`). Trả tên room trên B
/// nhận `bridge:conversation:{update,stream,resync,gone}`.
pub fn native_attach(key: &str, peer_cid: &str) -> Result<String, String> {
    bridge().ok_or("bridge chưa khởi động")?;
    let url = status().url;
    let id = peer_cid.trim();
    if url.is_empty() {
        return Err("chưa cấu hình địa chỉ máy A".into());
    }
    if id.is_empty() || id.len() > 512 || id.contains(['/', '\\', '\0']) || id.contains("..") {
        return Err("conversationId không hợp lệ".into());
    }
    let mut targets = HashSet::new();
    targets.insert((url, id.to_owned()));
    apply_view(&format!("native:{key}"), Some(id), targets);
    Ok(native_room(id))
}

pub fn native_detach(key: &str) {
    if bridge().is_some() {
        apply_view(&format!("native:{key}"), None, HashSet::new());
    }
}

/// Tính lại các room cần giữ của mọi người xem root `root` (liên kết mới vừa tạo).
pub fn rewatch_root(root: &str) {
    let keys: Vec<String> = registry()
        .views
        .iter()
        .filter(|(key, (owner, _))| !key.starts_with("native:") && owner == root)
        .map(|(key, _)| key.clone())
        .collect();
    if keys.is_empty() {
        return;
    }
    let targets = peer_targets(root);
    for key in keys {
        apply_view(&key, Some(root), targets.clone());
    }
}

/// Đổi địa chỉ máy phụ: các phiên watch cũ tự dừng, tính lại theo địa chỉ mới.
pub fn rewatch_all() {
    let views: Vec<(String, String)> = registry()
        .views
        .iter()
        .filter(|(key, _)| !key.starts_with("native:"))
        .map(|(key, (owner, _))| (key.clone(), owner.clone()))
        .collect();
    for (key, root) in views {
        apply_view(&key, Some(&root), peer_targets(&root));
    }
}

/// Phiên watch đã đồng bộ xong sau ACK. `changed` = false khi mốc cũ vẫn còn hiệu lực và không có thay đổi.
pub(crate) fn on_watch_synced(peer_cid: &str, changed: bool) {
    if !changed {
        return;
    }
    room_emit(
        native_room(peer_cid),
        "bridge:conversation:resync",
        &json!({"peerConversationId": peer_cid}),
    );
    if let Some(row) = store::find_local_by_peer_conversation(peer_cid) {
        schedule_refresh(row.local_conversation_id);
    }
}

pub(crate) fn on_watch_gone(peer_cid: &str) {
    room_emit(
        native_room(peer_cid),
        "bridge:conversation:gone",
        &json!({"peerConversationId": peer_cid}),
    );
}

pub(crate) fn on_peer_update(peer_cid: &str, event: &Value) {
    room_emit(native_room(peer_cid), "bridge:conversation:update", event);
    if let Some(row) = store::find_local_by_peer_conversation(peer_cid) {
        schedule_refresh(row.local_conversation_id);
    }
}

pub(crate) fn on_peer_stream(peer_cid: &str, frame: &Value) {
    room_emit(native_room(peer_cid), "bridge:conversation:stream", frame);
    let Some(mut stream) = frame.get("stream").cloned() else {
        return;
    };
    stream["conversationId"] = json!(peer_cid);
    let Some(remapped) = continuation::remap_peer_stream_event(&stream) else {
        return;
    };
    emit_local_stream(
        &remapped,
        frame["turnId"].clone(),
        frame["streamSeq"].clone(),
    );
    if remapped.get("isRunning") == Some(&json!(false)) {
        if let Some(local) = remapped["conversationId"].as_str() {
            schedule_refresh(local.to_owned());
        }
    }
}

/// Các project trên máy này (thư mục dưới hệ sinh thái), kèm tên thư mục mount mà máy phụ dùng cho từng project:
/// `fsmount::mount_name(tên máy này, đường dẫn project)`.
pub fn local_projects() -> Vec<(String, String)> {
    let host = origin_label();
    let Some(root) = crate::setup::workspace_root() else {
        return Vec::new();
    };
    let Ok(entries) = std::fs::read_dir(root) else {
        return Vec::new();
    };
    entries
        .flatten()
        .filter(|e| e.path().is_dir())
        .filter_map(|e| {
            let name = e.file_name().to_string_lossy().to_string();
            if name.starts_with('.') {
                return None;
            }
            let path = e.path().to_string_lossy().to_string();
            Some((crate::fsmount::mount_name(&host, &path), path))
        })
        .collect()
}

/// Chuyển một conversation của máy phụ về project của máy này. Máy phụ chạy conversation với cwd là thư mục mount,
/// nên chỉ conversation có `projectPath` nằm trong `mounts/` và đúng tên thư mục mount của một project mới được nhận.
/// Conversation khác (của chính máy phụ) trả None và không hiện.
pub fn map_peer_session(session: &Value) -> Option<Value> {
    map_peer_session_in(session, &local_projects())
}

pub fn map_peer_session_in(session: &Value, projects: &[(String, String)]) -> Option<Value> {
    let path = session
        .get("projectPath")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim_end_matches('/');
    if !path.contains("/mounts/") {
        return None;
    }
    let mount_name = path.rsplit('/').next().unwrap_or("");
    let (_, project) = projects.iter().find(|(name, _)| name == mount_name)?;
    let mut out = session.clone();
    out["projectPath"] = json!(project);
    out["projectName"] = json!(project.rsplit('/').next().unwrap_or(project));
    Some(out)
}

pub fn status() -> PeerStatus {
    bridge()
        .map(|b| b.status.lock().unwrap_or_else(|e| e.into_inner()).clone())
        .unwrap_or_default()
}

/// Đặt địa chỉ máy A (chuỗi rỗng để ngắt kết nối). Lưu bền vững trong SQLite.
pub fn set_peer(raw: &str) -> Result<PeerStatus, String> {
    let b = bridge().ok_or("bridge chưa khởi động")?;
    let url = normalize_url(raw)?;
    if !store::set_app_setting(SETTING_KEY, &url) {
        return Err("không lưu được địa chỉ máy A".into());
    }
    b.url_tx.send_replace(url.clone());
    update_status(b, |s| {
        s.url = url.clone();
        s.connected = false;
        s.error.clear();
    });
    // Phiên watch gắn với địa chỉ cũ tự dừng; đăng ký lại theo địa chỉ mới cho những người đang xem.
    rewatch_all();
    Ok(status())
}

fn normalize_url(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim().trim_end_matches('/');
    if trimmed.is_empty() {
        return Ok(String::new());
    }
    match trimmed.strip_prefix("http://") {
        Some(rest) if !rest.is_empty() => Ok(trimmed.to_string()),
        _ => Err("Địa chỉ máy A phải dạng http://IP:8787 (chưa hỗ trợ https)".into()),
    }
}

/// Gửi một sự kiện có ack tới máy A và chờ phản hồi.
pub async fn emit_ack(name: &str, payload: Value) -> Result<Value, String> {
    let b = bridge().ok_or("bridge chưa khởi động")?;
    if !status().connected {
        return Err("chưa kết nối tới máy A".into());
    }
    let (reply, rx) = oneshot::channel();
    b.cmd_tx
        .send(Command::Emit {
            name: name.to_string(),
            payload,
            reply,
        })
        .map_err(|_| "kênh lệnh tới máy A đã đóng".to_string())?;
    match tokio::time::timeout(ACK_TIMEOUT, rx).await {
        Ok(Ok(result)) => result,
        Ok(Err(_)) => Err("máy A ngắt kết nối trước khi trả lời".into()),
        Err(_) => Err(format!(
            "máy A không trả lời {name} trong {} giây",
            ACK_TIMEOUT.as_secs()
        )),
    }
}

/// Gửi lượt chat tới agent trên máy A (prompt giữ nguyên).
///
/// Kèm `remoteProject` (địa chỉ máy này + đường dẫn project) để máy A mount đúng thư mục này về máy A
/// và làm việc trên đó. Máy A không cần cấu hình gì thêm.
pub async fn send_chat(mut body: Value) -> Result<Value, String> {
    let project = body
        .get("projectPath")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_string();
    if !project.is_empty() {
        body["remoteProject"] = remote_project(
            &project,
            &scanner::detect_lan_ips(),
            scanner::listen_port(),
            &origin_label(),
        );
    }
    // Prompt gửi nguyên văn: máy phụ không thêm nhãn nguồn, phân biệt bằng màu trên máy chính
    emit_ack("chat:send", body).await
}

/// Thông tin máy này gửi cho máy phụ khi được thêm vào cầu nối: các địa chỉ của máy này và thư mục gốc
/// của hệ sinh thái (máy phụ chỉ kiểm tra kết nối vào thư mục này, không mount).
pub fn local_identity() -> crate::models::RemoteProject {
    let port = scanner::listen_port();
    let mut urls: Vec<String> = scanner::detect_lan_ips()
        .iter()
        .map(|ip| format!("http://{ip}:{port}"))
        .collect();
    urls.push(format!("http://127.0.0.1:{port}"));
    crate::models::RemoteProject {
        urls,
        project_path: crate::setup::workspace_root()
            .map(|r| r.to_string_lossy().into_owned())
            .unwrap_or_default(),
        origin_host: origin_label(),
    }
}

/// Gọi máy phụ tại [url] để đăng ký máy này. Trả về phản hồi của máy phụ (`ok`, `origin` hoặc `error`).
pub async fn register_on_peer(url: &str) -> Result<Value, String> {
    let identity = local_identity();
    if identity.project_path.is_empty() {
        return Err("máy chính chưa cấu hình thư mục project (Cài đặt → Thư mục project)".into());
    }
    let resp = peer_http_client()?
        .post(format!("{url}/api/fsmount/register"))
        .json(&identity)
        .send()
        .await
        .map_err(|e| format!("không gọi được máy phụ để đăng ký: {e}"))?;
    let body = resp
        .json::<Value>()
        .await
        .map_err(|e| format!("phản hồi đăng ký của máy phụ không hợp lệ: {e}"))?;
    if body["ok"] == json!(true) {
        Ok(body)
    } else {
        Err(body["error"]
            .as_str()
            .unwrap_or("máy phụ từ chối đăng ký")
            .to_string())
    }
}

/// Thông tin project gửi kèm lượt chat: các địa chỉ máy này (IP LAN trước, loopback sau) và đường dẫn
/// project. Máy nhận tự chọn địa chỉ kết nối được.
fn remote_project(project: &str, lan_ips: &[String], port: u16, host: &str) -> Value {
    let mut urls: Vec<String> = lan_ips
        .iter()
        .map(|ip| format!("http://{ip}:{port}"))
        .collect();
    urls.push(format!("http://127.0.0.1:{port}"));
    json!({
        "urls": urls,
        "projectPath": project,
        "originHost": host,
    })
}

pub async fn stop_chat(conversation_id: &str) -> Result<Value, String> {
    emit_ack(
        "chat:stop",
        serde_json::json!({ "conversationId": conversation_id }),
    )
    .await
}

/// Dừng các lượt chạy trên máy phụ gắn với `local_cid` (nếu có) và xóa trạng thái stream
pub async fn stop_linked_continuations(local_cid: &str) -> bool {
    let was_running = continuation::is_peer_stream_running(local_cid);
    continuation::clear_peer_stream(local_cid);
    let rows = store::list_bridge_continuations_for_local(local_cid);
    let mut stopped_any = was_running;
    for r in rows {
        if stop_chat(&r.peer_conversation_id).await.is_ok() {
            stopped_any = true;
        }
    }
    stopped_any
}

/// Tải dữ liệu nhị phân từ máy A (dùng để proxy ảnh đính kèm của lượt máy phụ)
pub async fn get_peer_bytes(path: &str) -> Result<(Vec<u8>, String), String> {
    let url = configured_peer_url()?;
    let client = peer_http_client()?;
    let resp = client
        .get(format!("{url}{path}"))
        .send()
        .await
        .map_err(|e| format!("không gọi được máy A: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("máy A trả về HTTP {}", resp.status()));
    }
    let mime = resp
        .headers()
        .get(reqwest::header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("application/octet-stream")
        .to_string();
    let bytes = resp
        .bytes()
        .await
        .map_err(|e| format!("lỗi đọc dữ liệu từ máy A: {e}"))?
        .to_vec();
    Ok((bytes, mime))
}

/// Gọi REST trên máy A (dùng cho trả lời câu hỏi và duyệt plan).
pub async fn post_peer(path: &str, body: Value) -> Result<Value, String> {
    let url = configured_peer_url()?;
    let client = peer_http_client()?;
    let resp = client
        .post(format!("{url}{path}"))
        .json(&body)
        .send()
        .await
        .map_err(|e| format!("không gọi được máy A: {e}"))?;
    resp.json::<Value>()
        .await
        .map_err(|e| format!("phản hồi của máy A không hợp lệ: {e}"))
}

/// Gọi GET trên máy A (chỉ đọc, ví dụ tương tác Claude đang chờ)
pub async fn get_peer(path: &str) -> Result<Value, String> {
    let url = configured_peer_url()?;
    let client = peer_http_client()?;
    let resp = client
        .get(format!("{url}{path}"))
        .send()
        .await
        .map_err(|e| format!("không gọi được máy A: {e}"))?;
    resp.json::<Value>()
        .await
        .map_err(|e| format!("phản hồi của máy A không hợp lệ: {e}"))
}

fn configured_peer_url() -> Result<String, String> {
    let url = status().url;
    if url.is_empty() {
        return Err("chưa cấu hình địa chỉ máy A".into());
    }
    Ok(url)
}

/// Một client dùng chung cho mọi request tới máy A: giữ kết nối keep-alive (không bắt tay TCP lại
/// mỗi lần) và tự giải nén gzip khi máy A nén JSON.
static PEER_HTTP: std::sync::OnceLock<reqwest::Client> = std::sync::OnceLock::new();

fn peer_http_client() -> Result<reqwest::Client, String> {
    if let Some(client) = PEER_HTTP.get() {
        return Ok(client.clone());
    }
    let client = reqwest::Client::builder()
        .timeout(HTTP_TIMEOUT)
        .build()
        .map_err(|e| e.to_string())?;
    Ok(PEER_HTTP.get_or_init(|| client).clone())
}

/// Tên máy B, dùng làm nhãn nguồn trong prompt gửi tới A.
pub fn origin_label() -> String {
    crate::scanner::local_hostname().unwrap_or_else(|| "máy B".to_string())
}

/// Các điểm mount trên máy A mà máy này là máy gốc (lọc theo tên máy này)
pub(crate) fn mounts_from_origin(body: &Value, origin: &str) -> Vec<Value> {
    body.get("mounts")
        .and_then(Value::as_array)
        .map(|list| {
            list.iter()
                .filter(|m| m.get("originHost").and_then(Value::as_str) == Some(origin))
                .cloned()
                .collect()
        })
        .unwrap_or_default()
}

/// Danh sách mount project của máy này đang có trên máy A (mount thủ công hoặc do lượt chat)
pub async fn peer_mounts() -> Result<Value, String> {
    let body = get_peer("/api/fsmount/list").await?;
    let mounts = mounts_from_origin(&body, &origin_label());
    Ok(json!({ "ok": true, "mounts": mounts }))
}

/// Mount project của máy này lên máy A: máy A nhận `remoteProject` giống lượt chat
pub async fn peer_mount_project(project: &str) -> Result<Value, String> {
    let project = project.trim().trim_end_matches('/');
    if project.is_empty() {
        return Err("thiếu đường dẫn project".into());
    }
    let remote = remote_project(
        project,
        &scanner::detect_lan_ips(),
        scanner::listen_port(),
        &origin_label(),
    );
    post_peer("/api/fsmount/ensure", remote).await
}

/// Gỡ mount của project này trên máy A. Không có mount nào thì không làm gì.
pub async fn peer_unmount_project(project: &str) -> Result<Value, String> {
    let project = project.trim().trim_end_matches('/');
    let body = get_peer("/api/fsmount/list").await?;
    let target = mounts_from_origin(&body, &origin_label())
        .into_iter()
        .find(|m| {
            m.get("projectPath")
                .and_then(Value::as_str)
                .map(|p| p.trim_end_matches('/'))
                == Some(project)
        });
    let Some(mount) = target else {
        return Ok(json!({ "ok": true, "unmounted": false }));
    };
    let mount_point = mount.get("mountPoint").cloned().unwrap_or(Value::Null);
    post_peer("/api/fsmount/unmount", json!({ "mountPoint": mount_point })).await
}

#[cfg(test)]
mod tests {
    use super::{map_peer_session_in, normalize_url, remote_project};
    use serde_json::json;

    #[test]
    fn remote_project_lists_lan_addresses_before_loopback() {
        let ips = vec!["192.168.31.96".to_string(), "10.0.0.5".to_string()];
        let v = remote_project("/home/john/p", &ips, 8787, "asrock");
        assert_eq!(v["projectPath"], "/home/john/p");
        assert_eq!(v["originHost"], "asrock");
        assert_eq!(
            v["urls"],
            serde_json::json!([
                "http://192.168.31.96:8787",
                "http://10.0.0.5:8787",
                "http://127.0.0.1:8787"
            ])
        );
    }

    #[test]
    fn peer_session_in_a_mount_maps_to_the_local_project() {
        let projects = vec![(
            "3b0cf23755d3e304".to_string(),
            "/home/john/Documents/muop-ecosystem/muop-agent".to_string(),
        )];
        let s = json!({
            "id": "cid-1",
            "projectPath": "/home/john/.local/share/muop-agent/mounts/3b0cf23755d3e304",
            "projectName": "3b0cf23755d3e304"
        });
        let mapped = map_peer_session_in(&s, &projects).expect("thuộc project của máy này");
        assert_eq!(
            mapped["projectPath"],
            "/home/john/Documents/muop-ecosystem/muop-agent"
        );
        assert_eq!(mapped["projectName"], "muop-agent");
        assert_eq!(mapped["id"], "cid-1");
    }

    #[test]
    fn peer_conversations_outside_mounts_are_not_shown() {
        let projects = vec![(
            "3b0cf23755d3e304".to_string(),
            "/home/john/Documents/muop-ecosystem/muop-agent".to_string(),
        )];
        // Conversation chạy trên chính máy phụ (không qua mount)
        let own = json!({"projectPath": "/home/john/Documents/muop-ecosystem/muop-erp-app"});
        // Mount của project không thuộc máy này
        let other_mount =
            json!({"projectPath": "/home/john/.local/share/muop-agent/mounts/0000000000000000"});
        assert!(map_peer_session_in(&own, &projects).is_none());
        assert!(map_peer_session_in(&other_mount, &projects).is_none());
        assert!(map_peer_session_in(&json!({}), &projects).is_none());
    }

    #[test]
    fn mount_directory_name_matches_what_the_peer_uses() {
        // Tên thư mục mount đã thấy trên Laptop khi mount project này từ máy chính
        assert_eq!(
            crate::fsmount::mount_name(
                "ASRock-X99-Taichi-Server",
                "/home/john/Documents/muop-ecosystem/muop-agent"
            ),
            "3b0cf23755d3e304"
        );
    }

    #[test]
    fn accepts_http_url_and_strips_trailing_slash() {
        assert_eq!(
            normalize_url(" http://192.168.31.96:8787/ ").unwrap(),
            "http://192.168.31.96:8787"
        );
    }

    #[test]
    fn empty_clears_the_peer() {
        assert_eq!(normalize_url("  ").unwrap(), "");
    }

    #[test]
    fn rejects_other_schemes_and_bare_scheme() {
        assert!(normalize_url("https://example.com").is_err());
        assert!(normalize_url("192.168.31.96:8787").is_err());
        assert!(normalize_url("http://").is_err());
    }
}

#[cfg(test)]
mod mount_list_tests {
    use super::mounts_from_origin;
    use serde_json::json;

    #[test]
    fn keeps_only_mounts_whose_origin_is_this_machine() {
        let body = json!({
            "ok": true,
            "mounts": [
                {"mountPoint": "/m/a", "originHost": "Ubuntu-B", "projectPath": "/p/x", "live": true},
                {"mountPoint": "/m/b", "originHost": "Other", "projectPath": "/p/y", "live": true},
                {"mountPoint": "/m/c", "projectPath": "/p/z"}
            ]
        });
        let mine = mounts_from_origin(&body, "Ubuntu-B");
        assert_eq!(mine.len(), 1);
        assert_eq!(mine[0]["mountPoint"], "/m/a");
        assert!(mounts_from_origin(&json!({}), "Ubuntu-B").is_empty());
    }
}
