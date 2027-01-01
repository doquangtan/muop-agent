//! Kiểm tra nhanh URL của provider tùy biến (khai báo `baseURL` trong `opencode.json`) trước khi gửi lượt.
//!
//! Đã đo với OpenCode v2.7.0: URL nhận kết nối nhưng không trả lời thì OpenCode chờ mặc định 5 phút cho
//! header và tự thử lại 3 lần, không báo lỗi nào trong vài chục giây đầu, giao diện quay hoài.
//! `options.timeout` không thay thế được vì nó là hạn của cả request và cắt luôn luồng trả lời dài.
//! Vì vậy server hỏi `GET <baseURL>/models` với hạn ngắn và báo lỗi ngay khi provider chết.
//! Mọi mã HTTP khác 5xx của cổng trung gian (kể cả 401/404) đều coi là provider còn sống.

use std::{
    collections::HashMap,
    sync::{Mutex, OnceLock},
    time::{Duration, Instant},
};

const CONNECT: Duration = Duration::from_secs(5);
const TOTAL: Duration = Duration::from_secs(8);
/// Provider vừa trả lời tốt thì không hỏi lại trong khoảng này.
const FRESH: Duration = Duration::from_secs(30);

fn seen() -> &'static Mutex<HashMap<String, Instant>> {
    static SEEN: OnceLock<Mutex<HashMap<String, Instant>>> = OnceLock::new();
    SEEN.get_or_init(Default::default)
}

/// Cổng trung gian báo máy chủ phía sau đã chết (gồm các mã 52x của Cloudflare, ví dụ tunnel tắt).
fn gateway_down(status: u16) -> bool {
    matches!(status, 502..=504 | 520..=530)
}

/// `scheme://host[:port]/path` không kèm tài khoản, mật khẩu hay query.
fn shown(url: &reqwest::Url) -> String {
    let mut clean = url.clone();
    let _ = clean.set_username("");
    let _ = clean.set_password(None);
    clean.set_query(None);
    clean.set_fragment(None);
    clean.as_str().trim_end_matches('/').to_owned()
}

fn models_url(url: &reqwest::Url) -> String {
    format!("{}/models", shown(url))
}

fn failure(name: &str, url: &str, reason: &str) -> String {
    format!(
        "Provider OpenCode `{name}` không phản hồi: {reason}. URL: {url}. \
         Hãy bật lại máy chủ hoặc tunnel của provider, hoặc sửa URL trong Cài đặt → opencode rồi gửi lại."
    )
}

/// Kiểm tra provider của model sắp chạy. Provider có sẵn của OpenCode (không có `baseURL` trong cấu hình)
/// và cấu hình không đọc được thì bỏ qua, để OpenCode tự báo lỗi.
pub async fn check_provider(provider_id: &str) -> Result<(), String> {
    let id = provider_id.to_owned();
    let found = tokio::task::spawn_blocking(move || super::config::provider_endpoint(&id))
        .await
        .ok()
        .flatten();
    match found {
        Some((name, base)) => check_url(provider_id, &name, &base, TOTAL).await,
        None => Ok(()),
    }
}

async fn check_url(id: &str, name: &str, base: &str, total: Duration) -> Result<(), String> {
    let Ok(url) = reqwest::Url::parse(base) else {
        return Ok(());
    };
    if !matches!(url.scheme(), "http" | "https") {
        return Ok(());
    }
    let key = format!("{id}\n{}", shown(&url));
    if seen()
        .lock()
        .ok()
        .and_then(|m| m.get(&key).copied())
        .is_some_and(|at| at.elapsed() < FRESH)
    {
        return Ok(());
    }
    let client = reqwest::Client::builder()
        .connect_timeout(CONNECT.min(total))
        .timeout(total)
        .build()
        .map_err(|_| "Không tạo được client kiểm tra provider OpenCode".to_string())?;
    let shown = shown(&url);
    match client.get(models_url(&url)).send().await {
        Ok(resp) if gateway_down(resp.status().as_u16()) => Err(failure(
            name,
            &shown,
            &format!(
                "máy chủ phía sau đã tắt hoặc tunnel hết hạn (HTTP {})",
                resp.status().as_u16()
            ),
        )),
        Ok(_) => {
            if let Ok(mut m) = seen().lock() {
                m.insert(key, Instant::now());
            }
            Ok(())
        }
        Err(e) => {
            let reason = if e.is_timeout() {
                format!(
                    "kết nối được nhưng không trả lời sau {} giây",
                    total.as_secs()
                )
            } else if e.is_connect() {
                "không kết nối được (máy chủ tắt, sai cổng, hoặc không phân giải được tên miền)"
                    .to_owned()
            } else {
                "lỗi mạng khi gọi thử".to_owned()
            };
            Err(failure(name, &shown, &reason))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    /// Máy chủ thử: `status = None` nghĩa là nhận kết nối rồi im lặng.
    async fn server(status: Option<u16>) -> String {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            let mut held = Vec::new();
            loop {
                let Ok((mut sock, _)) = listener.accept().await else {
                    return;
                };
                match status {
                    Some(code) => {
                        let mut buf = [0u8; 1024];
                        let _ = sock.read(&mut buf).await;
                        let body = format!(
                            "HTTP/1.1 {code} X\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                        );
                        let _ = sock.write_all(body.as_bytes()).await;
                    }
                    None => held.push(sock),
                }
            }
        });
        format!("http://127.0.0.1:{port}/v1")
    }

    #[tokio::test]
    async fn silent_server_is_reported_quickly() {
        let url = server(None).await;
        let err = check_url("p1", "Demo", &url, Duration::from_millis(300))
            .await
            .unwrap_err();
        assert!(err.contains("không trả lời"), "{err}");
        assert!(err.contains("`Demo`") && err.contains("/v1"), "{err}");
    }

    #[tokio::test]
    async fn closed_port_is_reported_as_connect_error() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        drop(listener);
        let err = check_url("p2", "Demo", &format!("http://127.0.0.1:{port}/v1"), TOTAL)
            .await
            .unwrap_err();
        assert!(err.contains("không kết nối được"), "{err}");
    }

    #[tokio::test]
    async fn tunnel_errors_fail_but_other_statuses_are_alive() {
        for code in [502u16, 503, 504, 530] {
            let url = server(Some(code)).await;
            let err = check_url(&format!("t{code}"), "Demo", &url, TOTAL)
                .await
                .unwrap_err();
            assert!(err.contains(&format!("HTTP {code}")), "{err}");
        }
        for code in [200u16, 401, 404, 500] {
            let url = server(Some(code)).await;
            assert!(
                check_url(&format!("ok{code}"), "Demo", &url, TOTAL)
                    .await
                    .is_ok(),
                "{code}"
            );
        }
    }

    #[test]
    fn credentials_and_query_never_shown() {
        let url = reqwest::Url::parse("https://user:secret@host.example:8443/v1/?key=abc").unwrap();
        assert_eq!(shown(&url), "https://host.example:8443/v1");
        assert_eq!(models_url(&url), "https://host.example:8443/v1/models");
    }

    #[tokio::test]
    async fn non_http_or_invalid_urls_are_skipped() {
        for base in ["", "not a url", "file:///tmp/x", "unix:/tmp/s"] {
            assert!(check_url("x", "Demo", base, TOTAL).await.is_ok(), "{base}");
        }
    }
}
