//! Điều khiển quay màn hình và tắt server qua REST: menu bar của app macOS dùng; tray Linux gọi trực tiếp `ScreenManager`.

use crate::chat::AppState;
use crate::screen::tiles::NextPackets;
use crate::screen::ScreenStatus;
use axum::{
    body::Body,
    extract::{Query, State},
    http::{header, HeaderValue, StatusCode},
    response::{IntoResponse, Response},
    Json,
};
use futures_util::stream;
use serde::Deserialize;
use std::convert::Infallible;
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
    st.screen.toggle();
    Json(st.screen.status())
}

/// Yêu cầu bật quyền điều khiển chuột và bàn phím từ xa cho luồng màn hình.
pub async fn handle_screen_enable_control(State(st): State<AppState>) -> Json<ScreenStatus> {
    Json(st.screen.enable_control().await)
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
}
