use crate::chat::AppState;
use crate::models::*;
use crate::{chat, scanner};
use axum::extract::ConnectInfo;
use serde_json::json;
use socketioxide::{
    extract::{AckSender, Data, SocketRef},
    SocketIo,
};
use std::net::SocketAddr;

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

/// Đối số của các event `request-*` theo phiên hội thoại
#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct ConversationRef {
    #[serde(default)]
    conversation_id: String,
}

pub fn setup_socket_handlers(io: &SocketIo, state: AppState) {
    let connect_state = state.clone();
    crate::agy_auth::init(io.clone());
    crate::fsmount::init(io.clone());
    crate::claude_auth::init(io.clone());
    crate::codex_auth::init(io.clone());
    crate::setup::init(io.clone());
    crate::explore::init(io.clone());
    crate::docker::watch::init(io.clone());
    crate::processes::watch::init(io.clone());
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

        // Không gửi snapshot đầy đủ khi kết nối: client tự yêu cầu các event nhỏ
        // (`request-sessions`, `request-meta`, `request-streams`) hoặc `request-snapshot` (client cũ)
        if let Ok(val) = serde_json::to_value(crate::chat::retry::list()) {
            let _ = socket.emit("retry:update", &val);
        }
        if let Ok(val) = serde_json::to_value(crate::chat::retry::decisions()) {
            let _ = socket.emit("retry:decision:update", &val);
        }
        if let Ok(val) = serde_json::to_value(crate::chat::schedule::list()) {
            let _ = socket.emit("schedule:update", &val);
        }

        // Trạng thái quay màn hình (có địa chỉ trang xem khi đang bật) và thông tin máy từ xa
        let _ = socket.emit("screen:status", &connect_state.screen.status());
        let is_remote_client = socket_is_remote(&socket);
        let _ = socket.emit(
            "screen:remote-info",
            &json!({ "isRemoteClient": is_remote_client }),
        );

        // Trạng thái cầu nối cho client vừa kết nối (`bridge:status` chỉ phát khi trạng thái đổi)
        if let Ok(val) = serde_json::to_value(crate::bridge::status()) {
            let _ = socket.emit("bridge:status", &val);
        }

        // Quota hiện tại cho client vừa kết nối: server chỉ phát `quotas:update` khi số liệu thay đổi,
        // nên nếu không gửi ngay, client mới (hoặc app mở lại) sẽ không thấy quota cho tới lần đổi kế tiếp.
        connect_state.spawn_quotas_update(false, true);

        // ── Event nhỏ, thay cho snapshot đầy đủ ──
        let list_state = connect_state.clone();
        socket.on("request-sessions", move |s: SocketRef| {
            let st = list_state.clone();
            async move {
                let mut streams = st
                    .active_streams
                    .lock()
                    .map(|g| g.clone())
                    .unwrap_or_default();
                streams.extend(crate::bridge::active_peer_streams());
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
            }
        });

        // Điều khiển chuột và bàn phím từ xa: chỉ chấp nhận từ thiết bị khác (không phải IP máy hiện tại)
        let screen_input_state = connect_state.clone();
        socket.on(
            "screen:input",
            move |s: SocketRef, Data::<crate::screen::input::RemoteInputEvent>(event)| {
                let st = screen_input_state.clone();
                let read_only = socket_is_read_only(&s);
                async move {
                    if read_only || !is_remote_client {
                        tracing::debug!(
                            "Bỏ qua screen:input từ máy cục bộ hoặc viewer (socket {})",
                            s.id
                        );
                        return;
                    }
                    let sid = s.id.to_string();
                    if let Err(e) = st.screen.send_input(&sid, event).await {
                        tracing::debug!("screen:input lỗi: {e}");
                    }
                }
            },
        );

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

        let streams_state = connect_state.clone();
        socket.on("request-streams", move |s: SocketRef| {
            let st = streams_state.clone();
            async move {
                let mut streams = st
                    .active_streams
                    .lock()
                    .map(|g| g.clone())
                    .unwrap_or_default();
                streams.extend(crate::bridge::active_peer_streams());
                let _ = s.emit(
                    "streams:update",
                    &json!({ "activeStreams": crate::chat::thread::root_streams(&streams) }),
                );
            }
        });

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
                            "conversationId": req.conversation_id,
                            "error": "Vai trò viewer không được phép gửi tin nhắn.",
                        }));
                        return;
                    }
                    let res = crate::chat::handoff::send_routed(st.clone(), req).await;
                    // Ack trước, rồi mới quét session để phát: quét có thể chậm (đường dẫn trên mount),
                    // không được làm máy gọi (máy chính qua cầu nối) hết thời gian chờ ack
                    let _ = ack.send(&res);
                    let cid = res.conversation_id.clone();
                    tokio::task::spawn_blocking(move || {
                        st.broadcast_session_update(&cid);
                        st.emit_session_files_to_room(&cid);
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
                        Some(row) => {
                            crate::ssh::terminal::open(&st, &sid, &row, req.cols, req.rows)
                        }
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
                    let peer_stopped =
                        crate::bridge::stop_linked_continuations(&req.conversation_id).await;
                    let _ = ack.send(&json!({ "ok": true, "stopped": stopped || peer_stopped }));
                }
            },
        );

        // Join vào room conversation để nhận file changes updates
        socket.on(
            "join-conversation",
            move |s: SocketRef, Data::<serde_json::Value>(data)| async move {
                if let Some(conv_id) = data.get("conversationId").and_then(|x| x.as_str()) {
                    let room = format!("conv:{}", conv_id);
                    let _ = s.join(room.clone());
                    tracing::info!("📍 Socket {} joined room: {}", s.id, room);
                    let _ = s.emit(
                        "joined-conversation",
                        &json!({
                            "ok": true,
                            "conversationId": conv_id,
                        }),
                    );
                }
            },
        );

        // Leave khỏi room conversation
        socket.on(
            "leave-conversation",
            move |s: SocketRef, Data::<serde_json::Value>(data)| async move {
                if let Some(conv_id) = data.get("conversationId").and_then(|x| x.as_str()) {
                    let room = format!("conv:{}", conv_id);
                    let _ = s.leave(room.clone());
                    tracing::info!("📍 Socket {} left room: {}", s.id, room);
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
