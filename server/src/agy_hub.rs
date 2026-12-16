//! Client RPC của hub agy (`agy --hub`), giống cách extension Antigravity gọi hub.
//!
//! Gọi method Connect `POST /exa.language_server_pb.LanguageServerService/<Method>` trên 127.0.0.1 bằng HTTP/1.1
//! thô qua `TcpStream`. Không spawn `curl` cho mỗi lời gọi, và token CSRF đi trong header chứ không đi qua dòng lệnh.

use serde_json::Value;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::time::Duration;

const SERVICE_PATH: &str = "/exa.language_server_pb.LanguageServerService/";
/// Thời gian chờ kết nối và ghi (hub nằm trên cùng máy nên rất nhanh)
const CONNECT_TIMEOUT: Duration = Duration::from_millis(1500);

/// Địa chỉ và token của một hub đang chạy. Token không hiện trong `Debug`.
#[derive(Clone)]
pub struct HubClient {
    port: u16,
    token: String,
}

impl std::fmt::Debug for HubClient {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("HubClient")
            .field("port", &self.port)
            .finish_non_exhaustive()
    }
}

impl HubClient {
    pub fn new(port: u16, token: impl Into<String>) -> Self {
        Self {
            port,
            token: token.into(),
        }
    }

    /// Gọi method streaming (xem [`stream_frames`]) trên hub này
    pub fn stream(
        &self,
        method: &str,
        body: &Value,
        cancel: &std::sync::atomic::AtomicBool,
        on_frame: impl FnMut(Value) -> bool,
    ) -> Result<(), String> {
        stream_frames(self.port, &self.token, method, body, cancel, on_frame)
    }

    /// Gọi một method và trả về JSON của phản hồi. `timeout` là thời gian chờ tối đa để đọc phản hồi
    /// (một số RPC trả về dữ liệu lớn, ví dụ metadata của lượt chat).
    pub fn call(&self, method: &str, body: &Value, timeout: Duration) -> Result<Value, String> {
        let payload = body.to_string();
        let addr = SocketAddr::from(([127, 0, 0, 1], self.port));
        let mut stream = TcpStream::connect_timeout(&addr, CONNECT_TIMEOUT)
            .map_err(|e| format!("không kết nối được hub agy: {e}"))?;
        let _ = stream.set_write_timeout(Some(CONNECT_TIMEOUT));
        let _ = stream.set_read_timeout(Some(timeout));
        let request = format!(
            "POST {SERVICE_PATH}{method} HTTP/1.1\r\n\
             Host: 127.0.0.1:{port}\r\n\
             Content-Type: application/json\r\n\
             Connect-Protocol-Version: 1\r\n\
             x-codeium-csrf-token: {token}\r\n\
             Content-Length: {len}\r\n\
             Connection: close\r\n\r\n{payload}",
            port = self.port,
            token = self.token,
            len = payload.len(),
        );
        stream
            .write_all(request.as_bytes())
            .map_err(|e| format!("không gửi được yêu cầu tới hub agy: {e}"))?;
        let mut raw = Vec::new();
        // Hub đóng kết nối khi xong (Connection: close). Lỗi đọc giữa chừng coi như thất bại.
        stream
            .read_to_end(&mut raw)
            .map_err(|e| format!("hub agy không trả lời {method}: {e}"))?;
        parse_response(&raw)
    }
}

/// Tách phản hồi HTTP/1.1: mã trạng thái, phần thân (có thể chunked) và JSON.
pub fn parse_response(raw: &[u8]) -> Result<Value, String> {
    let split = find(raw, b"\r\n\r\n").ok_or("phản hồi của hub agy không đúng HTTP")?;
    let head = String::from_utf8_lossy(&raw[..split]).to_string();
    let status: u16 = head
        .lines()
        .next()
        .and_then(|line| line.split_whitespace().nth(1))
        .and_then(|s| s.parse().ok())
        .ok_or("không đọc được mã trạng thái của hub agy")?;
    let chunked = head.lines().any(|line| {
        let lower = line.to_ascii_lowercase();
        lower.starts_with("transfer-encoding:") && lower.contains("chunked")
    });
    let body_raw = &raw[split + 4..];
    let body = if chunked {
        dechunk(body_raw)?
    } else {
        body_raw.to_vec()
    };
    let text = String::from_utf8_lossy(&body).to_string();
    if (200..300).contains(&status) {
        if text.trim().is_empty() {
            return Ok(Value::Object(Default::default()));
        }
        return serde_json::from_str(&text)
            .map_err(|e| format!("JSON của hub agy không hợp lệ: {e}"));
    }
    Err(format!(
        "hub agy trả lỗi {status}: {}",
        error_message(&text)
    ))
}

/// Thông báo lỗi của Connect: `{"code": "...", "message": "..."}`. Không đúng dạng thì lấy nguyên văn đầu.
fn error_message(text: &str) -> String {
    if let Ok(v) = serde_json::from_str::<Value>(text) {
        if let Some(msg) = v.get("message").and_then(Value::as_str) {
            return msg.chars().take(300).collect();
        }
    }
    text.trim().chars().take(300).collect()
}

/// Giải mã `Transfer-Encoding: chunked`: mỗi khối là `<cỡ hex>\r\n<dữ liệu>\r\n`, khối cỡ 0 là kết thúc.
fn dechunk(mut body: &[u8]) -> Result<Vec<u8>, String> {
    let mut out = Vec::new();
    loop {
        let line_end = find(body, b"\r\n").ok_or("chunked không hợp lệ")?;
        let size_text = String::from_utf8_lossy(&body[..line_end]).to_string();
        let size_hex = size_text.split(';').next().unwrap_or("").trim();
        let size = usize::from_str_radix(size_hex, 16).map_err(|_| "cỡ chunk không hợp lệ")?;
        body = &body[line_end + 2..];
        if size == 0 {
            return Ok(out);
        }
        if body.len() < size {
            return Err("chunked bị cắt giữa chừng".into());
        }
        out.extend_from_slice(&body[..size]);
        body = &body[size..];
        if body.starts_with(b"\r\n") {
            body = &body[2..];
        }
    }
}

/// Gọi method streaming của Connect (server stream, như extension Antigravity): gửi một yêu cầu rồi nhận nhiều khung.
/// Mỗi khung dữ liệu là một JSON được chuyển cho `on_frame`. Trả về khi server kết thúc luồng, khi `cancel` được bật,
/// hoặc khi `on_frame` trả `false`. Lỗi trong khung kết thúc của Connect thì trả `Err`.
pub fn stream_frames(
    port: u16,
    token: &str,
    method: &str,
    body: &Value,
    cancel: &std::sync::atomic::AtomicBool,
    mut on_frame: impl FnMut(Value) -> bool,
) -> Result<(), String> {
    use std::sync::atomic::Ordering;
    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    let mut stream = TcpStream::connect_timeout(&addr, CONNECT_TIMEOUT)
        .map_err(|e| format!("không kết nối được hub agy: {e}"))?;
    let _ = stream.set_write_timeout(Some(CONNECT_TIMEOUT));
    // Đọc theo nhịp ngắn để kiểm tra `cancel` thường xuyên
    let _ = stream.set_read_timeout(Some(Duration::from_millis(300)));
    let payload = envelope(0, body.to_string().as_bytes());
    let request = format!(
        "POST {SERVICE_PATH}{method} HTTP/1.1\r\n\
         Host: 127.0.0.1:{port}\r\n\
         Content-Type: application/connect+json\r\n\
         Connect-Protocol-Version: 1\r\n\
         x-codeium-csrf-token: {token}\r\n\
         Content-Length: {len}\r\n\
         Connection: close\r\n\r\n",
        len = payload.len(),
    );
    stream
        .write_all(request.as_bytes())
        .and_then(|_| stream.write_all(&payload))
        .map_err(|e| format!("không gửi được yêu cầu tới hub agy: {e}"))?;

    let mut head: Vec<u8> = Vec::new();
    let mut headers_done = false;
    let mut chunked = false;
    let mut chunks = ChunkDecoder::default();
    let mut frames: Vec<u8> = Vec::new();
    let mut tmp = [0u8; 16384];
    loop {
        if cancel.load(Ordering::SeqCst) {
            return Ok(());
        }
        let n = match stream.read(&mut tmp) {
            Ok(0) => break,
            Ok(n) => n,
            Err(e)
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) =>
            {
                continue
            }
            Err(e) => return Err(format!("hub agy ngắt luồng {method}: {e}")),
        };
        let mut incoming: &[u8] = &tmp[..n];
        if !headers_done {
            head.extend_from_slice(incoming);
            let Some(split) = find(&head, b"\r\n\r\n") else {
                continue;
            };
            let head_text = String::from_utf8_lossy(&head[..split]).to_string();
            let status: u16 = head_text
                .lines()
                .next()
                .and_then(|l| l.split_whitespace().nth(1))
                .and_then(|s| s.parse().ok())
                .unwrap_or(0);
            if !(200..300).contains(&status) {
                return Err(format!("hub agy trả lỗi {status} cho {method}"));
            }
            chunked = head_text.lines().any(|line| {
                let lower = line.to_ascii_lowercase();
                lower.starts_with("transfer-encoding:") && lower.contains("chunked")
            });
            headers_done = true;
            let rest = head.split_off(split + 4);
            head.clear();
            // Phần thân đã đọc kèm phần đầu: xử lý như dữ liệu mới
            let owned = rest;
            incoming = &[];
            feed_body(&owned, chunked, &mut chunks, &mut frames)?;
        } else {
            feed_body(incoming, chunked, &mut chunks, &mut frames)?;
        }
        while let Some((flags, data)) = take_frame(&mut frames) {
            if flags & 0x02 != 0 {
                // Khung kết thúc của Connect: có `error` thì là lỗi
                let text = String::from_utf8_lossy(&data).to_string();
                if let Ok(v) = serde_json::from_str::<Value>(&text) {
                    if v.get("error").is_some() {
                        return Err(format!("hub agy: {}", error_message(&text)));
                    }
                }
                return Ok(());
            }
            let value: Value = serde_json::from_slice(&data)
                .map_err(|e| format!("khung của hub agy không phải JSON: {e}"))?;
            if !on_frame(value) {
                return Ok(());
            }
        }
        if chunks.done {
            break;
        }
    }
    Ok(())
}

/// Khung envelope của Connect: 1 byte cờ, 4 byte độ dài (big-endian), rồi dữ liệu
fn envelope(flags: u8, data: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(5 + data.len());
    out.push(flags);
    out.extend_from_slice(&(data.len() as u32).to_be_bytes());
    out.extend_from_slice(data);
    out
}

/// Lấy một khung đầy đủ khỏi bộ đệm. Khung chưa đủ thì giữ nguyên bộ đệm và trả `None`.
fn take_frame(buf: &mut Vec<u8>) -> Option<(u8, Vec<u8>)> {
    if buf.len() < 5 {
        return None;
    }
    let len = u32::from_be_bytes([buf[1], buf[2], buf[3], buf[4]]) as usize;
    if buf.len() < 5 + len {
        return None;
    }
    let flags = buf[0];
    let data = buf[5..5 + len].to_vec();
    buf.drain(..5 + len);
    Some((flags, data))
}

/// Bộ giải mã chunked tăng dần: nhận dữ liệu từng phần, trả phần thân đã giải mã.
#[derive(Default)]
struct ChunkDecoder {
    raw: Vec<u8>,
    done: bool,
}

impl ChunkDecoder {
    /// Đẩy dữ liệu thô vào, lấy ra các khối đã đủ
    fn push(&mut self, data: &[u8], out: &mut Vec<u8>) -> Result<(), String> {
        self.raw.extend_from_slice(data);
        loop {
            if self.done {
                return Ok(());
            }
            let Some(line_end) = find(&self.raw, b"\r\n") else {
                return Ok(());
            };
            let size_text = String::from_utf8_lossy(&self.raw[..line_end]).to_string();
            let size_hex = size_text.split(';').next().unwrap_or("").trim();
            let size = usize::from_str_radix(size_hex, 16).map_err(|_| "cỡ chunk không hợp lệ")?;
            if size == 0 {
                self.done = true;
                return Ok(());
            }
            let need = line_end + 2 + size + 2;
            if self.raw.len() < need {
                return Ok(());
            }
            out.extend_from_slice(&self.raw[line_end + 2..line_end + 2 + size]);
            self.raw.drain(..need);
        }
    }
}

/// Đưa phần thân HTTP vào bộ đệm khung (giải chunked nếu cần)
fn feed_body(
    data: &[u8],
    chunked: bool,
    chunks: &mut ChunkDecoder,
    frames: &mut Vec<u8>,
) -> Result<(), String> {
    if chunked {
        chunks.push(data, frames)
    } else {
        frames.extend_from_slice(data);
        Ok(())
    }
}

fn find(hay: &[u8], needle: &[u8]) -> Option<usize> {
    hay.windows(needle.len()).position(|w| w == needle)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn content_length_style_body_is_parsed() {
        let raw = b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"userStatus\":{}}";
        let v = parse_response(raw).expect("parse");
        assert!(v.get("userStatus").is_some());
    }

    #[test]
    fn chunked_body_is_joined() {
        let raw = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\n{\"a\":\r\n4\r\n 1}\r\n0\r\n\r\n";
        let v = parse_response(raw).expect("parse");
        assert_eq!(v["a"], 1);
    }

    #[test]
    fn utf8_in_chunk_counts_bytes_not_chars() {
        // "Mướp" có 6 byte UTF-8 (ư và ớ là 2 byte mỗi ký tự)
        let body = "{\"t\":\"Mướp\"}";
        let hex = format!("{:x}", body.len());
        let raw = format!(
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n{hex}\r\n{body}\r\n0\r\n\r\n"
        );
        let v = parse_response(raw.as_bytes()).expect("parse");
        assert_eq!(v["t"], "Mướp");
    }

    #[test]
    fn connect_error_message_is_returned() {
        let raw = b"HTTP/1.1 400 Bad Request\r\nContent-Length: 60\r\n\r\n{\"code\":\"invalid_argument\",\"message\":\"conversation id is required\"}";
        let err = parse_response(raw).unwrap_err();
        assert!(err.contains("400"));
        assert!(err.contains("conversation id is required"));
    }

    #[test]
    fn empty_success_body_is_empty_object() {
        let raw = b"HTTP/1.1 200 OK\r\n\r\n";
        assert_eq!(
            parse_response(raw).unwrap(),
            Value::Object(Default::default())
        );
    }

    #[test]
    fn garbage_is_rejected() {
        assert!(parse_response(b"not http").is_err());
    }

    #[test]
    fn debug_does_not_show_token() {
        let c = HubClient::new(1234, "secret-token");
        let shown = format!("{c:?}");
        assert!(shown.contains("1234"));
        assert!(!shown.contains("secret-token"));
    }

    #[test]
    fn envelope_frames_are_split_and_flagged() {
        let mut buf = envelope(0, b"{\"a\":1}");
        buf.extend(envelope(2, b"{}"));
        let (f1, d1) = take_frame(&mut buf).expect("khung đầu");
        assert_eq!((f1, d1.as_slice()), (0, b"{\"a\":1}".as_slice()));
        let (f2, _) = take_frame(&mut buf).expect("khung kết thúc");
        assert_eq!(f2, 2);
        assert!(take_frame(&mut buf).is_none());
    }

    #[test]
    fn partial_frame_waits_for_more_bytes() {
        let full = envelope(0, b"{\"x\":\"abc\"}");
        let mut buf = full[..7].to_vec();
        assert!(take_frame(&mut buf).is_none());
        buf.extend_from_slice(&full[7..]);
        assert!(take_frame(&mut buf).is_some());
    }

    #[test]
    fn chunked_body_decodes_across_pushes() {
        // Hai khối: "hello" và " world", chia thành từng mẩu nhỏ
        let raw = b"5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n";
        let mut dec = ChunkDecoder::default();
        let mut out = Vec::new();
        for piece in raw.chunks(3) {
            dec.push(piece, &mut out).unwrap();
        }
        assert_eq!(out, b"hello world");
        assert!(dec.done);
    }
}
