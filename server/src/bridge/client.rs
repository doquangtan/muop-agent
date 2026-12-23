//! Một phiên WebSocket tới máy A. Chỉ dùng WebSocket: polling lỗi với gói lớn (đã kiểm chứng
//! bằng spike với `rust_socketio` 0.6), còn server của A phát đầy đủ qua WebSocket.

use super::protocol::{encode_event, parse, Packet};
use super::{update_status, Bridge, Command, PeerEvent};
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::time::Duration;
use tokio::sync::{mpsc, oneshot, watch};
use tokio_tungstenite::{connect_async, tungstenite::Message};

pub(super) enum SessionEnd {
    /// Người dùng đổi địa chỉ máy A: kết nối lại ngay
    UrlChanged,
    /// Phiên kết thúc vì lỗi hoặc máy A đóng kết nối
    Closed(String),
}

/// `http://host:port` → `ws://host:port/socket.io/?EIO=4&transport=websocket`
pub(super) fn ws_endpoint(http_url: &str) -> String {
    let rest = http_url.trim_start_matches("http://").trim_end_matches('/');
    format!("ws://{rest}/socket.io/?EIO=4&transport=websocket")
}

pub(super) async fn run_session(
    b: &Bridge,
    url: &str,
    url_rx: &mut watch::Receiver<String>,
    cmd_rx: &mut mpsc::UnboundedReceiver<Command>,
) -> SessionEnd {
    let (ws, _) = match connect_async(ws_endpoint(url)).await {
        Ok(v) => v,
        Err(e) => return SessionEnd::Closed(format!("không kết nối được {url}: {e}")),
    };
    let (mut tx, mut rx) = ws.split();

    match rx.next().await {
        Some(Ok(Message::Text(open))) if open.starts_with('0') => {}
        other => return SessionEnd::Closed(format!("handshake thất bại: {other:?}")),
    }
    if tx.send(Message::Text("40".into())).await.is_err() {
        return SessionEnd::Closed("không gửi được gói connect".into());
    }
    update_status(b, |s| {
        s.connected = true;
        s.error.clear();
    });
    tracing::info!("bridge: đã kết nối tới {url}");
    // Báo cho máy A rằng máy này theo giao thức room: A không gắn socket này vào room legacy
    // (không nhận chi tiết chung) và chi tiết conversation chỉ đến qua các phiên watch riêng.
    let hello = encode_event("conversation:client", &json!({"protocol": 2}), None);
    if tx.send(Message::Text(hello.into())).await.is_err() {
        return SessionEnd::Closed("không gửi được conversation:client".into());
    }

    let mut pending: HashMap<u64, oneshot::Sender<Result<Value, String>>> = HashMap::new();
    let mut next_id: u64 = 0;

    let end = loop {
        tokio::select! {
            incoming = rx.next() => match incoming {
                Some(Ok(Message::Text(text))) => match parse(&text) {
                    Ok(Packet::Ping) => {
                        if tx.send(Message::Text("3".into())).await.is_err() {
                            break SessionEnd::Closed("mất kết nối khi trả ping".into());
                        }
                    }
                    Ok(Packet::Event { name, data }) => {
                        let _ = b.events.send(PeerEvent { name, data });
                    }
                    Ok(Packet::Ack { id, data }) => {
                        if let Some(reply) = pending.remove(&id) {
                            let _ = reply.send(Ok(data));
                        }
                    }
                    Ok(Packet::Disconnect) => break SessionEnd::Closed("máy A ngắt kết nối".into()),
                    Ok(Packet::Other) => {}
                    Err(e) => tracing::warn!("bridge: bỏ qua gói lỗi: {e}"),
                },
                Some(Ok(Message::Close(_))) | None => {
                    break SessionEnd::Closed("kết nối tới máy A đã đóng".into());
                }
                Some(Err(e)) => break SessionEnd::Closed(format!("lỗi đọc từ máy A: {e}")),
                Some(Ok(_)) => {}
            },
            cmd = cmd_rx.recv() => match cmd {
                Some(Command::Emit { name, payload, reply }) => {
                    next_id += 1;
                    pending.insert(next_id, reply);
                    let frame = encode_event(&name, &payload, Some(next_id));
                    if tx.send(Message::Text(frame.into())).await.is_err() {
                        break SessionEnd::Closed("gửi lệnh tới máy A thất bại".into());
                    }
                }
                None => break SessionEnd::Closed("kênh lệnh đã đóng".into()),
            },
            changed = url_rx.changed() => match changed {
                Ok(()) => break SessionEnd::UrlChanged,
                Err(_) => break SessionEnd::Closed("kênh địa chỉ đã đóng".into()),
            },
        }
    };

    for (_, reply) in pending.drain() {
        let _ = reply.send(Err("kết nối tới máy A bị ngắt trước khi có phản hồi".into()));
    }
    let _ = tx.close().await;
    end
}

/// Kết thúc một lần chạy phiên watch
enum WatchEnd {
    Stopped,
    /// Thiếu thay đổi liên tục: đăng ký lại từ mốc liên tục cuối cùng ngay
    Resync,
    Failed(String),
}

const WATCH_ACK_TIMEOUT: Duration = Duration::from_secs(20);

/// Một cập nhật `conversation:update` so với mốc đang áp dụng
#[derive(Debug, PartialEq)]
pub(super) enum UpdateKind {
    /// Nối tiếp đúng mốc: áp dụng và tiến mốc
    Next,
    /// Đã nằm trong dữ liệu đã áp dụng (lặp hoặc đến muộn)
    Duplicate,
    /// Thiếu khoảng ở giữa: phải bù từ mốc cũ
    Gap,
}

/// Phân loại gói thay đổi theo mốc. Mốc là chuỗi mờ của server, nên chỉ so bằng nhau, không so thứ tự.
pub(super) fn classify_update(cursor: Option<&str>, event: &Value) -> UpdateKind {
    let from = event["fromCursor"].as_str().unwrap_or("");
    let to = event["toCursor"].as_str().unwrap_or("");
    if to.is_empty() || cursor == Some(to) {
        return UpdateKind::Duplicate;
    }
    if cursor == Some(from) && !from.is_empty() {
        return UpdateKind::Next;
    }
    UpdateKind::Gap
}

/// Gói thay đổi đến trước ACK: bỏ phần đã nằm trong dữ liệu chốt (đến gói có `toCursor` = mốc chốt).
pub(super) fn drop_covered(buffered: Vec<Value>, through: &str) -> Vec<Value> {
    match buffered
        .iter()
        .rposition(|e| e["toCursor"].as_str() == Some(through))
    {
        Some(i) => buffered.into_iter().skip(i + 1).collect(),
        None => buffered,
    }
}

/// Giữ phiên watch tới một conversation của máy A (A chỉ cho một ChatView mỗi socket, nên mỗi
/// conversation một kết nối riêng). Tự kết nối lại và đăng ký lại từ mốc đã áp dụng.
pub(super) async fn run_watch(
    url: String,
    peer_cid: String,
    mut stop: watch::Receiver<bool>,
    mut url_rx: watch::Receiver<String>,
) {
    let view_id = format!("bridge-{}", uuid::Uuid::new_v4());
    let mut backoff = Duration::from_secs(1);
    loop {
        if *stop.borrow() || *url_rx.borrow() != url {
            return;
        }
        let end = watch_once(&url, &peer_cid, &view_id, &mut stop, &mut url_rx).await;
        match end {
            WatchEnd::Stopped => return,
            WatchEnd::Resync => backoff = Duration::from_secs(1),
            WatchEnd::Failed(why) => {
                tracing::warn!("bridge watch {peer_cid}: {why}");
                tokio::select! {
                    _ = tokio::time::sleep(backoff) => {}
                    _ = stop.changed() => return,
                    _ = url_rx.changed() => return,
                }
                backoff = (backoff * 2).min(Duration::from_secs(30));
            }
        }
    }
}

async fn watch_once(
    url: &str,
    peer_cid: &str,
    view_id: &str,
    stop: &mut watch::Receiver<bool>,
    url_rx: &mut watch::Receiver<String>,
) -> WatchEnd {
    let (ws, _) = match connect_async(ws_endpoint(url)).await {
        Ok(v) => v,
        Err(e) => return WatchEnd::Failed(format!("không kết nối được {url}: {e}")),
    };
    let (mut tx, mut rx) = ws.split();
    match rx.next().await {
        Some(Ok(Message::Text(open))) if open.starts_with('0') => {}
        other => return WatchEnd::Failed(format!("handshake thất bại: {other:?}")),
    }
    if tx.send(Message::Text("40".into())).await.is_err() {
        return WatchEnd::Failed("không gửi được gói connect".into());
    }
    let mut cursor = super::watch_cursor(url, peer_cid);
    let request = json!({"conversationId": peer_cid, "viewId": view_id, "cursor": cursor});
    if tx
        .send(Message::Text(
            encode_event("conversation:watch", &request, Some(1)).into(),
        ))
        .await
        .is_err()
    {
        return WatchEnd::Failed("không gửi được conversation:watch".into());
    }

    let deadline = tokio::time::sleep(WATCH_ACK_TIMEOUT);
    tokio::pin!(deadline);
    let mut acked = false;
    let mut buffered: Vec<Value> = Vec::new();
    let end = loop {
        tokio::select! {
            incoming = rx.next() => match incoming {
                Some(Ok(Message::Text(text))) => match parse(&text) {
                    Ok(Packet::Ping) => {
                        if tx.send(Message::Text("3".into())).await.is_err() {
                            break WatchEnd::Failed("mất kết nối khi trả ping".into());
                        }
                    }
                    Ok(Packet::Ack { id: 1, data }) if !acked => {
                        if data["ok"] != json!(true) {
                            let why = data["error"].as_str().unwrap_or("A từ chối đăng ký").to_string();
                            // Hội thoại không còn hoặc không đọc được: dừng, không thử lại liên tục
                            if data["errorCode"] == "not_found" {
                                super::on_watch_gone(peer_cid);
                                break WatchEnd::Stopped;
                            }
                            break WatchEnd::Failed(why);
                        }
                        acked = true;
                        let through = data["throughCursor"].as_str().unwrap_or("").to_string();
                        let delta = data["mode"] == "delta";
                        let unchanged = delta && cursor.as_deref() == Some(through.as_str());
                        cursor = Some(through.clone());
                        super::set_watch_cursor(url, peer_cid, &through);
                        super::on_watch_synced(peer_cid, !unchanged);
                        let mut resync = false;
                        for event in drop_covered(std::mem::take(&mut buffered), &through) {
                            match classify_update(cursor.as_deref(), &event) {
                                UpdateKind::Next => {
                                    cursor = event["toCursor"].as_str().map(str::to_owned);
                                    if let Some(c) = cursor.as_deref() {
                                        super::set_watch_cursor(url, peer_cid, c);
                                    }
                                    super::on_peer_update(peer_cid, &event);
                                }
                                UpdateKind::Duplicate => {}
                                UpdateKind::Gap => { resync = true; break; }
                            }
                        }
                        if resync {
                            break WatchEnd::Resync;
                        }
                    }
                    Ok(Packet::Event { name, data }) if name == "conversation:update" => {
                        if !acked {
                            buffered.push(data);
                            if buffered.len() > 256 {
                                break WatchEnd::Resync;
                            }
                            continue;
                        }
                        match classify_update(cursor.as_deref(), &data) {
                            UpdateKind::Next => {
                                cursor = data["toCursor"].as_str().map(str::to_owned);
                                if let Some(c) = cursor.as_deref() {
                                    super::set_watch_cursor(url, peer_cid, c);
                                }
                                super::on_peer_update(peer_cid, &data);
                            }
                            UpdateKind::Duplicate => {}
                            UpdateKind::Gap => {
                                tracing::info!("bridge watch {peer_cid}: thiếu thay đổi, bù từ mốc cũ");
                                break WatchEnd::Resync;
                            }
                        }
                    }
                    Ok(Packet::Event { name, data }) if name == "conversation:stream" => {
                        super::on_peer_stream(peer_cid, &data);
                    }
                    Ok(Packet::Disconnect) => break WatchEnd::Failed("máy A ngắt kết nối".into()),
                    Ok(_) => {}
                    Err(e) => tracing::warn!("bridge watch: bỏ qua gói lỗi: {e}"),
                },
                Some(Ok(Message::Close(_))) | None => {
                    break WatchEnd::Failed("kết nối tới máy A đã đóng".into());
                }
                Some(Err(e)) => break WatchEnd::Failed(format!("lỗi đọc từ máy A: {e}")),
                Some(Ok(_)) => {}
            },
            _ = &mut deadline, if !acked => {
                break WatchEnd::Failed("máy A không trả lời conversation:watch (cần cập nhật máy A?)".into());
            }
            _ = stop.changed() => break WatchEnd::Stopped,
            _ = url_rx.changed() => break WatchEnd::Stopped,
        }
    };
    if matches!(end, WatchEnd::Stopped) && acked {
        let bye = encode_event(
            "conversation:unwatch",
            &json!({"conversationId": peer_cid, "viewId": view_id}),
            None,
        );
        let _ = tx.send(Message::Text(bye.into())).await;
    }
    let _ = tx.close().await;
    end
}

#[cfg(test)]
mod tests {
    use super::{classify_update, drop_covered, ws_endpoint, UpdateKind};
    use serde_json::json;

    use super::*;
    use tokio::net::TcpListener;

    /// Máy A giả: ACK `conversation:watch`, gửi một gói nối tiếp rồi một gói bị hở. Phiên watch phải
    /// đăng ký lại và gửi mốc của gói nối tiếp cuối cùng đã áp dụng.
    #[tokio::test]
    async fn watch_resumes_from_the_last_applied_cursor_after_a_gap() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let (seen_tx, mut seen_rx) = mpsc::unbounded_channel::<Value>();
        tokio::spawn(async move {
            for round in 0..2 {
                let (stream, _) = listener.accept().await.unwrap();
                let mut ws = tokio_tungstenite::accept_async(stream).await.unwrap();
                ws.send(Message::Text(r#"0{"sid":"x"}"#.into()))
                    .await
                    .unwrap();
                loop {
                    let Some(Ok(Message::Text(text))) = ws.next().await else {
                        break;
                    };
                    if let Some(rest) = text.strip_prefix("421") {
                        let request: Vec<Value> = serde_json::from_str(rest).unwrap();
                        seen_tx.send(request[1].clone()).unwrap();
                        let ack =
                            r#"431[{"ok":true,"mode":"latest","throughCursor":"c1","rootId":"r"}]"#;
                        ws.send(Message::Text(ack.into())).await.unwrap();
                        if round == 0 {
                            for frame in [
                                r#"42["conversation:update",{"fromCursor":"c1","toCursor":"c2"}]"#,
                                r#"42["conversation:update",{"fromCursor":"zz","toCursor":"c9"}]"#,
                            ] {
                                ws.send(Message::Text(frame.into())).await.unwrap();
                            }
                        }
                    }
                }
            }
        });
        let (stop_tx, stop_rx) = watch::channel(false);
        let (_url_tx, url_rx) = watch::channel(url.clone());
        let task = tokio::spawn(run_watch(url, "peer-conv".into(), stop_rx, url_rx));
        let first = tokio::time::timeout(Duration::from_secs(10), seen_rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(first["conversationId"], "peer-conv");
        assert!(first["cursor"].is_null());
        let second = tokio::time::timeout(Duration::from_secs(10), seen_rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(second["cursor"], "c2");
        assert_eq!(second["viewId"], first["viewId"]);
        stop_tx.send(true).unwrap();
        tokio::time::timeout(Duration::from_secs(10), task)
            .await
            .unwrap()
            .unwrap();
    }

    #[test]
    fn updates_are_classified_by_cursor_continuity() {
        let e = json!({"fromCursor":"a","toCursor":"b"});
        assert_eq!(classify_update(Some("a"), &e), UpdateKind::Next);
        assert_eq!(classify_update(Some("b"), &e), UpdateKind::Duplicate);
        assert_eq!(classify_update(Some("z"), &e), UpdateKind::Gap);
        assert_eq!(classify_update(None, &e), UpdateKind::Gap);
        assert_eq!(
            classify_update(Some("a"), &json!({})),
            UpdateKind::Duplicate
        );
    }

    #[test]
    fn buffered_updates_covered_by_the_frozen_cursor_are_dropped() {
        let ev = |f: &str, t: &str| json!({"fromCursor":f,"toCursor":t});
        let kept = drop_covered(vec![ev("1", "2"), ev("2", "3"), ev("3", "4")], "3");
        assert_eq!(kept, vec![ev("3", "4")]);
        let all = drop_covered(vec![ev("5", "6")], "3");
        assert_eq!(all.len(), 1);
    }

    #[test]
    fn builds_websocket_endpoint_from_http_url() {
        assert_eq!(
            ws_endpoint("http://192.168.31.96:8787"),
            "ws://192.168.31.96:8787/socket.io/?EIO=4&transport=websocket"
        );
        assert_eq!(
            ws_endpoint("http://127.0.0.1:8787/"),
            "ws://127.0.0.1:8787/socket.io/?EIO=4&transport=websocket"
        );
    }
}
