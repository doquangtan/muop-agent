//! Điều khiển quay màn hình và tắt server qua REST: menu bar của app macOS dùng; tray Linux gọi trực tiếp `ScreenManager`.

use crate::chat::AppState;
use crate::local_auth::verify::ProxyActorContext;
use crate::screen::input::{
    canonical_ip, is_supported_key, normalize_key_name, summarize_events_redacted, RemoteInputEvent,
};
use crate::screen::tiles::NextPackets;
use crate::screen::{ResumeOutcome, ScreenStatus, TimedInputEvent};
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

/// `GET /api/screen/uinput-status`: kiểm tra trạng thái cài đặt dịch vụ uinput mở khóa màn hình
/// (chỉ đọc tệp/socket, không phát phím) và trả về lệnh bash cài đặt để người dùng sao chép hoặc chạy.
pub async fn handle_screen_uinput_status() -> Response {
    match tokio::task::spawn_blocking(crate::screen::uinput_install::inspect_uinput_status).await {
        Ok(status) => (StatusCode::OK, Json(status)).into_response(),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({
                "ok": false,
                "supported": cfg!(target_os = "linux"),
                "state": "unknown",
                "socketPath": "",
                "installCommand": "",
                "detail": format!("Không kiểm tra được trạng thái uinput: {e}"),
            })),
        )
            .into_response(),
    }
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
    st.screen.refresh_lock_state().await;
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

/// Giới hạn số sự kiện tối đa trong một lô phím bí mật (`screen:secret-input`).
pub const MAX_SECRET_INPUT_EVENTS: usize = 256;

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenInputItem {
    #[serde(flatten)]
    pub event: RemoteInputEvent,
    #[serde(default)]
    pub delay_ms: Option<u64>,
}

/// Payload của sự kiện socket `screen:secret-input` (nhập PIN/mật khẩu từ xa qua Socket.IO).
#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SecretInputRequest {
    #[serde(default = "default_true")]
    pub auto_enable_control: bool,
    #[serde(default)]
    pub events: Vec<ScreenInputItem>,
}

impl std::fmt::Debug for SecretInputRequest {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SecretInputRequest")
            .field("auto_enable_control", &self.auto_enable_control)
            .field("event_count", &self.events.len())
            .finish()
    }
}

/// Giải mã payload `screen:secret-input` mà không bao giờ lộ giá trị thô (key/text) trong lỗi.
pub fn parse_secret_input_request(data: serde_json::Value) -> Result<SecretInputRequest, String> {
    serde_json::from_value::<SecretInputRequest>(data)
        .map_err(|_| "Dữ liệu sự kiện phím không hợp lệ.".to_string())
}

/// Kiểm tra và chuẩn hoá lô sự kiện phím bí mật: chỉ cho phép `KeyDown`/`KeyUp`/`Text`,
/// giới hạn tối đa [`MAX_SECRET_INPUT_EVENTS`] sự kiện, dùng lại [`resolve_input_events`].
pub fn resolve_secret_input_events(
    items: Vec<ScreenInputItem>,
) -> Result<Vec<TimedInputEvent>, String> {
    if items.is_empty() {
        return Err("Danh sách sự kiện phím không được rỗng.".to_string());
    }
    if items.len() > MAX_SECRET_INPUT_EVENTS {
        return Err(format!(
            "Lô phím bí mật vượt quá giới hạn tối đa {MAX_SECRET_INPUT_EVENTS} sự kiện."
        ));
    }
    for item in &items {
        if item.event.is_pointer() {
            return Err("Lô phím bí mật không chấp nhận sự kiện con trỏ.".to_string());
        }
        if !matches!(
            item.event,
            RemoteInputEvent::KeyDown { .. }
                | RemoteInputEvent::KeyUp { .. }
                | RemoteInputEvent::Text { .. }
        ) {
            return Err("Lô phím bí mật chỉ chấp nhận sự kiện bàn phím.".to_string());
        }
    }
    resolve_input_events(items, CoordUnit::Normalized, 0, 0)
}

#[derive(Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenInputBody {
    #[serde(default = "default_true")]
    pub auto_enable_control: bool,
    /// Chỉ bấm qua trợ năng (AXPress) tại điểm click, không đưa con trỏ thật tới đó; lỗi nếu không bấm được.
    #[serde(default)]
    pub ax_only: bool,
    /// Đánh dấu lô phím nhạy cảm (ví dụ mã PIN/mật khẩu): không ghi nội dung vào log/ledger/phản hồi.
    #[serde(default)]
    pub secret: bool,
    #[serde(default, deserialize_with = "deserialize_reason")]
    pub reason: String,
    #[serde(default)]
    pub unit: CoordUnit,
    #[serde(default)]
    pub events: Vec<ScreenInputItem>,
}

impl std::fmt::Debug for ScreenInputBody {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ScreenInputBody")
            .field("auto_enable_control", &self.auto_enable_control)
            .field("ax_only", &self.ax_only)
            .field("secret", &self.secret)
            .field("reason", &if self.secret { "***" } else { &self.reason })
            .field("unit", &self.unit)
            .field("event_count", &self.events.len())
            .finish()
    }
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
                    return Err("Phím không được hỗ trợ: ***".to_string());
                }
                RemoteInputEvent::KeyDown { key: norm, text }
            }
            RemoteInputEvent::KeyUp { key } => {
                let norm = normalize_key_name(&key);
                if !is_supported_key(&norm) {
                    return Err("Phím không được hỗ trợ: ***".to_string());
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
    st.screen.set_want_stream(true);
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

/// POST /api/screen/resume: khôi phục luồng quay sau khi máy dậy từ sleep/suspend (idempotent).
/// Chấp nhận gọi từ loopback (menu bar macOS) hoặc bất kỳ client nào.
pub async fn handle_screen_resume(State(st): State<AppState>) -> Json<serde_json::Value> {
    tracing::info!("📺 REST POST /api/screen/resume");
    match st.screen.resume_after_wake().await {
        ResumeOutcome::SkippedNotWanted | ResumeOutcome::AlreadyActive => Json(json!({
            "ok": true,
            "resumed": false,
            "error": "",
            "status": st.screen.status(),
        })),
        ResumeOutcome::Resumed => Json(json!({
            "ok": true,
            "resumed": true,
            "error": "",
            "status": st.screen.status(),
        })),
        ResumeOutcome::Failed(error) => Json(json!({
            "ok": false,
            "resumed": false,
            "error": error,
            "status": st.screen.status(),
        })),
    }
}

/// POST /api/screen/wake-display: đánh thức màn hình khi máy còn thức nhưng màn đã tắt (mức A).
/// Linux dùng kênh điều khiển chuột hiện có (dịch 1 px rồi trả lại); macOS chạy `caffeinate -u -t 5`.
pub async fn handle_screen_wake_display(State(st): State<AppState>) -> Json<serde_json::Value> {
    tracing::info!("📺 REST POST /api/screen/wake-display");
    match st.screen.wake_display().await {
        Ok(()) => Json(json!({
            "ok": true,
            "error": "",
            "status": st.screen.status(),
        })),
        Err(error) => Json(json!({
            "ok": false,
            "error": error,
            "status": st.screen.status(),
        })),
    }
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
/// không bị chặn loopback như socket của app; client từ xa dùng Socket.IO `screen:input` / `screen:secret-input`).
pub async fn handle_screen_input(
    State(st): State<AppState>,
    ConnectInfo(addr): ConnectInfo<SocketAddr>,
    actor: Option<Extension<ProxyActorContext>>,
    Json(body): Json<ScreenInputBody>,
) -> Response {
    let pointer = body.has_pointer();
    let ax_only = body.ax_only;
    let secret = body.secret;
    // Kết nối nội bộ của Reverse Tunnel cũng có địa chỉ loopback.
    if actor.is_some_and(|Extension(ctx)| ctx.via_proxy) || !canonical_ip(addr.ip()).is_loopback() {
        return (
            StatusCode::FORBIDDEN,
            Json(json!({
                "ok": false,
                "pointer": pointer,
                "error": "REST /api/screen/input chỉ cho phép gọi từ máy cục bộ (MCP); điều khiển từ xa dùng Socket.IO.",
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
    let summary = {
        let raw_events: Vec<RemoteInputEvent> =
            body.events.iter().map(|i| i.event.clone()).collect();
        summarize_events_redacted(&raw_events, secret)
    };
    tracing::debug!("📺 REST POST /api/screen/input ({summary})");
    let ledger_reason = if secret { "" } else { body.reason.as_str() };
    if let Err(error) = st
        .screen
        .authorize_mcp_input(pointer, ledger_reason, body.events.len())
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
    async fn select_when_off_returns_error_and_current_status() {
        let (_layer, io) = socketioxide::SocketIo::new_layer();
        let state = AppState::new(io);
        let before = json!(state.screen.status());
        let Json(response) = handle_screen_select(
            State(state),
            Json(ScreenSelectBody {
                index: Some(1),
                window_id: None,
            }),
        )
        .await;
        assert_eq!(response["ok"], false);
        assert_eq!(
            response["error"],
            "Stream đang tắt, hãy bật stream trước khi chọn màn"
        );
        assert_eq!(response["status"], before);
    }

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
        let err = resolve_input_events(bad_key, CoordUnit::Normalized, 1920, 1080).unwrap_err();
        assert!(
            !err.contains("InvalidKeyXYZ"),
            "lỗi không được lộ key: {err}"
        );
        assert!(err.contains("***"), "{err}");

        let bad_up = vec![ScreenInputItem {
            event: RemoteInputEvent::KeyUp {
                key: "SecretPin999".into(),
            },
            delay_ms: None,
        }];
        let err_up = resolve_input_events(bad_up, CoordUnit::Normalized, 1920, 1080).unwrap_err();
        assert!(
            !err_up.contains("SecretPin999"),
            "lỗi không được lộ key: {err_up}"
        );
        assert!(err_up.contains("***"), "{err_up}");

        let px = vec![ScreenInputItem {
            event: RemoteInputEvent::Move { x: 100.0, y: 100.0 },
            delay_ms: None,
        }];
        assert!(resolve_input_events(px, CoordUnit::Pixel, 0, 0).is_err());
    }

    #[test]
    fn screen_input_body_secret_defaults_false_and_redacts_debug() {
        let normal: ScreenInputBody = serde_json::from_value(json!({
            "reason": "Nhập thử",
            "events": [
                {"type": "key_down", "key": "Digit1", "text": "123456"}
            ]
        }))
        .unwrap();
        assert!(!normal.secret);
        let normal_dbg = format!("{normal:?}");
        assert!(!normal_dbg.contains("123456"), "{normal_dbg}");
        assert!(!normal_dbg.contains("Digit1"), "{normal_dbg}");

        let secret: ScreenInputBody = serde_json::from_value(json!({
            "secret": true,
            "reason": "PIN 998877",
            "events": [
                {"type": "text", "text": "998877"}
            ]
        }))
        .unwrap();
        assert!(secret.secret);
        let secret_dbg = format!("{secret:?}");
        assert!(!secret_dbg.contains("998877"), "{secret_dbg}");
        assert!(secret_dbg.contains("secret: true"), "{secret_dbg}");
        assert!(secret_dbg.contains("***"), "{secret_dbg}");
    }

    #[test]
    fn secret_input_rejects_pointer_release_all_empty_and_oversized_batches() {
        // Rỗng -> từ chối
        let empty_err = resolve_secret_input_events(vec![]).unwrap_err();
        assert!(empty_err.contains("rỗng"), "{empty_err}");

        // Lô quá dài (> MAX_SECRET_INPUT_EVENTS) -> từ chối
        let too_many: Vec<ScreenInputItem> = (0..=MAX_SECRET_INPUT_EVENTS)
            .map(|_| ScreenInputItem {
                event: RemoteInputEvent::Text { text: "9".into() },
                delay_ms: None,
            })
            .collect();
        let over_err = resolve_secret_input_events(too_many).unwrap_err();
        assert!(over_err.contains("256"), "{over_err}");
        assert!(!over_err.contains("9"), "không lộ nội dung: {over_err}");

        // Đúng giới hạn MAX_SECRET_INPUT_EVENTS -> chấp nhận
        let at_limit: Vec<ScreenInputItem> = (0..MAX_SECRET_INPUT_EVENTS)
            .map(|_| ScreenInputItem {
                event: RemoteInputEvent::Text { text: "1".into() },
                delay_ms: Some(15),
            })
            .collect();
        let resolved_limit = resolve_secret_input_events(at_limit).unwrap();
        assert_eq!(resolved_limit.len(), MAX_SECRET_INPUT_EVENTS);
        assert_eq!(resolved_limit[0].delay_ms, 15);

        // Có bất kỳ sự kiện con trỏ nào -> từ chối cả lô
        for pointer_json in [
            json!({"type": "move", "x": 0.5, "y": 0.5}),
            json!({"type": "mouse_down", "button": "left"}),
            json!({"type": "mouse_up", "button": "right"}),
            json!({"type": "scroll", "dy": 2.0}),
        ] {
            let items: Vec<ScreenInputItem> = serde_json::from_value(json!([
                {"type": "text", "text": "482910"},
                pointer_json,
                {"type": "key_down", "key": "Enter"}
            ]))
            .unwrap();
            let err = resolve_secret_input_events(items).unwrap_err();
            assert!(err.contains("con trỏ"), "{err}");
            assert!(!err.contains("482910"), "lỗi lộ PIN: {err}");
        }

        // ReleaseAll cũng không nằm trong tập sự kiện bàn phím cho phép
        let rel_items: Vec<ScreenInputItem> = serde_json::from_value(json!([
            {"type": "text", "text": "777888"},
            {"type": "release_all"}
        ]))
        .unwrap();
        let rel_err = resolve_secret_input_events(rel_items).unwrap_err();
        assert!(rel_err.contains("bàn phím"), "{rel_err}");
        assert!(!rel_err.contains("777888"), "lỗi lộ PIN: {rel_err}");
    }

    #[test]
    fn secret_input_normalizes_keyboard_events_and_never_leaks_key_or_text() {
        let req = parse_secret_input_request(json!({
            "events": [
                {"type": "key_down", "key": "esc"},
                {"type": "key_up", "key": "esc", "delayMs": 300},
                {"type": "text", "text": "1"},
                {"type": "key_down", "key": "enter"},
                {"type": "key_up", "key": "enter"}
            ]
        }))
        .unwrap();
        assert!(req.auto_enable_control);
        let dbg = format!("{req:?}");
        assert!(!dbg.contains("esc"), "{dbg}");
        assert!(!dbg.contains("enter"), "{dbg}");
        assert!(dbg.contains("event_count: 5"), "{dbg}");

        let resolved = resolve_secret_input_events(req.events).unwrap();
        assert_eq!(resolved.len(), 5);
        assert_eq!(
            resolved[0].event,
            RemoteInputEvent::KeyDown {
                key: "Escape".into(),
                text: None
            }
        );
        assert_eq!(resolved[1].delay_ms, 300);
        assert_eq!(
            resolved[2].event,
            RemoteInputEvent::Text { text: "1".into() }
        );
        assert_eq!(
            resolved[3].event,
            RemoteInputEvent::KeyDown {
                key: "Enter".into(),
                text: None
            }
        );

        // Phím không hỗ trợ không được lộ tên phím trong lỗi
        let bad_key = parse_secret_input_request(json!({
            "events": [{"type": "key_down", "key": "TopSecretPinKey999"}]
        }))
        .unwrap();
        let err = resolve_secret_input_events(bad_key.events).unwrap_err();
        assert!(
            !err.contains("TopSecretPinKey999"),
            "lỗi không được lộ key: {err}"
        );
        assert!(err.contains("***"), "{err}");

        // Payload hỏng không được lộ text/key trong lỗi giải mã
        let malformed_err = parse_secret_input_request(json!({
            "events": [{"type": "unknown_PinSecret123", "text": "PinSecret456"}]
        }))
        .unwrap_err();
        assert!(!malformed_err.contains("PinSecret123"), "{malformed_err}");
        assert!(!malformed_err.contains("PinSecret456"), "{malformed_err}");
    }

    #[tokio::test]
    async fn screen_resume_and_wake_display_routes_respond_with_camel_case_json() {
        use axum::body::to_bytes;
        use axum::http::Request;
        use tower::Service;

        let (_layer, io) = socketioxide::SocketIo::new_layer();
        let mut app = crate::api::router().with_state::<()>(AppState::new(io));

        // Stream đang tắt -> /api/screen/resume idempotent (ok: true, resumed: false)
        let req = Request::post("/api/screen/resume")
            .body(Body::empty())
            .unwrap();
        let resp = app.call(req).await.unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        let bytes = to_bytes(resp.into_body(), 16 * 1024).await.unwrap();
        let val: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(val["ok"], true);
        assert_eq!(val["resumed"], false);
        assert_eq!(val["error"], "");
        assert!(val.get("status").is_some());

        // Linux chưa có kênh điều khiển -> /api/screen/wake-display trả lỗi tiếng Việt rõ
        if crate::infra::platform::IS_LINUX {
            let req = Request::post("/api/screen/wake-display")
                .body(Body::empty())
                .unwrap();
            let resp = app.call(req).await.unwrap();
            assert_eq!(resp.status(), StatusCode::OK);
            let bytes = to_bytes(resp.into_body(), 16 * 1024).await.unwrap();
            let val: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
            assert_eq!(val["ok"], false);
            let err = val["error"].as_str().unwrap_or("");
            assert!(err.contains("điều khiển"), "Lỗi nhận được: {err}");
        }

        // GET /api/screen/status trả screenLocked camelCase
        let req = Request::get("/api/screen/status")
            .body(Body::empty())
            .unwrap();
        let resp = app.call(req).await.unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        let bytes = to_bytes(resp.into_body(), 16 * 1024).await.unwrap();
        let val: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(val["screenLocked"], false);

        // GET /api/screen/uinput-status trả về camelCase hợp lệ, không phát phím
        let req = Request::get("/api/screen/uinput-status")
            .body(Body::empty())
            .unwrap();
        let resp = app.call(req).await.unwrap();
        assert_eq!(resp.status(), StatusCode::OK);
        let bytes = to_bytes(resp.into_body(), 16 * 1024).await.unwrap();
        let val: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(val["ok"], true);
        assert_eq!(val["supported"], cfg!(target_os = "linux"));
        assert!(val.get("installCommand").is_some());
        assert!(val.get("socketPath").is_some());
        if cfg!(target_os = "linux") {
            let cmd = val["installCommand"].as_str().unwrap_or("");
            assert!(!cmd.is_empty(), "installCommand không được rỗng trên Linux");
        }
    }
}
