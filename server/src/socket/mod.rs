use crate::chat::AppState;
use crate::models::*;
use crate::{chat, scanner};
use axum::extract::ConnectInfo;
use serde_json::{json, Value};
use socketioxide::{
    extract::{AckSender, Data, SocketRef},
    SocketIo,
};
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

fn should_emit_blocked(last: &Mutex<Option<Instant>>, now: Instant) -> bool {
    let mut last = last.lock().unwrap_or_else(|e| e.into_inner());
    if last.is_some_and(|at| now.duration_since(at) < Duration::from_secs(1)) {
        return false;
    }
    *last = Some(now);
    true
}

/// Kiểm tra socket đến từ thiết bị khác (không phải loopback hay IP của chính máy chủ).
/// Kết nối đi qua Reverse Tunnel Proxy (`ProxyActorContext.via_proxy == true`) luôn được tính là từ xa.
fn socket_is_remote(s: &SocketRef) -> bool {
    if s.req_parts()
        .extensions
        .get::<crate::local_auth::verify::ProxyActorContext>()
        .is_some_and(|ctx| ctx.via_proxy)
    {
        return true;
    }
    let Some(info) = s.req_parts().extensions.get::<ConnectInfo<SocketAddr>>() else {
        return false;
    };
    let locals = scanner::detect_lan_ips();
    crate::screen::input::is_remote_peer(info.0.ip(), &locals)
}

fn socket_is_read_only(s: &SocketRef) -> bool {
    s.req_parts()
        .extensions
        .get::<crate::local_auth::verify::ProxyActorContext>()
        .is_some_and(|ctx| ctx.role == "viewer")
}

/// Kiểm tra quyền gửi phím bí mật qua socket `screen:secret-input`:
/// từ chối vai trò viewer và từ chối kết nối từ chính máy cục bộ.
fn check_secret_input_access(read_only: bool, is_remote_client: bool) -> Result<(), &'static str> {
    if read_only {
        return Err("Vai trò viewer không được phép điều khiển máy.");
    }
    if !is_remote_client {
        return Err("Chỉ hỗ trợ điều khiển từ xa khi kết nối từ thiết bị khác.");
    }
    Ok(())
}

/// Đăng ký sự kiện `screen:secret-input` (có ack): gửi lô phím nhạy cảm (PIN/mật khẩu) từ thiết bị khác.
/// Chỉ chấp nhận sự kiện bàn phím, không ghi nội dung phím vào log/ledger/lỗi.
fn register_screen_secret_input(socket: &SocketRef, state: &AppState, is_remote_client: bool) {
    let check_state = state.clone();
    socket.on(
        "screen:unlock-check",
        move |socket: SocketRef, ack: AckSender| {
            let st = check_state.clone();
            let access = check_secret_input_access(socket_is_read_only(&socket), is_remote_client);
            async move {
                let result = match access {
                    Ok(()) => st.screen.check_unlock().await,
                    Err(error) => Err(error.to_string()),
                };
                let _ = ack.send(
                    &json!({"ok": result.is_ok(), "error": result.err().unwrap_or_default()}),
                );
            }
        },
    );
    let secret_state = state.clone();
    socket.on(
        "screen:secret-input",
        move |s: SocketRef, Data::<Value>(data), ack: AckSender| {
            let st = secret_state.clone();
            let read_only = socket_is_read_only(&s);
            async move {
                if let Err(error) = check_secret_input_access(read_only, is_remote_client) {
                    let _ = ack.send(&json!({
                        "ok": false,
                        "error": error,
                        "status": st.screen.status(),
                    }));
                    return;
                }
                let req = match crate::api::screen::parse_secret_input_request(data) {
                    Ok(req) => req,
                    Err(error) => {
                        let _ = ack.send(&json!({
                            "ok": false,
                            "error": error,
                            "status": st.screen.status(),
                        }));
                        return;
                    }
                };
                let events = match crate::api::screen::resolve_secret_input_events(req.events) {
                    Ok(ev) => ev,
                    Err(error) => {
                        let _ = ack.send(&json!({
                            "ok": false,
                            "error": error,
                            "status": st.screen.status(),
                        }));
                        return;
                    }
                };
                let summary = {
                    let raw_events: Vec<crate::screen::input::RemoteInputEvent> =
                        events.iter().map(|i| i.event.clone()).collect();
                    crate::screen::input::summarize_events_redacted(&raw_events, true)
                };
                tracing::debug!("📺 Socket screen:secret-input ({summary})");
                match st.screen.unlock(events).await {
                    Ok(status) => {
                        let _ = ack.send(&json!({
                            "ok": true,
                            "unlocked": true,
                            "error": "",
                            "status": status,
                        }));
                    }
                    Err(error) => {
                        let _ = ack.send(&json!({
                            "ok": false,
                            "error": error,
                            "status": st.screen.status(),
                        }));
                    }
                }
            }
        },
    );
}

/// Đối số của các event `request-*` theo phiên hội thoại
#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct ConversationRef {
    #[serde(default)]
    conversation_id: String,
}

pub(crate) fn conversation_room(root: &str) -> String {
    format!("conversation:{root}")
}

#[derive(serde::Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct WatchRequest {
    conversation_id: String,
    view_id: String,
    cursor: Option<String>,
}

/// Một ChatView trên mỗi socket. Các màn phụ cùng root dùng chung đăng ký của controller.
/// Đổi thế hệ ngay trong callback đồng bộ của socketioxide, trước khi giao việc cho Tokio.
#[derive(Default)]
struct ChatView {
    generation: u64,
    id: String,
    conversation: String,
    root: Option<String>,
}

impl ChatView {
    fn replace(&mut self, id: &str, conversation: &str) -> Option<String> {
        self.generation += 1;
        self.id = id.to_owned();
        self.conversation = conversation.to_owned();
        self.root.take()
    }

    fn matches(&self, id: &str, conversation: &str) -> bool {
        self.id == id
            && !id.is_empty()
            && (self.conversation == conversation || self.root.as_deref() == Some(conversation))
    }

    fn bind(&mut self, generation: u64, root: &str) -> bool {
        if self.generation != generation {
            return false;
        }
        self.root = Some(root.to_owned());
        true
    }

    fn leave(&mut self, socket: &SocketRef) {
        if let Some(root) = self.replace("", "") {
            let _ = socket.leave(conversation_room(&root));
        }
    }
}

pub(crate) fn readable_root(cid: &str) -> Option<String> {
    if crate::delegation::is_placeholder_conv_id(cid) {
        return None;
    }
    let root = crate::conversation_sync::root_id(cid);
    let hidden = crate::infra::store::hidden_conversation_ids();
    if root.is_empty()
        || hidden.contains(cid)
        || hidden.contains(&root)
        || crate::infra::store::conversation_project(&root)
            .is_some_and(|(name, _)| crate::infra::store::hidden_project_names().contains(&name))
    {
        return None;
    }
    Some(root)
}

/// Đẩy mọi socket ra khỏi room khi session bị xóa hoặc chuyển vào thùng rác.
pub(crate) fn remove_conversation(io: &SocketIo, root: &str) {
    if io.of("/").is_none() {
        return;
    }
    let room = conversation_room(root);
    let _ = io.to(room.clone()).leave(room);
    let _ = io.emit("session:removed", json!({"id":root}));
}

type WatchFn = fn(&AppState, &str, Option<&str>, &str) -> Value;

fn register_conversation(socket: &SocketRef, state: &AppState, watch: WatchFn) {
    let view = Arc::new(Mutex::new(ChatView::default()));
    let active = view.clone();
    let watch_state = state.clone();
    socket.on("conversation:watch", move |s: SocketRef, Data::<Value>(body), ack: AckSender| {
        let req = serde_json::from_value::<WatchRequest>(body).unwrap_or_default();
        let cid = req.conversation_id.trim();
        if cid.is_empty() || req.view_id.trim().is_empty() {
            let _ = ack.send(json!({"ok": false, "viewId": req.view_id, "error": "Thiếu conversationId hoặc viewId"}));
            return;
        }
        let generation = {
            let mut current = active.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(root) = current.replace(&req.view_id, cid) {
                let _ = s.leave(conversation_room(&root));
            }
            current.generation
        };
        let active = active.clone();
        let st = watch_state.clone();
        let view_id = req.view_id.clone();
        let pending = active.clone();
        let socket = s.clone();
        let work = tokio::task::spawn_blocking(move || {
            let Some(root) = readable_root(req.conversation_id.trim()) else {
                return json!({"ok":false, "errorCode":"not_found", "error":"Không thể xem hội thoại này"});
            };
            {
                let mut current = pending.lock().unwrap_or_else(|e| e.into_inner());
                if !socket.connected() || !current.bind(generation, &root)
                    || socket.join(conversation_room(&root)).is_err() {
                    return json!({"ok":false,"error":"Đăng ký hội thoại đã hết hiệu lực"});
                }
            }
            // Đã vào room để nhận cả thay đổi phát sinh trong lúc chốt cursor.
            let result = watch(&st, &root, req.cursor.as_deref(), &req.view_id);
            if result["ok"] == true {
                // Đối soát cả khi không có step mới, chỉ gửi cho socket vừa đăng ký.
                let _guard = st.interaction_lock.lock().unwrap_or_else(|e| e.into_inner());
                let retries = chat::interaction_items(&root, chat::retry::list());
                let decisions = chat::interaction_items(&root, chat::retry::decisions());
                let schedules = chat::interaction_items(&root, chat::schedule::list());
                let current = pending.lock().unwrap_or_else(|e| e.into_inner());
                if current.generation == generation && socket.connected() {
                    let _ = socket.emit("retry:update", (retries,));
                    let _ = socket.emit("retry:decision:update", (decisions,));
                    let _ = socket.emit("schedule:update", (schedules,));
                }
            }
            result
        });
        tokio::spawn(async move {
            let mut result = work.await.unwrap_or_else(|_| json!({"ok":false,"error":"Không thể đồng bộ hội thoại"}));
            let mut current = active.lock().unwrap_or_else(|e| e.into_inner());
            if current.generation != generation {
                result = json!({"ok":false,"error":"Đăng ký hội thoại đã hết hiệu lực"});
            } else if !s.connected() || result["ok"] != true {
                current.leave(&s);
            }
            result["viewId"] = json!(view_id);
            if ack.send(result).is_err() && current.generation == generation {
                current.leave(&s);
            }
        });
    });
    let active = view.clone();
    socket.on(
        "conversation:unwatch",
        move |s: SocketRef, Data::<WatchRequest>(req), ack: AckSender| {
            let mut current = active.lock().unwrap_or_else(|e| e.into_inner());
            if current.matches(&req.view_id, req.conversation_id.trim()) {
                current.leave(&s);
            }
            let _ = ack.send(json!({"ok": true, "viewId": req.view_id}));
        },
    );
    let active = view.clone();
    let st = state.clone();
    socket.on(
        "conversation:head",
        move |s: SocketRef, Data::<Value>(body), ack: AckSender| {
            let cid = body["conversationId"]
                .as_str()
                .or_else(|| body["rootId"].as_str())
                .unwrap_or("")
                .trim();
            let active = active.clone();
            let (generation, root) = {
                let current = active.lock().unwrap_or_else(|e| e.into_inner());
                let id = body["viewId"].as_str().unwrap_or(&current.id);
                let Some(root) = current.root.as_ref().filter(|_| current.matches(id, cid)) else {
                    let _ = ack.send(json!({"ok": false,"error":"Hội thoại chưa được đăng ký"}));
                    return;
                };
                (current.generation, root.clone())
            };
            let st = st.clone();
            tokio::task::spawn_blocking(move || {
                let mut result = if readable_root(&root).as_ref() == Some(&root) {
                    crate::conversation_sync::head(&st, &root)
                } else {
                    json!({"ok":false, "errorCode":"not_found", "error":"Không thể xem hội thoại này"})
                };
                let mut current = active.lock().unwrap_or_else(|e| e.into_inner());
                if current.generation != generation {
                    result = json!({"ok":false,"error":"Đăng ký hội thoại đã hết hiệu lực"});
                } else if result["ok"] != true {
                    current.leave(&s);
                }
                let _ = ack.send(result);
            });
        },
    );
}

pub fn setup_socket_handlers(io: &SocketIo, state: AppState) {
    let connect_state = state.clone();
    crate::agy_auth::init(io.clone());
    crate::claude_auth::init(io.clone());
    crate::codex_auth::init(io.clone());
    crate::setup::init(io.clone());
    crate::explore::init(io.clone());
    crate::docker::watch::init(io.clone());
    crate::processes::watch::init(io.clone());
    crate::update::attach_socket(io.clone());
    io.ns("/", move |socket: SocketRef| {
        tracing::info!("⚡ Socket.IO Client connected: {}", socket.id);
        // Chỉ socket cục bộ (không đi qua Proxy/LAN xa) mới vào room `local-only` để nhận `proxy:status` & mã 6 số OTP local
        if !socket_is_remote(&socket) {
            let _ = socket.join("local-only");
            let _ = socket.emit(
                "proxy:status",
                &connect_state.proxy_tunnel.status_payload("snapshot", None),
            );
            if let Some(otp) = connect_state.local_auth.otp.current_display() {
                let _ = socket.emit("local-auth:pairing-request", &otp);
            }
        }
        // Đăng nhập agy / claude: đẩy trạng thái hiện tại và nhận lệnh `*:auth:*`
        crate::agy_auth::socket::register(&socket);
        crate::claude_auth::socket::register(&socket);
        crate::codex_auth::socket::register(&socket);
        // Khởi tạo server: trạng thái tool/CLI và lệnh `setup:*`
        crate::setup::register(&socket);

        // Explorer: thư mục đang mở được theo dõi theo room `explore:<khóa>`; hết người xem thì dừng watcher
        socket.on(
            "explore:watch",
            move |s: SocketRef, Data::<crate::explore::WatchRequest>(req), ack: AckSender| async move {
                let res = match crate::explore::watch(&s, &req.path) {
                    Ok(room) => crate::explore::ExploreAck {
                        ok: true,
                        room,
                        error: String::new(),
                    },
                    Err(error) => crate::explore::ExploreAck {
                        ok: false,
                        room: String::new(),
                        error,
                    },
                };
                let _ = ack.send(&res);
            },
        );
        socket.on(
            "explore:unwatch",
            move |s: SocketRef, Data::<crate::explore::UnwatchRequest>(req), ack: AckSender| async move {
                crate::explore::unwatch(&s, &req.room);
                let _ = ack.send(&crate::explore::ExploreAck {
                    ok: true,
                    room: req.room,
                    error: String::new(),
                });
            },
        );
        let disconnect_state = connect_state.clone();
        socket.on_disconnect(move |s: SocketRef, reason: socketioxide::socket::DisconnectReason| {
            tracing::info!("⚡ Socket.IO Client disconnected: {} ({:?})", s.id, reason);
            let sid = s.id.to_string();
            crate::explore::release_socket(&sid);
            crate::docker::watch::release_socket(&sid);
            crate::processes::watch::release_socket(&sid);
            disconnect_state.asr.sessions.cancel_for_socket(&sid);
            let screen = disconnect_state.screen.clone();
            tokio::spawn(async move {
                screen.release_controller(&sid).await;
            });
        });

        // Task manager: đẩy `process:update` (CPU/RAM tiến trình) cho socket đang xem máy
        socket.on(
            "process:watch",
            move |s: SocketRef, Data::<crate::processes::watch::WatchRequest>(req), ack: AckSender| async move {
                crate::processes::watch::watch(&s, req.host_id);
                let _ = ack.send(&json!({ "ok": true, "error": "" }));
            },
        );
        socket.on(
            "process:unwatch",
            move |s: SocketRef, Data::<crate::processes::watch::WatchRequest>(req)| async move {
                crate::processes::watch::unwatch(&s, req.host_id);
            },
        );

        // Màn Docker: đẩy `docker:session:update` cho socket đang xem phiên (thay cho quét định kỳ phía app)
        socket.on(
            "docker:session:watch",
            move |s: SocketRef, Data::<crate::docker::watch::WatchRequest>(req), ack: AckSender| async move {
                crate::docker::watch::watch(&s, &req.session_id);
                let _ = ack.send(&json!({ "ok": true, "error": "" }));
            },
        );
        socket.on(
            "docker:session:unwatch",
            move |s: SocketRef, Data::<crate::docker::watch::WatchRequest>(req)| async move {
                crate::docker::watch::unwatch(&s, &req.session_id);
            },
        );

        // Tương tác Claude đang chờ và câu hỏi AI của một phiên: app gọi khi phiên đổi (thay cho polling 3 giây)
        let interaction_state = connect_state.clone();
        socket.on(
            "request-claude-pending",
            move |Data::<ConversationRef>(req), ack: AckSender| {
                let st = interaction_state.clone();
                async move {
                    let body = crate::api::claude::claude_pending_body(&st, req.conversation_id.trim().to_string()).await;
                    let _ = ack.send(&body);
                }
            },
        );
        let questions_state = connect_state.clone();
        socket.on(
            "request-ai-questions",
            move |Data::<ConversationRef>(req), ack: AckSender| {
                let st = questions_state.clone();
                async move {
                    let body = crate::api::claude::ai_questions_body(&st, req.conversation_id.trim().to_string());
                    let _ = ack.send(&body);
                }
            },
        );

        register_conversation(&socket, &connect_state, crate::conversation_sync::watch);

        // Trạng thái quay màn hình (có địa chỉ trang xem khi đang bật) và thông tin máy từ xa
        let _ = socket.emit("screen:status", &connect_state.screen.status());
        let is_remote_client = socket_is_remote(&socket);
        let _ = socket.emit(
            "screen:remote-info",
            &json!({ "isRemoteClient": is_remote_client }),
        );

        // Trạng thái cập nhật OTA hiện tại cho client vừa kết nối (không polling)
        crate::update::emit_status_to_socket(socket.clone());

        // Trạng thái TinyASR hiện tại cho client vừa kết nối
        let _ = socket.emit("asr:status", &connect_state.asr.status());

        // ── TinyASR: nhận dạng giọng nói trực tiếp qua Socket.IO ──
        let asr_start_state = connect_state.clone();
        socket.on(
            "asr:start",
            move |s: SocketRef, Data::<Value>(data), ack: AckSender| {
                let st = asr_start_state.clone();
                let read_only = socket_is_read_only(&s);
                async move {
                    if read_only {
                        let _ = ack.send(&json!({
                            "ok": false,
                            "errorCode": "forbidden",
                            "error": "Vai trò viewer không được phép dùng micro."
                        }));
                        return;
                    }
                    let lang = data
                        .get("language")
                        .and_then(Value::as_str)
                        .map(str::to_string);
                    let asr = st.asr.clone();
                    let socket_for_session = s.clone();
                    let loaded = tokio::task::spawn_blocking(move || {
                        asr.load_models(lang.as_deref())
                    })
                    .await;
                    match loaded {
                        Ok(Ok((resolved_lang, models))) => {
                            match st.asr.sessions.start_session(
                                socket_for_session,
                                models,
                                resolved_lang.clone(),
                            ) {
                                Ok(session_id) => {
                                    let _ = ack.send(&json!({
                                        "ok": true,
                                        "sessionId": session_id,
                                        "language": resolved_lang,
                                        "sampleRate": tinyasr::SAMPLE_RATE,
                                    }));
                                }
                                Err(error) => {
                                    let _ = ack.send(&json!({
                                        "ok": false,
                                        "errorCode": "session_start_failed",
                                        "error": error,
                                    }));
                                }
                            }
                        }
                        Ok(Err((error_code, error))) => {
                            let _ = ack.send(&json!({
                                "ok": false,
                                "errorCode": error_code,
                                "error": error,
                                "status": st.asr.status(),
                            }));
                        }
                        Err(e) => {
                            let _ = ack.send(&json!({
                                "ok": false,
                                "errorCode": "internal_error",
                                "error": format!("Lỗi nạp mô hình TinyASR: {e}"),
                            }));
                        }
                    }
                }
            },
        );

        let asr_audio_state = connect_state.clone();
        socket.on(
            "asr:audio",
            move |s: SocketRef, Data::<Value>(data)| {
                if socket_is_read_only(&s) {
                    return;
                }
                let Some(session_id) = data.get("sessionId").and_then(Value::as_str) else {
                    return;
                };
                let Some(b64) = data.get("pcm16Base64").and_then(Value::as_str) else {
                    return;
                };
                use base64::Engine;
                let Ok(bytes) = base64::engine::general_purpose::STANDARD.decode(b64) else {
                    return;
                };
                let samples = crate::asr::audio::pcm16le_to_f32(&bytes);
                let sid = s.id.to_string();
                let _ = asr_audio_state.asr.sessions.push_audio(&sid, session_id, samples);
            },
        );

        let asr_stop_state = connect_state.clone();
        socket.on(
            "asr:stop",
            move |s: SocketRef, Data::<Value>(data), ack: AckSender| {
                let st = asr_stop_state.clone();
                let socket_id = s.id.to_string();
                async move {
                    let Some(session_id) = data.get("sessionId").and_then(Value::as_str) else {
                        let _ = ack.send(&json!({
                            "ok": false,
                            "error": "Thiếu sessionId."
                        }));
                        return;
                    };
                    match st.asr.sessions.stop_session(&socket_id, session_id).await {
                        Ok(text) => {
                            let _ = ack.send(&json!({
                                "ok": true,
                                "sessionId": session_id,
                                "text": text,
                            }));
                        }
                        Err(error) => {
                            let _ = ack.send(&json!({
                                "ok": false,
                                "sessionId": session_id,
                                "error": error,
                            }));
                        }
                    }
                }
            },
        );

        let asr_cancel_state = connect_state.clone();
        socket.on(
            "asr:cancel",
            move |s: SocketRef, Data::<Value>(data)| {
                let Some(session_id) = data.get("sessionId").and_then(Value::as_str) else {
                    return;
                };
                let socket_id = s.id.to_string();
                asr_cancel_state.asr.sessions.cancel_session(&socket_id, session_id);
            },
        );

        // Quota hiện tại cho client vừa kết nối: server chỉ phát `quotas:update` khi số liệu thay đổi,
        // nên nếu không gửi ngay, client mới (hoặc app mở lại) sẽ không thấy quota cho tới lần đổi kế tiếp.
        connect_state.spawn_quotas_update(false, true);

        // ── Event nhỏ, thay cho snapshot đầy đủ ──
        let list_state = connect_state.clone();
        socket.on("request-sessions", move |s: SocketRef| {
            let st = list_state.clone();
            async move {
                let streams = st
                    .active_streams
                    .lock()
                    .map(|g| g.clone())
                    .unwrap_or_default();
                let summaries = tokio::task::spawn_blocking(move || {
                    let sessions = scanner::scan_all_sessions(&streams, None, 500);
                    scanner::summarize_sessions(&sessions, &crate::chat::thread::root_streams(&streams))
                })
                .await;
                // Bọc trong object: socket.io tách mảng cấp cao nhất thành nhiều đối số
                if let Ok(list) = summaries {
                    let _ = s.emit("sessions:list", &json!({ "sessions": list }));
                }
            }
        });

        let meta_state = connect_state.clone();
        socket.on("request-meta", move |s: SocketRef| {
            let st = meta_state.clone();
            async move {
                let streams = st
                    .active_streams
                    .lock()
                    .map(|g| g.clone())
                    .unwrap_or_default();
                let meta = tokio::task::spawn_blocking(move || {
                    let sessions = scanner::scan_all_sessions(&streams, None, 500);
                    scanner::build_meta(&sessions)
                })
                .await;
                if let Ok(meta) = meta {
                    if let Ok(val) = serde_json::to_value(&meta) {
                        let _ = s.emit("meta:update", &val);
                    }
                }
            }
        });

        // Màn hình mở sau khi kết nối: client hỏi lại trạng thái quay màn hình và quyền điều khiển từ xa
        let screen_req_state = connect_state.clone();
        socket.on("request-screen-status", move |s: SocketRef| {
            let st = screen_req_state.clone();
            async move {
                let _ = s.emit("screen:status", &st.screen.status());
                let _ = s.emit(
                    "screen:remote-info",
                    &json!({ "isRemoteClient": is_remote_client }),
                );
                if let Ok(policy) = crate::desktop::policy::current().await {
                    let _ = s.emit("desktop:policy", &crate::api::desktop::policy_payload(policy));
                }
            }
        });

        let pointer_state = connect_state.clone();
        socket.on("screen:authorize-pointer", move |s: SocketRef, ack: AckSender| {
            let st = pointer_state.clone();
            let read_only = socket_is_read_only(&s);
            async move {
                let response = if read_only {
                    json!({"ok": false, "error": "Vai trò viewer không được phép điều khiển máy."})
                } else if !is_remote_client {
                    json!({"ok": false, "error": "Chỉ hỗ trợ điều khiển từ xa khi kết nối từ thiết bị khác."})
                } else {
                    crate::api::screen::authorize_remote_pointer(&st, "Điều khiển từ xa qua ứng dụng").await
                };
                let _ = ack.send(&response);
            }
        });

        // Điều khiển chuột và bàn phím từ xa: chỉ chấp nhận từ thiết bị khác (không phải IP máy hiện tại)
        let screen_input_state = connect_state.clone();
        let last_blocked = Arc::new(Mutex::new(None));
        socket.on(
            "screen:input",
            move |s: SocketRef, Data::<crate::screen::input::RemoteInputEvent>(event)| {
                let st = screen_input_state.clone();
                let last_blocked = last_blocked.clone();
                let read_only = socket_is_read_only(&s);
                async move {
                    if read_only || !is_remote_client {
                        tracing::debug!(
                            "Bỏ qua screen:input từ máy cục bộ hoặc viewer (socket {})",
                            s.id
                        );
                        return;
                    }
                    if event.is_pointer() {
                        if let Err((policy, error)) = st.screen.check_pointer_allowed_now().await {
                            if should_emit_blocked(&last_blocked, Instant::now()) {
                                let _ = s.emit("screen:input-blocked", &json!({"policy": policy, "error": error}));
                            }
                            return;
                        }
                    }
                    let sid = s.id.to_string();
                    if let Err(e) = st.screen.send_input(&sid, event).await {
                        tracing::debug!("screen:input lỗi: {e}");
                    }
                }
            },
        );

        // Gửi lô phím bí mật (PIN/mật khẩu) có ack từ thiết bị khác; chỉ cho bàn phím, không log nội dung
        register_screen_secret_input(&socket, &connect_state, is_remote_client);

        // Yêu cầu bật quyền điều khiển từ xa trên máy chủ (mở lại portal RemoteDesktop hoặc cài đặt macOS)
        let screen_ctrl_state = connect_state.clone();
        socket.on("screen:enable-control", move |s: SocketRef, ack: AckSender| {
            let st = screen_ctrl_state.clone();
            let read_only = socket_is_read_only(&s);
            async move {
                if read_only {
                    let _ = ack.send(&json!({
                        "ok": false,
                        "status": st.screen.status(),
                        "error": "Vai trò viewer không được phép điều khiển máy.",
                    }));
                    return;
                }
                if !is_remote_client {
                    let _ = ack.send(&json!({
                        "ok": false,
                        "status": st.screen.status(),
                        "error": "Chỉ hỗ trợ điều khiển từ xa khi kết nối từ thiết bị khác.",
                    }));
                    return;
                }
                let status = st.screen.enable_control().await;
                let ok = status.streaming && status.control_available;
                let error = if ok {
                    String::new()
                } else if !status.control_error.is_empty() {
                    status.control_error.clone()
                } else if !status.error.is_empty() {
                    status.error.clone()
                } else {
                    "Chưa bật được quyền điều khiển từ xa.".to_string()
                };
                let _ = ack.send(&json!({
                    "ok": ok,
                    "status": status,
                    "error": error,
                }));
            }
        });

        // Đổi màn hình đang stream (0, 1, ...)
        let screen_sel_state = connect_state.clone();
        socket.on(
            "screen:select",
            move |s: SocketRef, Data::<serde_json::Value>(data), ack: AckSender| {
                let st = screen_sel_state.clone();
                let read_only = socket_is_read_only(&s);
                async move {
                    if read_only {
                        let _ = ack.send(&json!({
                            "ok": false,
                            "error": "Vai trò viewer chỉ được phép xem dữ liệu.",
                            "status": st.screen.status(),
                        }));
                        return;
                    }
                    let Some(index) = data.get("index").and_then(serde_json::Value::as_u64) else {
                        let _ = ack.send(&json!({
                            "ok": false,
                            "error": "Thiếu tham số index",
                            "status": st.screen.status(),
                        }));
                        return;
                    };
                    match st.screen.select_screen(index as usize).await {
                        Ok(status) => {
                            let _ = ack.send(&json!({ "ok": true, "status": status }));
                        }
                        Err(error) => {
                            let _ = ack.send(&json!({
                                "ok": false,
                                "error": error,
                                "status": st.screen.status(),
                            }));
                        }
                    }
                }
            },
        );

        // Danh sách cửa sổ có thể quay riêng (hỏi một lần khi mở bộ chọn, không polling)
        let windows_state = connect_state.clone();
        socket.on("screen:windows", move |ack: AckSender| {
            let st = windows_state.clone();
            async move {
                match st.screen.list_windows().await {
                    Ok(windows) => {
                        let _ = ack.send(&json!({
                            "ok": true,
                            "windows": windows,
                            "activeWindow": st.screen.status().active_window,
                        }));
                    }
                    Err(e) => {
                        let _ = ack.send(&json!({
                            "ok": false,
                            "error": e.message,
                            "needsExtension": e.needs_extension,
                            "windows": [],
                        }));
                    }
                }
            }
        });

        // Quay riêng một cửa sổ
        let window_sel_state = connect_state.clone();
        socket.on(
            "screen:select-window",
            move |s: SocketRef, Data::<serde_json::Value>(data), ack: AckSender| {
                let st = window_sel_state.clone();
                let read_only = socket_is_read_only(&s);
                async move {
                    if read_only {
                        let _ = ack.send(&json!({
                            "ok": false,
                            "error": "Vai trò viewer chỉ được phép xem dữ liệu.",
                            "status": st.screen.status(),
                        }));
                        return;
                    }
                    let Some(id) = data.get("id").and_then(serde_json::Value::as_u64) else {
                        let _ = ack.send(&json!({
                            "ok": false,
                            "error": "Thiếu tham số id",
                            "status": st.screen.status(),
                        }));
                        return;
                    };
                    match st.screen.select_window(id).await {
                        Ok(status) => {
                            let _ = ack.send(&json!({ "ok": true, "status": status }));
                        }
                        Err(error) => {
                            let _ = ack.send(&json!({
                                "ok": false,
                                "error": error,
                                "status": st.screen.status(),
                            }));
                        }
                    }
                }
            },
        );

        let send_state = connect_state.clone();
        socket.on(
            "chat:send",
            move |s: SocketRef, Data::<ChatSendRequest>(req), ack: AckSender| {
                let st = send_state.clone();
                let read_only = socket_is_read_only(&s);
                async move {
                    if read_only {
                        let _ = ack.send(&json!({
                            "ok": false,
                            "clientMessageId": req.client_message_id,
                            "conversationId": req.conversation_id,
                            "rootId": "", "status": "failed", "source": "", "delivery": "",
                            "error": "Vai trò viewer không được phép gửi tin nhắn.",
                        }));
                        return;
                    }
                    // ACK chỉ cần metadata. Chuyển quyền sở hữu ảnh và prompt cho lượt gửi.
                    let mut req = req;
                    let outgoing = ChatSendRequest {
                        images: std::mem::take(&mut req.images),
                        prompt: std::mem::take(&mut req.prompt),
                        ..req.clone()
                    };
                    let res = crate::chat::handoff::send_routed(st.clone(), outgoing).await;
                    // Ack trước, rồi mới quét session để phát: quét có thể chậm, không được làm máy gọi
                    // hết thời gian chờ ack
                    tokio::task::spawn_blocking(move || {
                        let body = crate::api::chat::send_result_json(&req, &res);
                        let _ = ack.send(body);
                        st.broadcast_session_update(&res.conversation_id);
                    });
                }
            },
        );

        // Terminal SSH tương tác: socket join room của phiên trước khi mở PTY để không mất đầu ra
        let term_open_state = connect_state.clone();
        socket.on(
            "ssh:open",
            move |s: SocketRef, Data::<SshTerminalOpenRequest>(req), ack: AckSender| {
                let st = term_open_state.clone();
                let read_only = socket_is_read_only(&s);
                async move {
                    if read_only {
                        let _ = ack.send(&SshTerminalOpenResponse {
                            ok: false,
                            session_id: String::new(),
                            error: "Vai trò viewer không được phép mở phiên SSH.".to_string(),
                        });
                        return;
                    }
                    let t0 = std::time::Instant::now();
                tracing::info!("[SSH] nhận ssh:open");
                    let sid = crate::ssh::terminal::new_session_id();
                    let room = crate::ssh::terminal::room_for(&sid);
                    let _ = s.join(room.clone());
                    // Truy vấn DB đồng bộ (khóa chung) đưa ra khỏi worker của tokio: khi DB đang bận
                    // (ví dụ vừa khởi động lại và đang dựng chỉ mục) thì không làm nghẽn các socket khác
                    let host_id = req.host_id;
                    let row = tokio::task::spawn_blocking(move || {
                        crate::infra::store::get_ssh_host(host_id)
                    })
                    .await
                    .ok()
                    .flatten();
                    let result = match row {
                        Some(row) => crate::ssh::terminal::open(
                            &st,
                            &sid,
                            &row,
                            req.cols,
                            req.rows,
                            Some(&req.cwd),
                        ),
                        None => Err("Không tìm thấy máy SSH".to_string()),
                    };
                    let res = match result {
                        Ok(()) => SshTerminalOpenResponse {
                            ok: true,
                            session_id: sid,
                            error: String::new(),
                        },
                        Err(e) => {
                            let _ = s.leave(room);
                            SshTerminalOpenResponse {
                                ok: false,
                                session_id: String::new(),
                                error: e,
                            }
                        }
                    };
                    let _ = ack.send(&res);
                    log_slow_ssh("ssh:open", t0);
                }
            },
        );
        // Danh sách phiên đang chạy (để app gắn lại sau khi thoát)
        socket.on("ssh:list", move |ack: AckSender| async move {
            let _ = ack.send(&crate::ssh::terminal::list());
        });
        // Gắn socket vào phiên đang chạy và trả đầu ra đã đệm. Join room trước để không lỡ đầu ra mới.
        socket.on(
            "ssh:attach",
            move |s: SocketRef, Data::<SshTerminalSessionRequest>(req), ack: AckSender| async move {
                let t0 = std::time::Instant::now();
                tracing::info!("[SSH] nhận ssh:attach");
                let room = crate::ssh::terminal::room_for(&req.session_id);
                let _ = s.join(room.clone());
                let res = match crate::ssh::terminal::attach(&req.session_id) {
                    Ok(info) => SshTerminalAttachResponse {
                        ok: true,
                        session_id: req.session_id.clone(),
                        host_name: info.host_name,
                        buffer: base64::Engine::encode(
                            &base64::engine::general_purpose::STANDARD,
                            info.buffer,
                        ),
                        error: String::new(),
                        awaiting_password: info.awaiting_password,
                        password_wrong: info.password_wrong,
                        password_kind: info.password_kind.to_string(),
                        cwd: info.cwd,
                    },
                    Err(e) => {
                        let _ = s.leave(room);
                        SshTerminalAttachResponse {
                            ok: false,
                            session_id: String::new(),
                            host_name: String::new(),
                            buffer: String::new(),
                            error: e,
                            awaiting_password: false,
                            password_wrong: false,
                            password_kind: String::new(),
                            cwd: String::new(),
                        }
                    }
                };
                let _ = ack.send(&res);
                log_slow_ssh("ssh:attach", t0);
            },
        );
        socket.on(
            "ssh:input",
            move |s: SocketRef, Data::<SshTerminalInputRequest>(req)| async move {
                if socket_is_read_only(&s) {
                    return;
                }
                if let Err(e) = crate::ssh::terminal::write_input(&req.session_id, &req.data) {
                    tracing::warn!("ssh:input lỗi: {e}");
                }
            },
        );
        socket.on(
            "ssh:resize",
            move |s: SocketRef, Data::<SshTerminalResizeRequest>(req)| async move {
                if socket_is_read_only(&s) {
                    return;
                }
                let _ = crate::ssh::terminal::resize(&req.session_id, req.cols, req.rows);
            },
        );
        socket.on(
            "ssh:close",
            move |s: SocketRef, Data::<SshTerminalSessionRequest>(req)| async move {
                if socket_is_read_only(&s) {
                    return;
                }
                let _ = crate::ssh::terminal::close(&req.session_id);
            },
        );
        // Mật khẩu người dùng nhập khi ssh đang hỏi trên PTY (không đi qua log, không lưu ngoài DB khi save)
        socket.on(
            "ssh:password",
            move |s: SocketRef, Data::<SshPasswordSubmitRequest>(req), ack: AckSender| async move {
                if socket_is_read_only(&s) {
                    let _ = ack.send(&SshPasswordSubmitResponse {
                        ok: false,
                        error: "Vai trò viewer không được phép tương tác SSH.".to_string(),
                    });
                    return;
                }
                let res = match crate::ssh::terminal::submit_password(
                    &req.session_id,
                    &req.password,
                    req.save_password,
                ) {
                    Ok(()) => SshPasswordSubmitResponse {
                        ok: true,
                        error: String::new(),
                    },
                    Err(error) => SshPasswordSubmitResponse { ok: false, error },
                };
                let _ = ack.send(&res);
            },
        );

        // Xem log container: socket join room của luồng trước khi bắt đầu để không mất dòng đầu tiên
        let logs_open_state = connect_state.clone();
        socket.on(
            "docker:logs:open",
            move |s: SocketRef, Data::<DockerLogsOpenRequest>(req), ack: AckSender| {
                let st = logs_open_state.clone();
                async move {
                    let stream_id = crate::docker::logs::new_stream_id();
                    let room = crate::docker::logs::room_for(&stream_id);
                    let _ = s.join(room.clone());
                    let res = match crate::docker::logs::start(
                        st,
                        stream_id.clone(),
                        &req.session_id,
                        &req.container_id,
                        req.tail,
                    )
                    .await
                    {
                        Ok(()) => DockerLogsOpenResponse {
                            ok: true,
                            stream_id,
                            error: String::new(),
                        },
                        Err(e) => {
                            let _ = s.leave(room);
                            DockerLogsOpenResponse {
                                ok: false,
                                stream_id: String::new(),
                                error: e,
                            }
                        }
                    };
                    let _ = ack.send(&res);
                }
            },
        );
        socket.on(
            "docker:logs:ping",
            move |Data::<DockerLogsStreamRequest>(req)| async move {
                crate::docker::logs::ping(&req.stream_id);
            },
        );
        socket.on(
            "docker:logs:close",
            move |Data::<DockerLogsStreamRequest>(req)| async move {
                crate::docker::logs::stop(&req.stream_id);
            },
        );

        let stop_state = connect_state.clone();
        socket.on(
            "chat:stop",
            move |s: SocketRef, Data::<ChatStopRequest>(req), ack: AckSender| {
                let st = stop_state.clone();
                let read_only = socket_is_read_only(&s);
                async move {
                    if read_only {
                        let _ = ack.send(&json!({
                            "ok": false,
                            "stopped": false,
                            "error": "Vai trò viewer không được phép dừng lượt AI.",
                        }));
                        return;
                    }
                    let stopped = chat::stop_chat_turn(&st, &req.conversation_id);
                    let _ = ack.send(&json!({ "ok": true, "stopped": stopped }));
                }
            },
        );
    });
}

/// Ghi log khi một lệnh socket SSH mất quá 300ms (chẩn đoán treo ack)
fn log_slow_ssh(event: &str, t0: std::time::Instant) {
    let ms = t0.elapsed().as_millis();
    if ms > 300 {
        eprintln!("[SSH_SLOW] {event} mất {ms}ms");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    use futures_util::{SinkExt, StreamExt};
    use tokio_tungstenite::{connect_async, tungstenite::Message, MaybeTlsStream, WebSocketStream};

    type Client = WebSocketStream<MaybeTlsStream<tokio::net::TcpStream>>;

    async fn packet(client: &mut Client) -> String {
        tokio::time::timeout(Duration::from_secs(5), client.next())
            .await
            .expect("socket timeout")
            .unwrap()
            .unwrap()
            .into_text()
            .unwrap()
            .to_string()
    }

    async fn connect(addr: SocketAddr) -> Client {
        let url = format!("ws://{addr}/socket.io/?EIO=4&transport=websocket");
        let (mut client, _) = connect_async(url).await.unwrap();
        assert!(packet(&mut client).await.starts_with('0'));
        client.send(Message::Text("40".into())).await.unwrap();
        assert!(packet(&mut client).await.starts_with("40"));
        client
    }

    async fn request(client: &mut Client, event: &str, cid: &str, view: &str) -> Value {
        let body = json!([event, {"conversationId":cid, "viewId":view}]);
        client
            .send(Message::Text(format!("421{body}").into()))
            .await
            .unwrap();
        loop {
            let raw = packet(client).await;
            if let Some(response) = raw.strip_prefix("431") {
                return serde_json::from_str::<Value>(response).unwrap()[0].take();
            }
            let item: Value = serde_json::from_str(raw.strip_prefix("42").unwrap()).unwrap();
            assert!(matches!(
                item[0].as_str(),
                Some("retry:update" | "retry:decision:update" | "schedule:update")
            ));
            assert!(item[1].is_array());
        }
    }

    async fn event(client: &mut Client, name: &str) -> Value {
        let raw = packet(client).await;
        let mut body: Value = serde_json::from_str(raw.strip_prefix("42").unwrap()).unwrap();
        assert_eq!(body[0], name);
        body[1].take()
    }

    #[tokio::test]
    async fn conversation_rooms_isolate_streams_and_share_sidebar() {
        let (layer, io) = SocketIo::new_layer();
        let state = AppState::new(io.clone());
        let st = state.clone();
        io.ns("/", move |socket: SocketRef| {
            // Mốc giả để test socket độc lập với transcript của provider.
            register_conversation(&socket, &st, |_,root,_,_| {
                json!({"ok":true,"rootId":root,"mode":"latest","throughCursor":"1","syncId":"sync"})
            });
        });
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            axum::serve(listener, axum::Router::new().layer(layer))
                .await
                .unwrap();
        });
        let mut a = connect(addr).await;
        let mut b = connect(addr).await;
        let root = "socket-test-a";
        assert_eq!(
            request(&mut a, "conversation:watch", root, "a1").await["rootId"],
            root
        );
        assert_eq!(
            request(&mut b, "conversation:watch", "socket-test-b", "b1").await["ok"],
            true
        );
        assert_eq!(
            request(&mut b, "conversation:head", root, "b1").await["ok"],
            false
        );
        let mut stream = ChatTurnStreamState {
            conversation_id: root.into(),
            started_at: "turn-1".into(),
            streaming_text: "private".into(),
            is_running: true,
            ..Default::default()
        };
        state
            .active_streams
            .lock()
            .unwrap()
            .insert(root.into(), stream.clone());
        state.broadcast_stream_state(&stream);
        let first = event(&mut a, "conversation:stream").await;
        assert_eq!(first["rootId"], root);
        assert_eq!(first["turnId"], "turn-1");
        assert_eq!(first["stream"]["streamingText"], "private");
        stream.is_running = false;
        state
            .active_streams
            .lock()
            .unwrap()
            .insert(root.into(), stream.clone());
        state.broadcast_stream_state(&stream);
        let last = event(&mut a, "conversation:stream").await;
        assert!(last["streamSeq"].as_u64().unwrap() > first["streamSeq"].as_u64().unwrap());
        assert_eq!(last["stream"]["isRunning"], false);
        crate::delegation::register_child_mapping("socket-test-child", root);
        state.emit_to_conversation("socket-test-child", "pm:event", json!({"private":true}));
        assert_eq!(event(&mut a, "pm:event").await["private"], true);
        state.emit_interaction_update("socket-test-child", "schedule:update", || {
            vec![
                json!({"conversationId":"socket-test-child","prompt":"private"}),
                json!({"conversationId":"socket-test-b","prompt":"other"}),
            ]
        });
        let schedules = event(&mut a, "schedule:update").await;
        assert_eq!(schedules.as_array().unwrap().len(), 1);
        assert_eq!(schedules[0]["prompt"], "private");
        let session: ConversationSession = serde_json::from_value(json!({
            "id":root,"title":"A","createdAt":"","updatedAt":"","status":"completed",
            "currentPhase":"","steps":[],"subagentLanes":[],"commandsRun":[],
            "totalInputTokens":0,"totalOutputTokens":0,"totalCacheTokens":0,
            "projectName":"","projectPath":"","isSimulated":false,
            "filesTouched":[{"path":"private","action":"edit","repo":"","agentName":"",
                "stepIndex":0,"timestamp":"","diffPreview":"private"}],
            "pendingPlans":[{"fileName":"plan","filePath":"","title":"","summary":"",
                "updatedAt":"","requestFeedback":true,"content":"private"}]
        }))
        .unwrap();
        let summaries = scanner::summarize_sessions(&[session], &Default::default());
        io.emit("session:summary", &summaries[0]).unwrap();
        // Nếu có rò rỉ, gói kế tiếp trên B sẽ là nội dung riêng của A.
        let summary = event(&mut b, "session:summary").await;
        assert_eq!(summary["id"], root);
        assert_eq!(summary["filesCount"], 1);
        assert!(!summary.to_string().contains("private"));
        assert!(summary.get("steps").is_none());
        assert_eq!(event(&mut a, "session:summary").await["id"], root);
        assert_eq!(
            request(&mut b, "conversation:watch", root, "b2").await["ok"],
            true
        );
        assert_eq!(
            request(&mut a, "conversation:unwatch", root, "a1").await["ok"],
            true
        );
        io.to(conversation_room(root))
            .emit("conversation:update", json!({"rootId":root}))
            .unwrap();
        io.emit("session:summary", json!({"id":root})).unwrap();
        assert_eq!(event(&mut b, "conversation:update").await["rootId"], root);
        assert_eq!(event(&mut a, "session:summary").await["id"], root);
        server.abort();
    }

    #[test]
    fn late_watch_and_unwatch_cannot_replace_new_view() {
        let mut view = ChatView::default();
        view.replace("a1", "A");
        let old = view.generation;
        view.replace("b", "B");
        assert!(!view.bind(old, "A"));
        assert!(view.bind(view.generation, "B"));
        assert_eq!(view.replace("a2", "A").as_deref(), Some("B"));
        assert!(view.bind(view.generation, "A"));
        assert!(!view.bind(old, "A"));
        assert!(!view.matches("a1", "A"));
        assert!(!view.matches("a2", "B"));
        assert!(view.matches("a2", "A"));
        let before_close = view.generation;
        view.replace("", "");
        assert!(!view.bind(before_close, "A"));
        assert!(view.root.is_none());
    }

    #[test]
    fn screen_input_blocked_is_throttled_per_socket() {
        let first = Mutex::new(None);
        let second = Mutex::new(None);
        let now = Instant::now();
        assert!(should_emit_blocked(&first, now));
        assert!(!should_emit_blocked(
            &first,
            now + Duration::from_millis(999)
        ));
        assert!(should_emit_blocked(&second, now));
        assert!(should_emit_blocked(&first, now + Duration::from_secs(1)));
    }

    #[test]
    fn secret_input_access_blocks_viewer_and_local_client() {
        let viewer_err = check_secret_input_access(true, true).unwrap_err();
        assert!(viewer_err.contains("viewer"), "{viewer_err}");
        let local_err = check_secret_input_access(false, false).unwrap_err();
        assert!(local_err.contains("thiết bị khác"), "{local_err}");
        assert!(check_secret_input_access(false, true).is_ok());
    }

    async fn emit_ack(client: &mut Client, event_name: &str, payload: Value) -> Value {
        let body = json!([event_name, payload]);
        client
            .send(Message::Text(format!("421{body}").into()))
            .await
            .unwrap();
        loop {
            let raw = packet(client).await;
            if let Some(response) = raw.strip_prefix("431") {
                return serde_json::from_str::<Value>(response).unwrap()[0].take();
            }
        }
    }

    #[tokio::test]
    async fn screen_secret_input_socket_ack_validates_access_and_payload() {
        use axum::middleware::Next;

        async fn run_case(
            event: &'static str,
            is_remote: bool,
            role: Option<&'static str>,
            payload: Value,
        ) -> Value {
            let (layer, io) = SocketIo::new_layer();
            let state = AppState::new(io.clone());
            let st = state.clone();
            io.ns("/", move |socket: SocketRef| {
                register_screen_secret_input(&socket, &st, is_remote);
            });
            let router = axum::Router::new()
                .layer(layer)
                .layer(axum::middleware::from_fn(
                    move |mut req: axum::http::Request<axum::body::Body>, next: Next| async move {
                        if let Some(r) = role {
                            req.extensions_mut().insert(
                                crate::local_auth::verify::ProxyActorContext {
                                    role: r.into(),
                                    via_proxy: is_remote,
                                    device_id: "test-device".into(),
                                },
                            );
                        }
                        next.run(req).await
                    },
                ));
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let addr = listener.local_addr().unwrap();
            let server = tokio::spawn(async move {
                axum::serve(listener, router).await.unwrap();
            });
            let mut client = connect(addr).await;
            let resp = emit_ack(&mut client, event, payload).await;
            server.abort();
            resp
        }

        for (remote, role) in [(false, None), (true, Some("viewer"))] {
            let probe = run_case("screen:unlock-check", remote, role, json!({})).await;
            assert_eq!(probe["ok"], false);
            assert!(!probe["error"].as_str().unwrap().is_empty());
        }

        // 1. Viewer bị từ chối với {ok: false, error, status}
        let viewer = run_case(
            "screen:secret-input",
            true,
            Some("viewer"),
            json!({"events": [{"type": "text", "text": "135790"}]}),
        )
        .await;
        assert_eq!(viewer["ok"], false);
        assert!(viewer["error"].as_str().unwrap().contains("viewer"));
        assert!(!viewer.to_string().contains("135790"));
        assert!(viewer.get("status").is_some());

        // 2. Client cục bộ bị từ chối
        let local = run_case(
            "screen:secret-input",
            false,
            None,
            json!({"events": [{"type": "text", "text": "246810"}]}),
        )
        .await;
        assert_eq!(local["ok"], false);
        assert!(local["error"].as_str().unwrap().contains("thiết bị khác"));
        assert!(!local.to_string().contains("246810"));
        assert!(local.get("status").is_some());

        // 3. Lô có sự kiện con trỏ bị từ chối cả lô, không lộ PIN
        let pointer = run_case(
            "screen:secret-input",
            true,
            Some("owner"),
            json!({
                "events": [
                    {"type": "text", "text": "889900"},
                    {"type": "move", "x": 0.5, "y": 0.5}
                ]
            }),
        )
        .await;
        assert_eq!(pointer["ok"], false);
        assert!(pointer["error"].as_str().unwrap().contains("con trỏ"));
        assert!(!pointer.to_string().contains("889900"));
        assert!(pointer.get("status").is_some());

        // 4. Lô có phím không hỗ trợ không lộ tên phím
        let bad_key = run_case(
            "screen:secret-input",
            true,
            Some("owner"),
            json!({
                "events": [{"type": "key_down", "key": "SecretUnlockKey777"}]
            }),
        )
        .await;
        assert_eq!(bad_key["ok"], false);
        assert!(bad_key["error"].as_str().unwrap().contains("***"));
        assert!(!bad_key.to_string().contains("SecretUnlockKey777"));
        assert!(bad_key.get("status").is_some());

        // 5. Khi autoEnableControl=false và chưa có kênh điều khiển -> trả lỗi tiếng Việt rõ từ send_input
        let no_ctrl = run_case(
            "screen:secret-input",
            true,
            Some("owner"),
            json!({
                "autoEnableControl": false,
                "events": [
                    {"type": "key_down", "key": "Escape"},
                    {"type": "key_up", "key": "Escape", "delayMs": 10},
                    {"type": "text", "text": "554433"}
                ]
            }),
        )
        .await;
        assert_eq!(no_ctrl["ok"], false);
        assert!(no_ctrl["error"].as_str().unwrap().contains("chưa sẵn sàng"));
        assert!(!no_ctrl.to_string().contains("554433"));
        assert!(no_ctrl.get("status").is_some());
    }
}
