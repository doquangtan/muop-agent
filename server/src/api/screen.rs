//! Điều khiển quay màn hình và tắt server qua REST: menu bar của app macOS dùng; tray Linux gọi trực tiếp `ScreenManager`.

use crate::chat::AppState;
use crate::local_auth::verify::ProxyActorContext;
use crate::screen::input::{canonical_ip, is_supported_key, normalize_key_name, RemoteInputEvent};
use crate::screen::tiles::NextPackets;
use crate::screen::{ScreenStatus, TimedInputEvent};
use axum::{
    body::Body,
    extract::{ConnectInfo, Query, State},
    http::{header, HeaderValue, StatusCode},
    response::{IntoResponse, Response},
    Extension, Json,
};
use base64::{engine::general_purpose::STANDARD as B64_STANDARD, Engine as _};
use futures_util::stream;
use serde::Deserialize;
use serde_json::json;
use std::convert::Infallible;
use std::net::SocketAddr;
use std::time::Duration;

/// Thời gian đợi tối đa của một lần long-poll (ms)
const MAX_FRAME_WAIT_MS: u64 = 10_000;
const DEFAULT_FRAME_WAIT_MS: u64 = 2_500;

#[derive(Deserialize)]
pub struct FrameQuery {
    /// Số thứ tự khung client đã có; server chỉ trả khung mới hơn
    #[serde(default)]
    pub after: u64,
    /// Thời gian đợi (ms) nếu chưa có khung mới
    pub wait: Option<u64>,
}

/// Khung JPEG mới nhất có `seq > after` (dùng cho client Web hoặc tương thích ngược).
/// Đọc từ `TileHub` và nén JPEG toàn khung theo yêu cầu (có cache theo `seq`).
pub async fn handle_screen_frame(
    State(st): State<AppState>,
    Query(q): Query<FrameQuery>,
) -> Response {
    let wait_ms = q
        .wait
        .unwrap_or(DEFAULT_FRAME_WAIT_MS)
        .min(MAX_FRAME_WAIT_MS);
    let tiles = st.screen.tiles();
    let has_newer = {
        let mut rx = tiles.subscribe();
        tokio::time::timeout(
            Duration::from_millis(wait_ms),
            rx.wait_for(|&seq| seq > q.after),
        )
        .await
        .map(|r| r.is_ok())
        .unwrap_or(false)
    };
    if !has_newer {
        return StatusCode::NO_CONTENT.into_response();
    }
    let jpeg_res = tokio::task::spawn_blocking(move || tiles.latest_full_jpeg()).await;
    match jpeg_res.ok().flatten() {
        Some((seq, jpeg)) => (
            StatusCode::OK,
            [
                (header::CONTENT_TYPE, HeaderValue::from_static("image/jpeg")),
                (header::CACHE_CONTROL, HeaderValue::from_static("no-store")),
                (
                    header::HeaderName::from_static("x-frame-seq"),
                    HeaderValue::from(seq),
                ),
            ],
            (*jpeg).clone(),
        )
            .into_response(),
        None => StatusCode::NO_CONTENT.into_response(),
    }
}

/// Luồng nhị phân cập nhật ô bẩn 1080p (`GET /api/screen/tiles`, `application/octet-stream`).
/// Client mới nhận ngay 1 khung FULL 1080p, sau đó chỉ nhận các ô 128×128 thực sự thay đổi (~3–18 KB/khung).
/// Nếu mạng chậm tụt quá lịch sử, tự động gửi lại 1 khung FULL mới để không bao giờ rách hình hay dồn trễ.
pub async fn handle_screen_tiles(State(st): State<AppState>) -> Response {
    let hub = st.screen.tiles();
    let rx = hub.subscribe();
    let stream = stream::unfold(
        (hub, rx, 0u64, true),
        |(hub, mut rx, mut last_seq, first)| async move {
            if first {
                let hub_clone = hub.clone();
                let initial = tokio::task::spawn_blocking(move || hub_clone.next_for(0))
                    .await
                    .ok()
                    .flatten();
                if let Some(next) = initial {
                    let (seq, bytes) = flatten_next_packets(next);
                    last_seq = seq;
                    return Some((Ok::<Vec<u8>, Infallible>(bytes), (hub, rx, last_seq, false)));
                }
            }
            loop {
                if rx.changed().await.is_err() {
                    return None;
                }
                let after = last_seq;
                // Nhánh nhanh: gửi ngay gói delta đã nén sẵn trên luồng async (không tốn spawn_blocking mỗi khung)
                let next = match hub.try_next_fast(after) {
                    Ok(found) => found,
                    Err(()) => {
                        let hub_clone = hub.clone();
                        tokio::task::spawn_blocking(move || hub_clone.next_for(after))
                            .await
                            .ok()
                            .flatten()
                    }
                };
                if let Some(next) = next {
                    let (seq, bytes) = flatten_next_packets(next);
                    last_seq = seq;
                    return Some((Ok::<Vec<u8>, Infallible>(bytes), (hub, rx, last_seq, false)));
                }
            }
        },
    );

    (
        StatusCode::OK,
        [
            (
                header::CONTENT_TYPE,
                HeaderValue::from_static("application/octet-stream"),
            ),
            (header::CACHE_CONTROL, HeaderValue::from_static("no-store")),
            (
                header::HeaderName::from_static("x-accel-buffering"),
                HeaderValue::from_static("no"),
            ),
        ],
        Body::from_stream(stream),
    )
        .into_response()
}

fn flatten_next_packets(next: NextPackets) -> (u64, Vec<u8>) {
    match next {
        NextPackets::ResyncFull { seq, wire } => (seq, (*wire).clone()),
        NextPackets::Packets(pkts) => {
            let last_seq = pkts.last().map(|p| p.seq).unwrap_or(0);
            if pkts.len() == 1 {
                return (last_seq, (*pkts[0].wire).clone());
            }
            let total: usize = pkts.iter().map(|p| p.wire.len()).sum();
            let mut out = Vec::with_capacity(total);
            for p in pkts {
                out.extend_from_slice(&p.wire);
            }
            (last_seq, out)
        }
    }
}

/// Đóng gói một phần `multipart/x-mixed-replace` cho khung JPEG (kèm `Content-Length` để client tách cực nhanh)
pub fn encode_multipart_frame(seq: u64, jpeg: &[u8]) -> Vec<u8> {
    let header = format!(
        "--muopframe\r\nContent-Type: image/jpeg\r\nContent-Length: {}\r\nX-Frame-Seq: {seq}\r\n\r\n",
        jpeg.len()
    );
    let mut out = Vec::with_capacity(header.len() + jpeg.len() + 2);
    out.extend_from_slice(header.as_bytes());
    out.extend_from_slice(jpeg);
    out.extend_from_slice(b"\r\n");
    out
}

/// Đẩy khung JPEG liên tục qua một kết nối HTTP duy nhất (`multipart/x-mixed-replace`).
/// Không tốn RTT hỏi từng khung như long-poll; `watch::Receiver` tự động bỏ khung cũ nếu mạng chậm
/// để luôn giữ độ trễ thấp nhất khi điều khiển từ xa.
pub async fn handle_screen_stream(State(st): State<AppState>) -> Response {
    let rx = st.screen.frames().subscribe();
    let stream = stream::unfold(
        (rx, 0u64, true),
        |(mut rx, mut last_seq, first)| async move {
            if first {
                let current = rx.borrow_and_update().clone();
                if let Some(frame) = current {
                    last_seq = frame.seq;
                    let chunk = encode_multipart_frame(frame.seq, &frame.jpeg);
                    return Some((Ok::<Vec<u8>, Infallible>(chunk), (rx, last_seq, false)));
                }
            }
            loop {
                if rx.changed().await.is_err() {
                    return None;
                }
                let current = rx.borrow_and_update().clone();
                if let Some(frame) = current {
                    if frame.seq > last_seq {
                        last_seq = frame.seq;
                        let chunk = encode_multipart_frame(frame.seq, &frame.jpeg);
                        return Some((Ok::<Vec<u8>, Infallible>(chunk), (rx, last_seq, false)));
                    }
                }
            }
        },
    );

    (
        StatusCode::OK,
        [
            (
                header::CONTENT_TYPE,
                HeaderValue::from_static("multipart/x-mixed-replace; boundary=muopframe"),
            ),
            (header::CACHE_CONTROL, HeaderValue::from_static("no-store")),
            (
                header::HeaderName::from_static("x-accel-buffering"),
                HeaderValue::from_static("no"),
            ),
        ],
        Body::from_stream(stream),
    )
        .into_response()
}

/// Trạng thái quay màn hình hiện tại
pub async fn handle_screen_status(State(st): State<AppState>) -> Json<ScreenStatus> {
    Json(st.screen.status())
}

/// Bật nếu đang tắt, tắt nếu đang bật. Trả trạng thái ngay (có thể còn `starting`; client hỏi lại).
pub async fn handle_screen_toggle(State(st): State<AppState>) -> Json<ScreenStatus> {
    tracing::info!("📺 REST POST /api/screen/toggle");
    st.screen.toggle();
    Json(st.screen.status())
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MacDisplaysBody {
    granted: Vec<usize>,
}

/// GET /api/screen/displays (macOS): mọi màn hình quay được, kèm màn nào được cấp trong tray và màn đang quay
pub async fn handle_screen_displays(State(st): State<AppState>) -> Json<serde_json::Value> {
    let status = st.screen.status();
    let granted = st.screen.mac_granted_snapshot();
    let active = status.streaming.then_some(status.active_screen);
    match st.screen.mac_displays().await {
        Ok(list) => {
            let displays: Vec<serde_json::Value> = list
                .iter()
                .enumerate()
                .map(|(i, d)| {
                    json!({
                        "index": i,
                        "name": d.name,
                        "width": d.width,
                        "height": d.height,
                        "granted": granted.as_ref().map_or(true, |g| g.contains(&i)),
                        "active": active == Some(i),
                    })
                })
                .collect();
            Json(json!({ "ok": true, "displays": displays }))
        }
        Err(error) => Json(json!({ "ok": false, "error": error, "displays": [] })),
    }
}

/// POST /api/screen/displays (macOS): đặt danh sách màn hình được cấp `{granted: [index...]}`
pub async fn handle_screen_displays_set(
    State(st): State<AppState>,
    Json(body): Json<MacDisplaysBody>,
) -> Json<serde_json::Value> {
    tracing::info!(
        "📺 REST POST /api/screen/displays (granted={:?})",
        body.granted
    );
    match st.screen.mac_set_granted(body.granted).await {
        Ok(status) => Json(json!({ "ok": true, "status": status })),
        Err(error) => Json(json!({ "ok": false, "error": error, "status": st.screen.status() })),
    }
}

/// Yêu cầu bật quyền điều khiển chuột và bàn phím từ xa cho luồng màn hình.
pub async fn handle_screen_enable_control(State(st): State<AppState>) -> Json<ScreenStatus> {
    tracing::info!("📺 REST POST /api/screen/enable-control");
    Json(st.screen.enable_control().await)
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct AuthorizePointerBody {
    #[serde(default, deserialize_with = "deserialize_reason")]
    reason: String,
}

pub async fn handle_screen_authorize_pointer(
    State(state): State<AppState>,
    actor: Option<Extension<ProxyActorContext>>,
    body: Option<Json<AuthorizePointerBody>>,
) -> Response {
    if actor.is_some_and(|Extension(ctx)| ctx.role == "viewer") {
        return (
            StatusCode::FORBIDDEN,
            Json(json!({"ok": false, "error": super::desktop::VIEWER_ERROR})),
        )
            .into_response();
    }
    let reason = body.map(|b| b.0.reason).unwrap_or_default();
    Json(authorize_remote_pointer(&state, &reason).await).into_response()
}

pub(crate) async fn authorize_remote_pointer(state: &AppState, reason: &str) -> serde_json::Value {
    let reason = if reason.is_empty() {
        "Điều khiển từ xa qua ứng dụng"
    } else {
        reason
    };
    match state
        .screen
        .authorize_pointer_access("remote", reason, 1)
        .await
    {
        Ok(policy) => json!({"ok": true, "policy": policy}),
        Err(error) => {
            let policy = crate::desktop::policy::current().await.unwrap_or_default();
            json!({"ok": false, "policy": policy, "error": error})
        }
    }
}

fn default_true() -> bool {
    true
}

fn default_capture_wait_ms() -> u64 {
    DEFAULT_FRAME_WAIT_MS
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct ScreenStartBody {
    #[serde(default = "default_true")]
    pub with_control: bool,
    #[serde(default)]
    pub reselect: bool,
    #[serde(default)]
    pub screen_index: Option<usize>,
    /// Quay riêng một cửa sổ (id từ `GET /api/screen/windows`) thay vì cả màn hình
    #[serde(default)]
    pub window_id: Option<u64>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenSelectBody {
    /// Chỉ số màn hình; bỏ trống khi chọn cửa sổ
    #[serde(default)]
    pub index: Option<usize>,
    /// Id cửa sổ cần quay riêng
    #[serde(default)]
    pub window_id: Option<u64>,
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct ScreenCaptureBody {
    #[serde(default = "default_true")]
    pub auto_start: bool,
    #[serde(default)]
    pub wait_newer: bool,
    #[serde(default = "default_capture_wait_ms")]
    pub wait_ms: u64,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CoordUnit {
    #[default]
    Normalized,
    Pixel,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenInputItem {
    #[serde(flatten)]
    pub event: RemoteInputEvent,
    #[serde(default)]
    pub delay_ms: Option<u64>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenInputBody {
    #[serde(default = "default_true")]
    pub auto_enable_control: bool,
    /// Chỉ bấm qua trợ năng (AXPress) tại điểm click, không đưa con trỏ thật tới đó; lỗi nếu không bấm được.
    #[serde(default)]
    pub ax_only: bool,
    #[serde(default, deserialize_with = "deserialize_reason")]
    pub reason: String,
    #[serde(default)]
    pub unit: CoordUnit,
    #[serde(default)]
    pub events: Vec<ScreenInputItem>,
}

fn deserialize_reason<'de, D: serde::Deserializer<'de>>(de: D) -> Result<String, D::Error> {
    let reason = Option::<String>::deserialize(de)?.unwrap_or_default();
    Ok(reason.trim().chars().take(200).collect())
}

impl ScreenInputBody {
    fn has_pointer(&self) -> bool {
        self.events.iter().any(|item| item.event.is_pointer())
    }
}

fn to_norm(val: f64, span: u32, unit: CoordUnit) -> Result<f64, String> {
    if !val.is_finite() {
        return Err("Toạ độ không hợp lệ".to_string());
    }
    match unit {
        CoordUnit::Normalized => Ok(val.clamp(0.0, 1.0)),
        CoordUnit::Pixel => {
            if span == 0 {
                return Err("Chưa biết kích thước màn hình để quy đổi toạ độ pixel".to_string());
            }
            Ok((val / span as f64).clamp(0.0, 1.0))
        }
    }
}

/// Chuẩn hoá tên phím và toạ độ (pixel → [0.0, 1.0]) cho một danh sách sự kiện điều khiển.
pub fn resolve_input_events(
    items: Vec<ScreenInputItem>,
    unit: CoordUnit,
    width: u32,
    height: u32,
) -> Result<Vec<TimedInputEvent>, String> {
    let mut out = Vec::with_capacity(items.len());
    for item in items {
        let delay_ms = item.delay_ms.unwrap_or(0);
        let event = match item.event {
            RemoteInputEvent::Move { x, y } => RemoteInputEvent::Move {
                x: to_norm(x, width, unit)?,
                y: to_norm(y, height, unit)?,
            },
            RemoteInputEvent::MouseDown { button, x, y } => RemoteInputEvent::MouseDown {
                button,
                x: x.map(|v| to_norm(v, width, unit)).transpose()?,
                y: y.map(|v| to_norm(v, height, unit)).transpose()?,
            },
            RemoteInputEvent::MouseUp { button, x, y } => RemoteInputEvent::MouseUp {
                button,
                x: x.map(|v| to_norm(v, width, unit)).transpose()?,
                y: y.map(|v| to_norm(v, height, unit)).transpose()?,
            },
            RemoteInputEvent::KeyDown { key, text } => {
                let norm = normalize_key_name(&key);
                if !is_supported_key(&norm) && text.as_deref().unwrap_or("").is_empty() {
                    return Err(format!("Phím không được hỗ trợ: {key}"));
                }
                RemoteInputEvent::KeyDown { key: norm, text }
            }
            RemoteInputEvent::KeyUp { key } => {
                let norm = normalize_key_name(&key);
                if !is_supported_key(&norm) {
                    return Err(format!("Phím không được hỗ trợ: {key}"));
                }
                RemoteInputEvent::KeyUp { key: norm }
            }
            other => other,
        };
        out.push(TimedInputEvent { event, delay_ms });
    }
    Ok(out)
}

/// POST /api/screen/start: bật (hoặc mở lại chọn nhiều màn hình với `reselect=true`) luồng quay màn hình
pub async fn handle_screen_start(
    State(st): State<AppState>,
    body: Option<Json<ScreenStartBody>>,
) -> Json<serde_json::Value> {
    let req = body.map(|b| b.0).unwrap_or_default();
    tracing::info!(
        "📺 REST POST /api/screen/start (with_control={}, reselect={}, screen_index={:?})",
        req.with_control,
        req.reselect,
        req.screen_index
    );
    if let Some(window_id) = req.window_id {
        return select_window_response(&st, window_id).await;
    }
    let status = st
        .screen
        .ensure_started_opts(req.with_control, req.reselect, req.screen_index)
        .await;
    let ok = status.streaming || status.starting || status.error.is_empty();
    let error = if ok {
        String::new()
    } else {
        status.error.clone()
    };
    Json(json!({
        "ok": ok,
        "error": error,
        "status": status,
    }))
}

/// POST /api/screen/select: chuyển màn hình đang stream (0, 1, ...)
pub async fn handle_screen_select(
    State(st): State<AppState>,
    Json(body): Json<ScreenSelectBody>,
) -> Json<serde_json::Value> {
    if let Some(window_id) = body.window_id {
        return select_window_response(&st, window_id).await;
    }
    let Some(index) = body.index else {
        return Json(json!({
            "ok": false,
            "error": "Thiếu tham số index hoặc windowId",
            "status": st.screen.status(),
        }));
    };
    match st.screen.select_screen(index).await {
        Ok(status) => Json(json!({
            "ok": true,
            "status": status,
        })),
        Err(error) => Json(json!({
            "ok": false,
            "error": error,
            "status": st.screen.status(),
        })),
    }
}

async fn select_window_response(st: &AppState, window_id: u64) -> Json<serde_json::Value> {
    tracing::info!("📺 Chọn quay riêng cửa sổ {window_id}");
    match st.screen.select_window(window_id).await {
        Ok(status) => Json(json!({ "ok": true, "error": "", "status": status })),
        Err(error) => Json(json!({
            "ok": false,
            "error": error,
            "status": st.screen.status(),
        })),
    }
}

/// GET /api/screen/windows: cửa sổ có thể quay riêng (`needsExtension` khi thiếu tiện ích GNOME)
pub async fn handle_screen_windows(State(st): State<AppState>) -> Json<serde_json::Value> {
    match st.screen.list_windows().await {
        Ok(windows) => Json(json!({
            "ok": true,
            "windows": windows,
            "activeWindow": st.screen.status().active_window,
        })),
        Err(e) => Json(json!({
            "ok": false,
            "error": e.message,
            "needsExtension": e.needs_extension,
            "windows": [],
        })),
    }
}

/// GET /api/screen/screens: danh sách các màn hình trong phiên stream hiện tại
pub async fn handle_screen_list(State(st): State<AppState>) -> Json<serde_json::Value> {
    let status = st.screen.status();
    Json(json!({
        "ok": true,
        "activeScreen": status.active_screen,
        "screens": status.screens,
    }))
}

/// POST /api/screen/stop: tắt luồng quay màn hình
pub async fn handle_screen_stop(State(st): State<AppState>) -> Json<serde_json::Value> {
    tracing::info!("📺 REST POST /api/screen/stop");
    st.screen.stop().await;
    Json(json!({
        "ok": true,
        "status": st.screen.status(),
    }))
}

/// POST /api/screen/capture: chụp khung hình JPEG hiện tại (tự bật stream nếu `autoStart=true`)
pub async fn handle_screen_capture(
    State(st): State<AppState>,
    body: Option<Json<ScreenCaptureBody>>,
) -> Json<serde_json::Value> {
    let req = body.map(|b| b.0).unwrap_or_default();
    match st
        .screen
        .capture_jpeg(req.auto_start, req.wait_newer, req.wait_ms)
        .await
    {
        Ok(frame) => Json(json!({
            "ok": true,
            "seq": frame.seq,
            "width": frame.width,
            "height": frame.height,
            "changed": frame.changed,
            "viewerUrl": frame.viewer_url,
            "controlAvailable": frame.control_available,
            "mimeType": "image/jpeg",
            "imageBase64": B64_STANDARD.encode(&frame.jpeg),
        })),
        Err(error) => Json(json!({
            "ok": false,
            "error": error,
            "status": st.screen.status(),
        })),
    }
}

/// POST /api/screen/input: điều khiển chuột & bàn phím trên chính máy hiện tại (chỉ chấp nhận từ loopback cho MCP,
/// không bị chặn loopback như socket của app).
pub async fn handle_screen_input(
    State(st): State<AppState>,
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    actor: Option<Extension<ProxyActorContext>>,
    Json(body): Json<ScreenInputBody>,
) -> Response {
    let pointer = body.has_pointer();
    let ax_only = body.ax_only;
    // Kết nối nội bộ của Reverse Tunnel cũng có địa chỉ loopback.
    if actor.is_some_and(|Extension(ctx)| ctx.via_proxy) || !canonical_ip(addr.ip()).is_loopback() {
        return (
            StatusCode::FORBIDDEN,
            Json(json!({
                "ok": false,
                "pointer": pointer,
                "error": "REST /api/screen/input chỉ cho phép gọi từ máy cục bộ (MCP)",
            })),
        )
            .into_response();
    }
    if body.events.is_empty() {
        return Json(json!({
            "ok": false,
            "pointer": pointer,
            "error": "Danh sách events không được rỗng",
        }))
        .into_response();
    }
    if let Err(error) = st
        .screen
        .authorize_mcp_input(pointer, &body.reason, body.events.len())
        .await
    {
        return Json(json!({
            "ok": false,
            "pointer": pointer,
            "error": error,
        }))
        .into_response();
    }
    if body.auto_enable_control {
        if let Err(error) = st.screen.ensure_control_ready().await {
            return Json(json!({
                "ok": false,
                "pointer": pointer,
                "error": error,
                "status": st.screen.status(),
            }))
            .into_response();
        }
    }
    let current = st.screen.status();
    let events = match resolve_input_events(body.events, body.unit, current.width, current.height) {
        Ok(ev) => ev,
        Err(error) => {
            return Json(json!({
                "ok": false,
                "pointer": pointer,
                "error": error,
            }))
            .into_response();
        }
    };
    let count = events.len();
    match st
        .screen
        .execute_input_batch("mcp-local", false, events, ax_only)
        .await
    {
        Ok(status) => Json(json!({
            "ok": true,
            "pointer": pointer,
            "applied": count,
            "status": status,
        }))
        .into_response(),
        Err(error) => Json(json!({
            "ok": false,
            "pointer": pointer,
            "error": error,
            "status": st.screen.status(),
        }))
        .into_response(),
    }
}

/// Tắt server theo yêu cầu của menu bar. Trả lời trước, rồi dừng quay màn hình (để ffmpeg con không bị bỏ lại)
/// và thoát mã 0. Client đang kết nối sẽ bị ngắt; mở lại app thì khởi động lại server.
pub async fn handle_server_shutdown(State(st): State<AppState>) -> Json<serde_json::Value> {
    let screen = st.screen.clone();
    tokio::spawn(async move {
        // Chờ để phản hồi HTTP kịp gửi đi trước khi tiến trình thoát
        tokio::time::sleep(Duration::from_millis(300)).await;
        screen.stop().await;
        let _ = tokio::task::spawn_blocking(crate::agy_account::shutdown_hub).await;
        // Tắt hẳn: dừng phiên D-Bus/keyring của mọi tài khoản sandbox (restart thì KHÔNG làm vậy)
        let _ = tokio::task::spawn_blocking(crate::agy_sandbox::stop_all_sessions).await;
        tracing::info!("🛑 Nhận lệnh dừng server từ menu bar, đang thoát");
        std::process::exit(0);
    });
    Json(serde_json::json!({ "ok": true }))
}

/// Mã thoát khi máy chủ được yêu cầu khởi động lại. Khác 0 nên LaunchAgent (`KeepAlive.SuccessfulExit = false`)
/// tự bật lại; "Dừng máy chủ" dùng mã 0 nên không bị bật lại.
pub const RESTART_EXIT_CODE: i32 = 75;

/// POST /api/server/restart: dừng quay màn hình rồi thoát với mã khác 0 để launchd khởi động lại máy chủ.
/// Chạy ngoài launchd (nohup) thì máy chủ chỉ thoát, cần khởi động lại tay.
pub async fn handle_server_restart(State(st): State<AppState>) -> Json<serde_json::Value> {
    let screen = st.screen.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(300)).await;
        screen.stop().await;
        let _ = tokio::task::spawn_blocking(crate::agy_account::shutdown_hub).await;
        tracing::info!(
            "🔄 Nhận lệnh khởi động lại máy chủ từ menu bar, đang thoát để launchd bật lại"
        );
        std::process::exit(RESTART_EXIT_CODE);
    });
    Json(serde_json::json!({ "ok": true }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn tunnel_viewer_cannot_authorize_pointer_or_use_mcp_loopback() {
        use axum::http::Request;
        use tower::Service;
        let (_, io) = socketioxide::SocketIo::new_layer();
        let mut app = crate::api::router().with_state::<()>(AppState::new(io));
        for path in ["authorize-pointer", "input"] {
            let req = Request::post(format!("/api/screen/{path}"))
                .extension(ConnectInfo("127.0.0.1:42".parse::<SocketAddr>().unwrap()))
                .extension(ProxyActorContext {
                    role: "viewer".into(),
                    via_proxy: true,
                    device_id: "test".into(),
                })
                .header("content-type", "application/json")
                .body(Body::from("{}"))
                .unwrap();
            assert_eq!(app.call(req).await.unwrap().status(), StatusCode::FORBIDDEN);
        }
    }

    #[test]
    fn reason_is_optional_and_limited_to_200_unicode_characters() {
        for (body, expected) in [
            (json!({"legacy": 1}), String::new()),
            (json!({"reason": null}), String::new()),
            (json!({"reason": "   "}), String::new()),
            (json!({"reason": "  Đồ thị  "}), "Đồ thị".to_owned()),
            (json!({"reason": "ướ".repeat(100)}), "ướ".repeat(100)),
            (json!({"reason": "🖱".repeat(201)}), "🖱".repeat(200)),
        ] {
            let auth: AuthorizePointerBody = serde_json::from_value(body.clone()).unwrap();
            assert_eq!(auth.reason, expected);
            let request: ScreenInputBody = serde_json::from_value(body).unwrap();
            assert_eq!(request.reason, expected);
        }
    }

    #[test]
    fn detects_each_pointer_event_in_a_mixed_batch() {
        let mut body: ScreenInputBody = serde_json::from_value(json!({
            "events": [
                {"type": "key_down", "key": "a"},
                {"type": "key_up", "key": "a"},
                {"type": "text", "text": "Mướp"},
                {"type": "release_all"}
            ]
        }))
        .unwrap();
        assert!(!body.has_pointer());
        for event in [
            json!({"type": "move", "x": 0.1, "y": 0.2}),
            json!({"type": "mouse_down", "button": "left"}),
            json!({"type": "mouse_up", "button": "left"}),
            json!({"type": "scroll", "dy": 1.0}),
        ] {
            body.events.push(serde_json::from_value(event).unwrap());
            assert!(body.has_pointer());
            body.events.pop();
        }
    }

    #[test]
    fn encodes_multipart_jpeg_frame_with_length_and_seq() {
        let chunk = encode_multipart_frame(42, &[0xFF, 0xD8, 0xFF, 0xD9]);
        let expected_head =
            b"--muopframe\r\nContent-Type: image/jpeg\r\nContent-Length: 4\r\nX-Frame-Seq: 42\r\n\r\n";
        assert!(chunk.starts_with(expected_head));
        assert_eq!(
            &chunk[expected_head.len()..],
            &[0xFF, 0xD8, 0xFF, 0xD9, b'\r', b'\n']
        );
    }

    #[test]
    fn resolves_pixel_coordinates_and_key_aliases() {
        let items = vec![
            ScreenInputItem {
                event: RemoteInputEvent::Move { x: 960.0, y: 540.0 },
                delay_ms: Some(10),
            },
            ScreenInputItem {
                event: RemoteInputEvent::KeyDown {
                    key: "ctrl".into(),
                    text: None,
                },
                delay_ms: None,
            },
            ScreenInputItem {
                event: RemoteInputEvent::KeyUp { key: "c".into() },
                delay_ms: None,
            },
        ];
        let resolved = resolve_input_events(items, CoordUnit::Pixel, 1920, 1080).unwrap();
        assert_eq!(resolved[0].event, RemoteInputEvent::Move { x: 0.5, y: 0.5 });
        assert_eq!(resolved[0].delay_ms, 10);
        assert_eq!(
            resolved[1].event,
            RemoteInputEvent::KeyDown {
                key: "ControlLeft".into(),
                text: None,
            }
        );
        assert_eq!(
            resolved[2].event,
            RemoteInputEvent::KeyUp { key: "KeyC".into() }
        );
    }

    #[test]
    fn rejects_unsupported_key_and_zero_screen_size_for_pixels() {
        let bad_key = vec![ScreenInputItem {
            event: RemoteInputEvent::KeyDown {
                key: "InvalidKeyXYZ".into(),
                text: None,
            },
            delay_ms: None,
        }];
        assert!(resolve_input_events(bad_key, CoordUnit::Normalized, 1920, 1080).is_err());

        let px = vec![ScreenInputItem {
            event: RemoteInputEvent::Move { x: 100.0, y: 100.0 },
            delay_ms: None,
        }];
        assert!(resolve_input_events(px, CoordUnit::Pixel, 0, 0).is_err());
    }
}
