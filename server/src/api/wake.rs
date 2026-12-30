//! REST API cho Wake-on-LAN:
//! - `GET /api/wake/info`: thông tin các card mạng thật (MAC, IP, broadcast, wolHint)
//! - `POST /api/wake`: gửi magic packet đánh thức máy trong LAN

use crate::wake::{self, WakeError, WakeInfoResponse, WakeSendRequest, WakeSendResponse};
use axum::{
    body::Bytes,
    http::StatusCode,
    response::{IntoResponse, Response},
    Json,
};

/// `GET /api/wake/info`: trả danh sách NIC thật `{name, mac, ip, broadcast, wolHint, kind, macIsPrivate}`.
pub async fn handle_wake_info() -> Response {
    match tokio::task::spawn_blocking(wake::collect_wake_info).await {
        Ok(info) if info.ok => (StatusCode::OK, Json(info)).into_response(),
        Ok(info) => (StatusCode::INTERNAL_SERVER_ERROR, Json(info)).into_response(),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(WakeInfoResponse {
                ok: false,
                platform: crate::infra::platform::name().to_string(),
                hostname: String::new(),
                nics: Vec::new(),
                error: format!("Không thể đọc thông tin card mạng: {e}"),
            }),
        )
            .into_response(),
    }
}

/// `POST /api/wake`: kiểm MAC/broadcast/port và gửi magic packet UDP broadcast.
pub async fn handle_wake_send(body: Bytes) -> Response {
    let req: WakeSendRequest = match serde_json::from_slice(&body) {
        Ok(r) => r,
        Err(_) => {
            return (
                StatusCode::BAD_REQUEST,
                Json(WakeSendResponse {
                    ok: false,
                    sent: Vec::new(),
                    error: "Dữ liệu JSON không hợp lệ (cần trường 'mac')".to_string(),
                }),
            )
                .into_response();
        }
    };

    match wake::send_wake(req).await {
        Ok(sent) => (
            StatusCode::OK,
            Json(WakeSendResponse {
                ok: true,
                sent,
                error: String::new(),
            }),
        )
            .into_response(),
        Err(WakeError::BadRequest(msg)) => (
            StatusCode::BAD_REQUEST,
            Json(WakeSendResponse {
                ok: false,
                sent: Vec::new(),
                error: msg,
            }),
        )
            .into_response(),
        Err(WakeError::Io(msg)) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(WakeSendResponse {
                ok: false,
                sent: Vec::new(),
                error: msg,
            }),
        )
            .into_response(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::to_bytes;
    use serde_json::{json, Value};
    use tokio::net::UdpSocket;

    #[tokio::test]
    async fn api_wake_rejects_invalid_mac_with_vietnamese_error() {
        let resp = handle_wake_send(Bytes::from(json!({"mac": "khong-hop-le"}).to_string())).await;
        assert_eq!(resp.status(), StatusCode::BAD_REQUEST);
        let bytes = to_bytes(resp.into_body(), 16 * 1024).await.unwrap();
        let val: Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(val["ok"], json!(false));
        assert_eq!(val["sent"], json!([]));
        let err = val["error"].as_str().unwrap();
        assert!(
            err.contains("Địa chỉ MAC không hợp lệ"),
            "Lỗi nhận được: {err}"
        );
    }

    #[tokio::test]
    async fn api_wake_rejects_invalid_json_with_vietnamese_error() {
        let resp = handle_wake_send(Bytes::from("{bad-json")).await;
        assert_eq!(resp.status(), StatusCode::BAD_REQUEST);
        let bytes = to_bytes(resp.into_body(), 16 * 1024).await.unwrap();
        let val: Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(val["ok"], json!(false));
        assert!(val["error"].as_str().unwrap().contains("JSON"));
    }

    #[tokio::test]
    async fn api_wake_sends_magic_packet_via_http() {
        let listener = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();

        let resp = handle_wake_send(Bytes::from(
            json!({
                "mac": "70:85:c2:3c:f5:1d",
                "broadcast": "127.0.0.1",
                "port": port
            })
            .to_string(),
        ))
        .await;
        assert_eq!(resp.status(), StatusCode::OK);
        let bytes = to_bytes(resp.into_body(), 16 * 1024).await.unwrap();
        let val: Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(val["ok"], json!(true));
        assert_eq!(val["error"], json!(""));
        assert_eq!(val["sent"], json!([{"target": "127.0.0.1", "port": port}]));

        let mut buf = [0u8; 128];
        let (len, _) = listener.recv_from(&mut buf).await.unwrap();
        assert_eq!(len, 102);
        assert_eq!(
            &buf[..len],
            &wake::build_magic_packet([0x70, 0x85, 0xc2, 0x3c, 0xf5, 0x1d])
        );
    }

    #[tokio::test]
    async fn api_wake_info_returns_camel_case_json() {
        let resp = handle_wake_info().await;
        assert_eq!(resp.status(), StatusCode::OK);
        let bytes = to_bytes(resp.into_body(), 64 * 1024).await.unwrap();
        let val: Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(val["ok"], json!(true));
        let nics = val["nics"].as_array().unwrap();
        for nic in nics {
            let name = nic["name"].as_str().unwrap();
            assert!(!name.starts_with("docker"));
            assert!(!name.starts_with("veth"));
            assert!(!name.starts_with("br-"));
            assert!(!name.starts_with("virbr"));
            assert!(!name.starts_with("wt"));
            assert_ne!(name, "lo");
            assert!(nic.get("wolHint").is_some());
            assert!(matches!(
                nic.get("kind").and_then(|v| v.as_str()),
                Some("ethernet" | "wifi" | "unknown")
            ));
            assert!(nic.get("macIsPrivate").and_then(|v| v.as_bool()).is_some());
            #[cfg(target_os = "linux")]
            assert_eq!(nic["macIsPrivate"], json!(false));
        }
        #[cfg(target_os = "linux")]
        if let Ok(expected_mac) = std::fs::read_to_string("/sys/class/net/enp5s0/address") {
            let expected = expected_mac.trim().to_ascii_lowercase();
            let enp5s0 = nics
                .iter()
                .find(|n| n["name"].as_str() == Some("enp5s0"))
                .expect("GET /api/wake/info phải trả về enp5s0");
            assert_eq!(enp5s0["mac"].as_str(), Some(expected.as_str()));
        }
    }
}
