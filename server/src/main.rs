mod agy_account;
mod agy_auth;
mod agy_hub;
mod agy_sandbox;
mod api;
mod asr;
mod bot_http;
mod bot_quota;
mod chat;
mod claude;
mod claude_auth;
mod cli_sandbox;
mod codex;
mod codex_auth;
mod context_usage;
mod conversation_sync;
mod delegation;
mod desktop;
mod docker;
mod explore;
mod files;
mod git;
mod infra;
mod local_auth;
mod lsp;
mod mcp;
mod models;
mod opencode;
mod processes;
mod proxy_tunnel;
mod scanner;
mod screen;
mod session_watch;
mod setup;
mod sftp;
mod socket;
mod ssh;
mod telegram;
mod tool_brief;
mod trash;
mod update;
mod verify_job;
mod wake;
mod web;
mod zalobot;

use crate::chat::AppState;
use crate::infra::isolation::{self, Step};
use axum::http::header;
use socketioxide::SocketIo;
use std::collections::HashMap;
use std::net::SocketAddr;
use tokio::time::{interval, Duration};
use tower_http::compression::{
    predicate::{DefaultPredicate, NotForContentType, Predicate},
    CompressionLayer,
};
use tower_http::cors::CorsLayer;

/// Giới hạn một request/gói socket: đủ cho tối đa 6 ảnh đã mã hoá base64 (xem `chat::attachments`)
const MAX_REQUEST_BODY_BYTES: usize = 64 * 1024 * 1024;

fn main() {
    if isolation::is_isolated() {
        if let Err(error) = isolation::validate() {
            eprintln!("Không thể khởi động máy chủ cô lập: {error}");
            std::process::exit(2);
        }
    }
    // MCP stdio của máy này: Claude CLI khởi chạy `muop-agent-server mcp`. Chạy trước khi có runtime tokio
    // và không ghi gì ra stdout ngoài khung JSON-RPC.
    if std::env::args().nth(1).as_deref() == Some("mcp") {
        mcp::run_stdio();
        return;
    }
    if std::env::args().nth(1).as_deref() == Some("install-uinput") {
        if let Err(error) = screen::uinput_install::run_cli_install() {
            eprintln!("{error}");
            std::process::exit(1);
        }
        return;
    }
    if matches!(
        std::env::args().nth(1).as_deref(),
        Some("release-keygen" | "release-sign" | "release-verify")
    ) {
        let args: Vec<String> = std::env::args().skip(1).collect();
        if let Err(error) = update::sign::run_cli(&args) {
            eprintln!("{error}");
            std::process::exit(1);
        }
        return;
    }
    if matches!(
        std::env::args().nth(1).as_deref(),
        Some("proxy" | "local-otp" | "local-devices" | "local-key")
    ) {
        tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .expect("không tạo được runtime tokio")
            .block_on(run_cli_subcommand());
        return;
    }
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("không tạo được runtime tokio")
        .block_on(serve());
}

async fn serve() {
    // Kiểm tra quyền Ghi màn hình trong tiến trình mới (macOS): tiến trình đang chạy có thể chưa nhận quyền
    // vừa cấp, nên máy chủ gọi chính binary này với cờ này (xem `screen::mac::probe_access_in_child`)
    if std::env::args().any(|a| a == "--probe-screen-access") {
        std::process::exit(if screen::mac::screen_access_granted() {
            0
        } else {
            1
        });
    }
    // Kiểm tra quyền Trợ năng trong tiến trình mới (macOS), như `--probe-screen-access`
    // Kiểm tra quyền Truy cập toàn bộ đĩa và Tự động hóa System Events trong tiến trình mới (macOS)
    if std::env::args().any(|a| a == "--probe-full-disk") {
        std::process::exit(if screen::mac_input::full_disk_granted() {
            0
        } else {
            1
        });
    }
    if std::env::args().any(|a| a == "--probe-automation") {
        std::process::exit(if screen::mac_input::automation_granted() {
            0
        } else {
            1
        });
    }
    if std::env::args().any(|a| a == "--probe-accessibility") {
        std::process::exit(if screen::mac_input::accessibility_granted() {
            0
        } else {
            1
        });
    }
    // Biến SSH của phiên đăng nhập (khi server được chạy qua ssh) bị các tiến trình con kế thừa.
    // agy thấy SSH_CLIENT/SSH_CONNECTION thì chuyển sang lưu token dạng file, nên hub và chat không đọc được
    // tài khoản trong keychain: hub báo "not logged into Antigravity". Server không cần các biến này.
    for key in ["SSH_CLIENT", "SSH_CONNECTION", "SSH_TTY"] {
        std::env::remove_var(key);
    }
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "info,socketioxide=info".into()),
        )
        .init();

    let isolated = isolation::is_isolated();
    let steps = isolation::startup_steps(isolated);
    let run_web = steps.contains(&Step::Web) || std::env::var_os("MUOP_WEB_PORT").is_some();
    let port = scanner::listen_port();
    if isolated {
        let root = std::env::var_os("MUOP_ISOLATED_ROOT").unwrap_or_default();
        let skipped = isolation::startup_steps(false)
            .into_iter()
            .filter(|step| !run_web || *step != Step::Web)
            .map(Step::description)
            .collect::<Vec<_>>()
            .join(", ");
        println!(
            "Máy chủ cô lập trên cổng {port}, thư mục gốc {}. Bỏ qua: {skipped}.",
            std::path::Path::new(&root).display()
        );
    }

    // Socket.IO mặc định chỉ nhận 100KB mỗi gói; chat:send có thể mang nhiều ảnh base64
    let (io_layer, io) = SocketIo::builder()
        .max_payload(MAX_REQUEST_BODY_BYTES as u64)
        .build_layer();
    let app_state = AppState::new(io.clone());
    // Khởi tạo trạng thái cập nhật OTA từ DB, dò thành phần đã cài và đối soát result-file (nếu vừa restart)
    let update_init_state = app_state.clone();
    let _ = tokio::task::spawn_blocking(move || update::init_on_startup(update_init_state)).await;
    // Chuỗi conversation (bàn giao cũ): dựng từ local_handoffs nếu chưa có bảng conversation_threads
    chat::thread::backfill();
    if isolated {
        // Lọc PID trước khi lịch gửi lại, scanner hay API có thể truy cập trạng thái recovery.
        let state = app_state.clone();
        tokio::task::spawn_blocking(move || adopt_isolated_turns(&state))
            .await
            .expect("Không thể nhận lại lượt chat của máy chủ cô lập");
    }
    chat::schedule::resume_all(&app_state);
    chat::retry::resume_all(&app_state);
    let screen_manager = app_state.screen.clone();
    if steps.contains(&Step::ScreenInit) {
        app_state.screen.init();
    }

    socket::setup_socket_handlers(&io, app_state.clone());

    // Lượt chat còn chạy từ trước khi server khởi động lại: đưa lại vào trạng thái stream
    if !isolated {
        let adopt_state = app_state.clone();
        let _ = tokio::task::spawn_blocking(move || chat::recovery::adopt_live_turns(&adopt_state))
            .await;
    }

    // Watcher ngầm theo dõi các session độc lập: mỗi loại thay đổi phát một event riêng
    //  - session:update  : đúng conversation có thay đổi
    //  - projects:update : metadata project thay đổi
    //  - snapshot:update : full resync khi có conversation bị xoá khỏi đĩa
    // Theo dõi thay đổi session và phát socket (phần nặng chạy ngoài worker của tokio)
    let watcher_state = app_state.clone();
    tokio::spawn(session_watch::run(watcher_state));

    // Watcher quota: định kỳ hỏi daemon, chỉ phát `quotas:update` khi số liệu thực sự thay đổi
    if steps.contains(&Step::QuotaRefresh) {
        let quota_state = app_state.clone();
        tokio::spawn(async move {
            let mut ticker = interval(scanner::quota_refresh::TICK_EVERY);
            loop {
                ticker.tick().await;
                // Làm mới trạng thái tài khoản (30 giây) và limit (60 giây) của Claude/Codex khi đến hạn (chạy nền trên luồng riêng, không chặn nhịp này)
                scanner::quota_refresh::tick(&quota_state);
                // Khử trùng theo khóa: nếu lần trước còn chạy thì bỏ qua lần này. Đọc DB nên nhanh.
                let st = quota_state.clone();
                crate::infra::jobs::submit("quota-tick", move || {
                    let _ = st.broadcast_quotas_update(false);
                });
            }
        });
    }

    // Watchdog: lượt agy kẹt vì hết quota (tiến trình không thoát) được dừng và gửi lại sau khi reset
    let stall_state = app_state.clone();
    tokio::spawn(async move {
        let mut ticker = interval(Duration::from_secs(60));
        loop {
            ticker.tick().await;
            let st = stall_state.clone();
            crate::infra::jobs::submit("quota-stall", move || {
                let _ = chat::quota_stall::check(&st);
            });
        }
    });

    // Dọn phiên terminal SSH không được dùng quá lâu
    tokio::spawn(async {
        let mut ticker = interval(Duration::from_secs(600));
        loop {
            ticker.tick().await;
            let closed = crate::ssh::terminal::reap_idle();
            if closed > 0 {
                tracing::info!("Đã đóng {closed} phiên SSH không hoạt động");
            }
            let closed_lsp = lsp::reap_idle().await;
            if closed_lsp > 0 {
                tracing::info!("Đã dừng {closed_lsp} tiến trình LSP không hoạt động");
            }
            let closed_docker = crate::docker::sessions::reap_idle().await;
            if closed_docker > 0 {
                tracing::info!("Đã đóng {closed_docker} phiên Docker không hoạt động");
            }
            let closed_sftp = crate::sftp::reap_idle().await;
            if closed_sftp > 0 {
                tracing::info!("Đã đóng {closed_sftp} phiên SFTP không hoạt động");
            }
            let closed_proc = crate::processes::conn::reap_idle().await;
            if closed_proc > 0 {
                tracing::info!("Đã đóng {closed_proc} kết nối tiến trình không hoạt động");
            }
        }
    });

    let compression_layer = CompressionLayer::new().compress_when(
        DefaultPredicate::new()
            .and(NotForContentType::const_new("application/octet-stream"))
            .and(NotForContentType::const_new("multipart/x-mixed-replace")),
    );

    if steps.contains(&Step::ReverseTunnel) {
        // 1. Router nội bộ CHỈ nhận lưu lượng đi vào từ Reverse Tunnel (`WSS + Yamux`):
        //    - KHÔNG gắn `local_admin_router` (/api/proxy/*, /api/local-auth/devices*) -> Proxy không thể gọi dù bị hack!
        //    - BẮT BUỘC qua `tunnel_ed25519_guard` (Lớp 4: Ed25519 + SHA256(body) + Nonce 120s)
        let tunnel_guard_state = app_state.clone();
        let tunnel_app = api::router()
            .layer(compression_layer.clone())
            .layer(io_layer.clone())
            .layer(axum::middleware::from_fn(
                move |req: axum::extract::Request, next: axum::middleware::Next| {
                    let st = tunnel_guard_state.clone();
                    async move { local_auth::verify::tunnel_ed25519_guard(st, req, next).await }
                },
            ))
            .layer(axum::extract::DefaultBodyLimit::max(MAX_REQUEST_BODY_BYTES))
            .with_state(app_state.clone());

        let tunnel_listener = tokio::net::TcpListener::bind("127.0.0.1:0")
            .await
            .expect("Không mở được cổng nội bộ cho Reverse Tunnel");
        let tunnel_internal_addr = tunnel_listener.local_addr().unwrap();
        tokio::spawn(async move {
            let _ = axum::serve(
                tunnel_listener,
                tunnel_app.into_make_service_with_connect_info::<SocketAddr>(),
            )
            .await;
        });
        proxy_tunnel::connector::spawn_tunnel_loop(
            app_state.proxy_tunnel.clone(),
            app_state.local_auth.clone(),
            tunnel_internal_addr,
        );
    }

    // 2. Router cục bộ / LAN (đọc MUOP_BIND_ADDR; khi bind 127.0.0.1 hoặc MUOP_STRICT_LOCAL=1 sẽ chặn DNS Rebinding & Origin lạ)
    let mut local_app = api::router()
        .merge(api::local_admin_router())
        .layer(compression_layer)
        .layer(io_layer)
        .layer(axum::middleware::from_fn(
            local_auth::verify::local_host_origin_guard,
        ));
    if !local_auth::verify::strict_local_enabled() {
        local_app = local_app.layer(
            // Trình duyệt chỉ đọc được header tuỳ chỉnh khi được liệt kê: `X-Frame-Seq` của luồng màn hình
            CorsLayer::permissive()
                .expose_headers([header::HeaderName::from_static("x-frame-seq")]),
        );
    }
    let local_otp = app_state.local_auth.otp.clone();
    let app = local_app
        // Ảnh đính kèm gửi dạng base64 trong JSON: mặc định của axum chỉ 2MB
        .layer(axum::extract::DefaultBodyLimit::max(MAX_REQUEST_BODY_BYTES))
        .with_state(app_state.clone());

    let bind_ip: std::net::IpAddr = std::env::var("MUOP_BIND_ADDR")
        .ok()
        .and_then(|s| s.trim().parse().ok())
        .unwrap_or(std::net::IpAddr::V4(std::net::Ipv4Addr::UNSPECIFIED));
    let addr = SocketAddr::new(bind_ip, port);

    println!("==============================================================");
    println!("🦀 MƯỚP AGENT RUST SERVER (AXUM + SOCKET.IO v4)");
    println!("--------------------------------------------------------------");
    println!("📡 Đang lắng nghe trên cổng: {}:{}", bind_ip, port);
    if !isolated {
        for ip in scanner::detect_lan_ips() {
            println!("👉 Địa chỉ kết nối (LAN/VPN): {}:{}", ip, port);
        }
    }
    println!("⚡ Socket.IO Realtime Events: session:update, sessions:list, meta:update, streams:update, chat:stream");
    println!("📂 File Server API: /api/files/list & /api/files/download");
    if run_web {
        println!("🌐 Bản web: cổng {}", web::web_port());
    }
    if steps.contains(&Step::Tray) {
        println!("🔔 System Tray: Biểu tượng khay hệ thống hiển thị logo Mướp Agent");
    }
    println!("==============================================================");

    if steps.contains(&Step::Tray) {
        crate::infra::tray::spawn_system_tray(screen_manager, local_otp);
        crate::infra::mac_tray::spawn_menu_bar();
    }

    // Phiên Docker của lần chạy trước (ControlMaster còn sót) đã mất theo tiến trình cũ: dọn đi
    if steps.contains(&Step::StaleSessions) {
        crate::docker::sessions::cleanup_stale();
        crate::processes::conn::cleanup_stale();
        crate::sftp::cleanup_stale();
        let _ = crate::ssh::terminal::cleanup_stale();
    }
    crate::setup::ssh::ensure_local_host();
    // Hàm này cũng gọi delegation::plan::reconcile_on_startup.
    crate::delegation::reconcile_on_startup();

    // Bản web (Flutter) ở cổng riêng, chạy nền: lỗi của nó không làm dừng máy chủ chính
    if run_web {
        tokio::spawn(web::serve(web::web_port(), web::web_root()));
    }

    // Nạp danh sách gốc CLI sandbox (Claude/Codex) cho watcher từ DB; không chờ kết quả
    tokio::task::spawn_blocking(|| {
        let _ = scanner::watch::refresh_roots();
    });

    // Đăng ký MCP muop-agent vào Claude CLI (user scope) nếu chưa có hoặc đang trỏ tới binary cũ.
    // Khi cô lập, `startup_steps` đã loại bước này nên không ghi gì vào HOME thật.
    if steps.contains(&Step::McpRegistration) {
        let mcp_note = tokio::task::spawn_blocking(|| {
            format!(
                "{}; {}; {}",
                mcp::install::ensure_claude_registration(),
                mcp::install::ensure_agy_registration(),
                mcp::install::ensure_codex_registration()
            )
        });
        tokio::spawn(async move {
            if let Ok(note) = mcp_note.await {
                tracing::info!("{note}");
            }
        });
        // Tài khoản sandbox Claude: lỗi (nếu có) chỉ ghi log, không chặn khởi động
        let sandbox_note = tokio::task::spawn_blocking(mcp::install::register_claude_sandboxes);
        tokio::spawn(async move {
            match sandbox_note.await {
                Ok(note) => tracing::info!("{note}"),
                Err(error) => tracing::warn!("Đăng ký MCP cho sandbox Claude lỗi: {error}"),
            }
        });
        let sandbox_note = tokio::task::spawn_blocking(mcp::install::register_codex_sandboxes);
        tokio::spawn(async move {
            match sandbox_note.await {
                Ok(note) => tracing::info!("{note}"),
                Err(error) => tracing::warn!("Đăng ký MCP cho sandbox Codex lỗi: {error}"),
            }
        });
    }

    let listener = tokio::net::TcpListener::bind(addr)
        .await
        .unwrap_or_else(|error| panic!("Không thể mở cổng {addr}: {error}"));
    update::spawn_background_tasks(app_state.clone());
    delegation::health::spawn_loop(app_state.clone());
    delegation::wake::spawn_loop(app_state);
    tokio::task::spawn_blocking(delegation::wake::kick_pending);
    // Đồng bộ danh sách lệnh slash của Telegram Bot ở nền sau khi máy chủ sẵn sàng
    if steps.contains(&Step::TelegramSync) {
        telegram::spawn_sync_commands();
    }
    let server = axum::serve(
        listener,
        app.into_make_service_with_connect_info::<SocketAddr>(),
    );
    // Không dùng graceful shutdown của axum: kết nối WebSocket và long-poll có thể giữ tiến trình không bao giờ thoát.
    // Khi có tín hiệu dừng thì đóng hub agy dùng chung rồi thoát ngay.
    tokio::select! {
        res = server => res.unwrap(),
        _ = shutdown_signal() => {
            update::on_server_shutdown();
            tracing::info!("🛑 Nhận tín hiệu dừng, máy chủ đang thoát");
        }
    }
    if steps.contains(&Step::AgyBackground) {
        let _ = tokio::task::spawn_blocking(agy_account::shutdown_hub).await;
    }
    opencode::process::shutdown().await;
    // Thoát ngay: không chờ runtime tokio dọn các tác vụ blocking còn treo (long-poll, tiến trình con)
    std::process::exit(0);
}

/// Recovery còn dò argv toàn hệ thống. Chỉ giữ lượt có đúng id, PID và thời điểm khởi chạy trong DB thử.
fn adopt_isolated_turns(state: &AppState) {
    let recorded = infra::store::list_running_turns()
        .into_iter()
        .map(|row| (row.conversation_id, (row.pid, row.start_ticks)))
        .collect();
    chat::recovery::adopt_live_turns(state);
    retain_recorded_turns(state, &recorded);
}

fn retain_recorded_turns(state: &AppState, recorded: &HashMap<String, (u32, u64)>) {
    let mut adopted = state.adopted_turns.lock().unwrap();
    adopted.retain(|id, process| recorded.get(id) == Some(process));
    state
        .running_pids
        .lock()
        .unwrap()
        .retain(|id, _| adopted.contains_key(id));
    state
        .active_streams
        .lock()
        .unwrap()
        .retain(|id, _| adopted.contains_key(id));
}

#[cfg(test)]
#[test]
fn isolated_recovery_keeps_only_processes_recorded_in_its_database() {
    let (_layer, io) = SocketIo::builder().build_layer();
    let state = AppState::new(io);
    for (id, pid, ticks) in [("local", 10, 1), ("foreign", 20, 2), ("reused", 30, 3)] {
        state
            .adopted_turns
            .lock()
            .unwrap()
            .insert(id.into(), (pid, ticks));
        state.running_pids.lock().unwrap().insert(id.into(), pid);
        state
            .active_streams
            .lock()
            .unwrap()
            .insert(id.into(), Default::default());
    }
    let recorded = HashMap::from([("local".into(), (10, 1)), ("reused".into(), (30, 2))]);

    retain_recorded_turns(&state, &recorded);

    assert_eq!(
        *state.adopted_turns.lock().unwrap(),
        HashMap::from([("local".into(), (10, 1))])
    );
    assert_eq!(
        *state.running_pids.lock().unwrap(),
        HashMap::from([("local".into(), 10)])
    );
    let streams = state.active_streams.lock().unwrap();
    assert_eq!(streams.len(), 1);
    assert!(streams.contains_key("local"));
}

/// Chờ Ctrl+C hoặc SIGTERM (systemd, launchd gửi SIGTERM khi dừng dịch vụ)
async fn shutdown_signal() {
    let terminate = async {
        match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
            Ok(mut sig) => {
                sig.recv().await;
            }
            Err(_) => std::future::pending::<()>().await,
        }
    };
    tokio::select! {
        _ = tokio::signal::ctrl_c() => {}
        _ = terminate => {}
    }
}

/// CLI quản trị Proxy & thiết bị tin cậy ngay trên máy local (hỗ trợ cả máy Linux headless/SSH):
/// - `muop-agent-server proxy login --url https://proxy.example.com [--name pc-nha]`
/// - `muop-agent-server proxy status`
/// - `muop-agent-server proxy logout`
/// - `muop-agent-server local-otp`
/// - `muop-agent-server local-devices list|revoke <device-id>`
/// - `muop-agent-server local-key rotate`
async fn run_cli_subcommand() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let data_dir = crate::infra::paths::app_data_dir();
    match args.first().map(String::as_str) {
        Some("proxy") => match args.get(1).map(String::as_str) {
            Some("status") => match proxy_tunnel::config::load(&data_dir) {
                Some(c) => {
                    println!("Proxy URL  : {}", c.proxy_url);
                    println!("Node ID    : {}", c.node_id);
                    println!("Tên máy    : {}", c.node_name);
                    println!("Tài khoản  : {}", c.owner_email);
                    println!("Kích hoạt  : {}", c.enabled);
                }
                None => println!("Chưa đăng ký máy local với server Proxy nào."),
            },
            Some("logout") => {
                if let Some(cfg) = proxy_tunnel::config::load(&data_dir) {
                    let res = match proxy_tunnel::client::unregister_self_node(&cfg).await {
                        Ok(()) => Ok(()),
                        Err((true, _)) => match proxy_tunnel::client::refresh_node_tokens(&cfg)
                            .await
                        {
                            Ok(fresh) => proxy_tunnel::client::unregister_self_node(&fresh).await,
                            Err(e) => Err((false, e)),
                        },
                        Err(e) => Err(e),
                    };
                    if res.is_err() {
                        let _ = proxy_tunnel::client::clear_all_device_keys(&cfg).await;
                    }
                }
                let store = local_auth::store::TrustedDeviceStore::new(
                    data_dir.join("trusted_devices.json"),
                );
                if let Err(e) = store.clear_all() {
                    eprintln!("Cảnh báo: không xóa được danh sách thiết bị đã ghép cặp: {e}");
                }
                match proxy_tunnel::config::remove(&data_dir) {
                    Ok(()) => println!("✅ Đã đăng xuất khỏi Proxy, xóa node trên Proxy và xóa toàn bộ thiết bị đã ghép cặp. Hãy khởi động lại muop-agent-server nếu đang chạy."),
                    Err(e) => {
                        eprintln!("Lỗi: {e}");
                        std::process::exit(1);
                    }
                }
            }
            Some("login") => {
                let mut url = String::new();
                let mut name = scanner::detect_hostname();
                let mut i = 2;
                while i < args.len() {
                    match args[i].as_str() {
                        "--url" if i + 1 < args.len() => {
                            url = args[i + 1].clone();
                            i += 2;
                        }
                        "--name" if i + 1 < args.len() => {
                            name = args[i + 1].clone();
                            i += 2;
                        }
                        _ => i += 1,
                    }
                }
                if url.trim().is_empty() {
                    eprintln!("Cách dùng: muop-agent-server proxy login --url https://proxy.example.com [--name pc-nha]");
                    std::process::exit(1);
                }
                let hostname = scanner::detect_hostname();
                let pending =
                    match proxy_tunnel::client::start_google_device_flow(&url, &name, &hostname)
                        .await
                    {
                        Ok(p) => p,
                        Err(e) => {
                            eprintln!("Lỗi khởi tạo gắn máy: {e}");
                            std::process::exit(1);
                        }
                    };
                println!("🔐 Mở đường dẫn sau trên trình duyệt, đăng nhập Google và nhập mã TOTP 6 số để xác nhận:");
                println!("   {}", pending.authorize_url);
                println!("   Mã xác nhận máy: {}", pending.user_code);
                println!(
                    "⏳ Đang chờ xác nhận (tối đa {} giây)...",
                    pending.expires_in_secs
                );

                let deadline =
                    std::time::Instant::now() + Duration::from_secs(pending.expires_in_secs);
                while std::time::Instant::now() < deadline {
                    tokio::time::sleep(Duration::from_secs(2)).await;
                    match proxy_tunnel::client::poll_google_device_flow(&pending).await {
                        proxy_tunnel::client::PollNodeLoginResult::Pending => continue,
                        proxy_tunnel::client::PollNodeLoginResult::Approved(cfg) => {
                            if let Err(e) = proxy_tunnel::config::save(&data_dir, &cfg) {
                                eprintln!("Không lưu được cấu hình: {e}");
                                std::process::exit(1);
                            }
                            println!(
                                "✅ Đã gắn máy '{}' (node_id={}) vào tài khoản {}!",
                                cfg.node_name, cfg.node_id, cfg.owner_email
                            );
                            println!("   Khởi động (hoặc restart) muop-agent-server để kích hoạt Reverse Tunnel.");
                            return;
                        }
                        proxy_tunnel::client::PollNodeLoginResult::Failed(e) => {
                            eprintln!("❌ Gắn máy thất bại: {e}");
                            std::process::exit(1);
                        }
                    }
                }
                eprintln!("⏰ Hết thời gian chờ xác nhận gắn máy.");
                std::process::exit(1);
            }
            _ => {
                eprintln!("Cách dùng: muop-agent-server proxy <login|status|logout>");
                std::process::exit(1);
            }
        },
        Some("local-otp") => {
            let port = scanner::listen_port();
            let url = format!("http://127.0.0.1:{port}/api/local-auth/pending");
            match reqwest::get(&url).await {
                Ok(resp) => match resp.json::<serde_json::Value>().await {
                    Ok(v) => {
                        if let Some(p) = v.get("pending").filter(|x| !x.is_null()) {
                            println!(
                                "🔐 MÃ GHÉP CẶP 6 SỐ : {}",
                                p["otpCode"].as_str().unwrap_or("")
                            );
                            println!(
                                "   Thiết bị         : {} ({})",
                                p["deviceName"].as_str().unwrap_or(""),
                                p["platform"].as_str().unwrap_or("")
                            );
                            println!(
                                "   Tài khoản        : {}",
                                p["email"].as_str().unwrap_or("")
                            );
                            println!(
                                "   IP nguồn         : {}",
                                p["actorIp"].as_str().unwrap_or("")
                            );
                            println!(
                                "   Còn lại          : {} giây",
                                p["remainingSecs"].as_i64().unwrap_or(0)
                            );
                        } else {
                            println!("Hiện không có yêu cầu ghép cặp nào đang chờ.");
                        }
                    }
                    Err(e) => eprintln!("Lỗi đọc phản hồi local server: {e}"),
                },
                Err(e) => eprintln!("Không kết nối được tới muop-agent-server cục bộ ({url}): {e}"),
            }
        }
        Some("local-devices") => {
            let store =
                local_auth::store::TrustedDeviceStore::new(data_dir.join("trusted_devices.json"));
            match args.get(1).map(String::as_str) {
                Some("list") | None => {
                    let list = store.list();
                    if list.is_empty() {
                        println!("Chưa có thiết bị nào được ghép cặp.");
                    } else {
                        for d in list {
                            println!(
                                "{} | {} ({}) | {} | paired_at={}",
                                d.device_id, d.name, d.platform, d.email, d.paired_at
                            );
                        }
                    }
                }
                Some("revoke") => {
                    let Some(did) = args.get(2) else {
                        eprintln!("Cách dùng: muop-agent-server local-devices revoke <device-id>");
                        std::process::exit(1);
                    };
                    if let Err(e) = store.remove(did) {
                        eprintln!("Lỗi xóa thiết bị: {e}");
                        std::process::exit(1);
                    }
                    if let Some(cfg) = proxy_tunnel::config::load(&data_dir) {
                        let _ = proxy_tunnel::client::delete_device_key(&cfg, did).await;
                    }
                    println!("🛑 Đã thu hồi thiết bị {did} tại máy local và trên Proxy.");
                }
                _ => eprintln!(
                    "Cách dùng: muop-agent-server local-devices <list|revoke <device-id>>"
                ),
            }
        }
        Some("local-key") if args.get(1).map(String::as_str) == Some("rotate") => {
            if let Err(e) = local_auth::server_key::rotate(&data_dir) {
                eprintln!("Lỗi xoay khóa: {e}");
                std::process::exit(1);
            }
            let store =
                local_auth::store::TrustedDeviceStore::new(data_dir.join("trusted_devices.json"));
            let _ = store.clear_all();
            if let Some(cfg) = proxy_tunnel::config::load(&data_dir) {
                let _ = proxy_tunnel::client::clear_all_device_keys(&cfg).await;
            }
            println!(
                "🔄 Đã xoay khóa máy chủ local (server_key) và vô hiệu hóa toàn bộ thiết bị cũ!"
            );
        }
        _ => {}
    }
}
