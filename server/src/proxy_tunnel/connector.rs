//! Vòng lặp duy trì Reverse Tunnel outbound `WSS + Yamux` từ máy local lên `muop-agent-proxy`:
//! - Tự động refresh `node_access_token` khi gần hết hạn hoặc bị 401.
//! - Mỗi khi kết nối thành công -> đồng bộ toàn bộ `Key_X` của `trusted_devices.json` lên Proxy (Local = Single Source of Truth).
//! - Mỗi inbound Yamux stream từ Proxy -> chạy `copy_bidirectional` thẳng vào internal tunnel listener `127.0.0.1:<internal_port>`
//!   (nơi cưỡng chế middleware Lớp 4 Ed25519 không thể giả mạo bỏ qua!).

use crate::local_auth::LocalAuthManager;
use crate::proxy_tunnel::config::to_ws_tunnel_url;
use crate::proxy_tunnel::ProxyTunnelManager;
use futures_util::future::poll_fn;
use futures_util::{SinkExt, Stream};
use std::io;
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::{Duration, Instant};
use tokio::net::TcpStream;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::http::{header, HeaderValue};
use tokio_tungstenite::tungstenite::Message as WsMsg;
use tokio_util::compat::FuturesAsyncReadCompatExt;

/// Chu kỳ gửi WS Ping tới Proxy.
const KEEPALIVE_INTERVAL: Duration = Duration::from_secs(15);
/// Không nhận được frame nào (kể cả Pong) quá lâu này -> coi tunnel đã chết và nối lại.
/// Nếu thiếu bước này, tunnel bị Proxy/Cloudflare bỏ mà client vẫn tưởng "connected" (treo nửa sống -> 503).
const KEEPALIVE_TIMEOUT: Duration = Duration::from_secs(45);
/// Giới hạn thời gian bắt tay WebSocket để không treo vĩnh viễn khi mạng chập chờn.
const CONNECT_TIMEOUT: Duration = Duration::from_secs(20);

/// Trạng thái keepalive dùng chung giữa vòng điều khiển tunnel và adapter WebSocket.
#[derive(Clone)]
struct WsKeepalive(Arc<KeepaliveInner>);

struct KeepaliveInner {
    epoch: Instant,
    last_rx_ms: AtomicU64,
    ping_due: AtomicBool,
}

impl WsKeepalive {
    fn new() -> Self {
        Self(Arc::new(KeepaliveInner {
            epoch: Instant::now(),
            last_rx_ms: AtomicU64::new(0),
            ping_due: AtomicBool::new(false),
        }))
    }

    fn now_ms(&self) -> u64 {
        self.0.epoch.elapsed().as_millis() as u64
    }

    /// Ghi nhận vừa nhận được một frame từ Proxy.
    fn touch(&self) {
        self.0.last_rx_ms.store(self.now_ms(), Ordering::Relaxed);
    }

    /// Thời gian kể từ frame cuối cùng nhận được.
    fn idle(&self) -> Duration {
        let last = self.0.last_rx_ms.load(Ordering::Relaxed);
        Duration::from_millis(self.now_ms().saturating_sub(last))
    }

    /// Yêu cầu adapter gửi một WS Ping ở lần poll kế tiếp.
    fn request_ping(&self) {
        self.0.ping_due.store(true, Ordering::Relaxed);
    }

    fn take_ping(&self) -> bool {
        self.0.ping_due.swap(false, Ordering::Relaxed)
    }
}

/// Adapter WebSocket client (`tokio-tungstenite`) <-> `futures_util::io::AsyncRead + AsyncWrite` cho Yamux
struct TungsteniteWsIo<S> {
    ws: tokio_tungstenite::WebSocketStream<S>,
    read_buf: Vec<u8>,
    eof: bool,
    keepalive: WsKeepalive,
}

impl<S> TungsteniteWsIo<S>
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin,
{
    fn new(ws: tokio_tungstenite::WebSocketStream<S>, keepalive: WsKeepalive) -> Self {
        keepalive.touch();
        Self {
            ws,
            read_buf: Vec::new(),
            eof: false,
            keepalive,
        }
    }

    /// Gửi WS Ping nếu vòng điều khiển yêu cầu; sink chưa sẵn sàng thì để lần poll sau.
    fn try_send_ping(&mut self, cx: &mut Context<'_>) {
        if !self.keepalive.take_ping() {
            return;
        }
        match Pin::new(&mut self.ws).poll_ready_unpin(cx) {
            Poll::Ready(Ok(())) => {
                if Pin::new(&mut self.ws)
                    .start_send_unpin(WsMsg::Ping(Vec::new().into()))
                    .is_ok()
                {
                    let _ = Pin::new(&mut self.ws).poll_flush_unpin(cx);
                }
            }
            Poll::Ready(Err(_)) => {}
            Poll::Pending => self.keepalive.request_ping(),
        }
    }
}

impl<S> futures_util::io::AsyncRead for TungsteniteWsIo<S>
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin,
{
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut [u8],
    ) -> Poll<io::Result<usize>> {
        self.try_send_ping(cx);
        if !self.read_buf.is_empty() {
            let n = buf.len().min(self.read_buf.len());
            buf[..n].copy_from_slice(&self.read_buf[..n]);
            self.read_buf.drain(..n);
            return Poll::Ready(Ok(n));
        }
        if self.eof {
            return Poll::Ready(Ok(0));
        }
        loop {
            let polled = Pin::new(&mut self.ws).poll_next(cx);
            if matches!(polled, Poll::Ready(Some(Ok(_)))) {
                self.keepalive.touch();
            }
            match polled {
                Poll::Pending => return Poll::Pending,
                Poll::Ready(None) => {
                    self.eof = true;
                    return Poll::Ready(Ok(0));
                }
                Poll::Ready(Some(Err(e))) => {
                    self.eof = true;
                    return Poll::Ready(Err(io::Error::new(io::ErrorKind::BrokenPipe, e)));
                }
                Poll::Ready(Some(Ok(msg))) => match msg {
                    WsMsg::Binary(data) => {
                        if data.is_empty() {
                            continue;
                        }
                        let n = buf.len().min(data.len());
                        buf[..n].copy_from_slice(&data[..n]);
                        if n < data.len() {
                            self.read_buf.extend_from_slice(&data[n..]);
                        }
                        return Poll::Ready(Ok(n));
                    }
                    WsMsg::Close(_) => {
                        self.eof = true;
                        return Poll::Ready(Ok(0));
                    }
                    WsMsg::Ping(_) | WsMsg::Pong(_) | WsMsg::Text(_) | WsMsg::Frame(_) => continue,
                },
            }
        }
    }
}

impl<S> futures_util::io::AsyncWrite for TungsteniteWsIo<S>
where
    S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin,
{
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        if buf.is_empty() {
            return Poll::Ready(Ok(0));
        }
        match Pin::new(&mut self.ws).poll_ready_unpin(cx) {
            Poll::Pending => return Poll::Pending,
            Poll::Ready(Err(e)) => {
                return Poll::Ready(Err(io::Error::new(io::ErrorKind::BrokenPipe, e)));
            }
            Poll::Ready(Ok(())) => {}
        }
        let n = buf.len().min(256 * 1024);
        if let Err(e) =
            Pin::new(&mut self.ws).start_send_unpin(WsMsg::Binary(buf[..n].to_vec().into()))
        {
            return Poll::Ready(Err(io::Error::new(io::ErrorKind::BrokenPipe, e)));
        }
        Poll::Ready(Ok(n))
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.ws)
            .poll_flush_unpin(cx)
            .map_err(|e| io::Error::new(io::ErrorKind::BrokenPipe, e))
    }

    fn poll_close(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.ws)
            .poll_close_unpin(cx)
            .map_err(|e| io::Error::new(io::ErrorKind::BrokenPipe, e))
    }
}

pub fn spawn_tunnel_loop(
    manager: ProxyTunnelManager,
    local_auth: LocalAuthManager,
    internal_target: SocketAddr,
) {
    tokio::spawn(async move {
        let mut backoff_secs = 1u64;
        let mut signal_rx = manager.subscribe_control();

        loop {
            let Some(cfg) = manager.current_config().filter(|c| c.enabled) else {
                manager.set_runtime_state(false, None);
                if signal_rx.changed().await.is_err() {
                    break;
                }
                backoff_secs = 1;
                continue;
            };

            let ws_url = to_ws_tunnel_url(&cfg.proxy_url);
            let req = match build_ws_request(&ws_url, &cfg.node_access_token, &cfg.node_id) {
                Ok(r) => r,
                Err(e) => {
                    manager.set_runtime_state(false, Some(e));
                    tokio::time::sleep(Duration::from_secs(5)).await;
                    continue;
                }
            };

            let connected =
                match tokio::time::timeout(CONNECT_TIMEOUT, tokio_tungstenite::connect_async(req))
                    .await
                {
                    Ok(r) => r.map_err(|e| e.to_string()),
                    Err(_) => Err("Quá thời gian bắt tay WebSocket tới Proxy".to_string()),
                };
            match connected {
                Ok((ws_stream, _)) => {
                    backoff_secs = 1;
                    manager.set_runtime_state(true, None);
                    tracing::info!(
                        proxy = %cfg.proxy_url,
                        node_id = %cfg.node_id,
                        "🔗 Reverse Tunnel WSS+Yamux tới Proxy đã kết nối thành công"
                    );

                    // Đồng bộ lại toàn bộ Key_X -> Edge_Token hash lên Proxy mỗi khi nối tunnel
                    let mgr_sync = manager.clone();
                    let auth_sync = local_auth.clone();
                    tokio::spawn(async move {
                        if let Err(e) = mgr_sync.sync_trusted_devices_to_proxy(&auth_sync).await {
                            tracing::warn!("Không đồng bộ được danh sách thiết bị lên Proxy: {e}");
                        }
                    });

                    let keepalive = WsKeepalive::new();
                    let io = TungsteniteWsIo::new(ws_stream, keepalive.clone());
                    let mut ycfg = yamux::Config::default();
                    ycfg.set_max_num_streams(128);
                    let mut conn = yamux::Connection::new(io, ycfg, yamux::Mode::Server);

                    let mut ping_interval = tokio::time::interval(KEEPALIVE_INTERVAL);
                    ping_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
                    ping_interval.tick().await; // bỏ tick đầu (hoàn thành ngay)

                    loop {
                        tokio::select! {
                            _ = signal_rx.changed() => {
                                tracing::info!("Nhận lệnh thay đổi cấu hình Proxy -> đóng tunnel hiện tại");
                                break;
                            }
                            _ = ping_interval.tick() => {
                                // Gửi WS Ping thật và phát hiện tunnel treo (Proxy/Cloudflare đã bỏ nhưng client chưa biết)
                                if keepalive.idle() > KEEPALIVE_TIMEOUT {
                                    tracing::warn!(
                                        idle_secs = keepalive.idle().as_secs(),
                                        "Tunnel không nhận được keepalive từ Proxy -> đóng để nối lại"
                                    );
                                    manager.set_runtime_state(false, Some("Tunnel không phản hồi keepalive, đang nối lại".into()));
                                    break;
                                }
                                keepalive.request_ping();
                            }
                            inbound = poll_fn(|cx| conn.poll_next_inbound(cx)) => {
                                match inbound {
                                    Some(Ok(stream)) => {
                                        tokio::spawn(async move {
                                            if let Ok(mut local_tcp) = TcpStream::connect(internal_target).await {
                                                let mut y_io = stream.compat();
                                                let _ = tokio::io::copy_bidirectional(&mut y_io, &mut local_tcp).await;
                                            }
                                        });
                                    }
                                    Some(Err(e)) => {
                                        manager.set_runtime_state(false, Some(format!("Mất kết nối tunnel: {e}")));
                                        break;
                                    }
                                    None => {
                                        manager.set_runtime_state(false, Some("Proxy đã đóng kết nối tunnel".into()));
                                        break;
                                    }
                                }
                            }
                        }
                    }
                    let _ = poll_fn(|cx| conn.poll_close(cx)).await;
                }
                Err(e) => {
                    let msg = e.to_string();
                    // Nếu bị 401 (access token hết hạn sau 15 phút) -> tự động xoay refresh token ngay!
                    if msg.contains("401") || msg.contains("Unauthorized") {
                        match manager.refresh_tokens().await {
                            Ok(_) => {
                                tracing::info!(
                                    "🔄 Đã tự động làm mới node_access_token cho Proxy tunnel"
                                );
                                continue;
                            }
                            Err(re) => {
                                manager.set_runtime_state(
                                    false,
                                    Some(format!(
                                        "Hết hạn phiên node trên Proxy ({re}) — cần đăng nhập lại"
                                    )),
                                );
                            }
                        }
                    } else {
                        manager.set_runtime_state(
                            false,
                            Some(format!("Không nối được tới Proxy: {msg}")),
                        );
                    }
                }
            }

            // Chờ backoff (1s -> 15s) hoặc thức dậy ngay nếu người dùng bấm kết nối lại / đăng xuất
            let wait = Duration::from_secs(backoff_secs);
            backoff_secs = (backoff_secs * 2).min(15);
            tokio::select! {
                _ = tokio::time::sleep(wait) => {}
                _ = signal_rx.changed() => { backoff_secs = 1; }
            }
        }
    });
}

fn build_ws_request(
    ws_url: &str,
    access_token: &str,
    node_id: &str,
) -> Result<tokio_tungstenite::tungstenite::http::Request<()>, String> {
    let mut req = ws_url
        .into_client_request()
        .map_err(|e| format!("URL WebSocket tunnel không hợp lệ: {e}"))?;
    req.headers_mut().insert(
        header::AUTHORIZATION,
        HeaderValue::from_str(&format!("Bearer {access_token}"))
            .map_err(|e| format!("Header Authorization lỗi: {e}"))?,
    );
    req.headers_mut().insert(
        "x-node-id",
        HeaderValue::from_str(node_id).map_err(|e| format!("Header X-Node-Id lỗi: {e}"))?,
    );
    req.headers_mut()
        .insert("x-tunnel-proto", HeaderValue::from_static("yamux-v1"));
    Ok(req)
}

#[cfg(test)]
mod keepalive_tests {
    use super::*;

    #[test]
    fn idle_resets_on_touch() {
        let ka = WsKeepalive::new();
        std::thread::sleep(Duration::from_millis(30));
        assert!(ka.idle() >= Duration::from_millis(25));
        ka.touch();
        assert!(ka.idle() < Duration::from_millis(25));
    }

    #[test]
    fn ping_request_is_consumed_once() {
        let ka = WsKeepalive::new();
        assert!(!ka.take_ping());
        ka.request_ping();
        assert!(ka.take_ping());
        assert!(!ka.take_ping());
    }

    #[tokio::test]
    async fn adapter_sends_real_ping_and_counts_pong_as_activity() {
        use futures_util::io::AsyncReadExt;
        use futures_util::StreamExt;
        use tokio::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let (ping_tx, mut ping_rx) = tokio::sync::mpsc::unbounded_channel::<()>();
        tokio::spawn(async move {
            let (tcp, _) = listener.accept().await.unwrap();
            let mut ws = tokio_tungstenite::accept_async(tcp).await.unwrap();
            // Đọc liên tục: tungstenite tự đáp Pong cho Ping của client.
            while let Some(Ok(msg)) = ws.next().await {
                if matches!(msg, WsMsg::Ping(_)) {
                    let _ = ping_tx.send(());
                }
            }
        });

        let (ws, _) = tokio_tungstenite::connect_async(format!("ws://{addr}/"))
            .await
            .unwrap();
        let ka = WsKeepalive::new();
        let mut io = TungsteniteWsIo::new(ws, ka.clone());

        tokio::time::sleep(Duration::from_millis(120)).await;
        assert!(ka.idle() >= Duration::from_millis(100));

        // Mô phỏng vòng điều khiển: yêu cầu ping rồi poll lại luồng đọc (select! tạo lại future mỗi vòng).
        ka.request_ping();
        let mut buf = [0u8; 16];
        for _ in 0..20 {
            let _ = tokio::time::timeout(Duration::from_millis(50), io.read(&mut buf)).await;
            if ping_rx.try_recv().is_ok() && ka.idle() < Duration::from_millis(100) {
                return;
            }
        }
        panic!(
            "không gửi được WS Ping thật hoặc không ghi nhận Pong (idle={:?})",
            ka.idle()
        );
    }
}
