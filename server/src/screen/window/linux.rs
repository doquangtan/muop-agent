//! Linux/GNOME: liệt kê cửa sổ qua extension `muop-windows@muop.vn` (D-Bus `vn.muop.WindowBridge`) và
//! quay + điều khiển cửa sổ qua `org.gnome.Mutter.ScreenCast` / `org.gnome.Mutter.RemoteDesktop`
//! (gọi trực tiếp trên session bus, không qua portal nên không có hộp thoại chọn).

use super::{stream_point, WindowError, WindowInfo};
use crate::screen::input::{
    button_to_evdev, char_to_keysym, key_to_evdev, key_to_keysym, scroll_steps, RemoteInputEvent,
};
use futures_util::StreamExt;
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{Duration, Instant};
use tokio::sync::mpsc;
use zbus::zvariant::{OwnedObjectPath, Value};
use zbus::{Connection, Proxy};

pub const EXTENSION_UUID: &str = "muop-windows@muop.vn";
const BRIDGE_NAME: &str = "vn.muop.WindowBridge";
const BRIDGE_PATH: &str = "/vn/muop/WindowBridge";
const BRIDGE_IFACE: &str = "vn.muop.WindowBridge";

const RD_DEST: &str = "org.gnome.Mutter.RemoteDesktop";
const RD_PATH: &str = "/org/gnome/Mutter/RemoteDesktop";
const RD_IFACE: &str = "org.gnome.Mutter.RemoteDesktop";
const RD_SESSION_IFACE: &str = "org.gnome.Mutter.RemoteDesktop.Session";
const SC_DEST: &str = "org.gnome.Mutter.ScreenCast";
const SC_PATH: &str = "/org/gnome/Mutter/ScreenCast";
const SC_IFACE: &str = "org.gnome.Mutter.ScreenCast";
const SC_SESSION_IFACE: &str = "org.gnome.Mutter.ScreenCast.Session";
const SC_STREAM_IFACE: &str = "org.gnome.Mutter.ScreenCast.Stream";

/// Con trỏ vẽ vào khung hình (1 = embedded)
const CURSOR_EMBEDDED: u32 = 1;
const CALL_TIMEOUT: Duration = Duration::from_secs(5);
/// Chỉ nâng cửa sổ lên nhiều nhất một lần mỗi khoảng này khi bấm chuột
const RAISE_EVERY: Duration = Duration::from_millis(1500);

fn err<E: std::fmt::Display>(ctx: &'static str) -> impl FnOnce(E) -> String {
    move |e| format!("{ctx}: {e}")
}

/// Thư mục có extension (người dùng hoặc hệ thống)
fn extension_dirs() -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    if let Some(home) = std::env::var_os("HOME") {
        dirs.push(PathBuf::from(home).join(".local/share/gnome-shell/extensions"));
    }
    dirs.push(PathBuf::from("/usr/share/gnome-shell/extensions"));
    dirs.push(PathBuf::from("/usr/local/share/gnome-shell/extensions"));
    dirs
}

fn extension_installed() -> bool {
    extension_dirs()
        .iter()
        .any(|d| d.join(EXTENSION_UUID).join("metadata.json").is_file())
}

/// Thông báo khi extension chưa chạy (tiếng Việt, có lệnh để làm theo)
pub fn missing_extension_error() -> WindowError {
    if extension_installed() {
        WindowError::needs_extension(format!(
            "Tiện ích GNOME \"{EXTENSION_UUID}\" đã cài nhưng chưa chạy. Bật bằng: gnome-extensions enable {EXTENSION_UUID} rồi đăng xuất và đăng nhập lại (Wayland chỉ nạp tiện ích mới khi đăng nhập)."
        ))
    } else {
        WindowError::needs_extension(format!(
            "Chưa cài tiện ích GNOME \"{EXTENSION_UUID}\". Cài gói máy chủ mới hoặc chạy make install-gnome-extension, bật tiện ích rồi đăng nhập lại."
        ))
    }
}

async fn bridge_present(conn: &Connection) -> bool {
    let Ok(dbus) = zbus::fdo::DBusProxy::new(conn).await else {
        return false;
    };
    let Ok(name) = zbus::names::BusName::try_from(BRIDGE_NAME) else {
        return false;
    };
    dbus.name_has_owner(name).await.unwrap_or(false)
}

async fn bridge_proxy(conn: &Connection) -> Result<Proxy<'static>, WindowError> {
    if !bridge_present(conn).await {
        return Err(missing_extension_error());
    }
    Proxy::new(conn, BRIDGE_NAME, BRIDGE_PATH, BRIDGE_IFACE)
        .await
        .map_err(|e| WindowError::new(format!("Không nối được tiện ích cửa sổ: {e}")))
}

/// Cửa sổ đang có trên desktop (từ extension)
pub async fn list() -> Result<Vec<WindowInfo>, WindowError> {
    let conn = Connection::session()
        .await
        .map_err(|e| WindowError::new(format!("Không nối được session D-Bus: {e}")))?;
    let proxy = bridge_proxy(&conn).await?;
    let reply = tokio::time::timeout(CALL_TIMEOUT, proxy.call_method("ListWindows", &()))
        .await
        .map_err(|_| WindowError::new("Tiện ích cửa sổ không trả lời"))?
        .map_err(|e| WindowError::new(format!("ListWindows thất bại: {e}")))?;
    let json: String = reply
        .body()
        .deserialize()
        .map_err(|e| WindowError::new(format!("Phản hồi ListWindows không hợp lệ: {e}")))?;
    parse_windows(&json).map_err(WindowError::new)
}

pub fn parse_windows(json: &str) -> Result<Vec<WindowInfo>, String> {
    let mut list: Vec<WindowInfo> =
        serde_json::from_str(json).map_err(|e| format!("Danh sách cửa sổ không hợp lệ: {e}"))?;
    // Cửa sổ đang focus lên đầu, còn lại theo tên app rồi tiêu đề
    list.sort_by(|a, b| {
        b.focused
            .cmp(&a.focused)
            .then_with(|| a.app.to_lowercase().cmp(&b.app.to_lowercase()))
            .then_with(|| a.title.to_lowercase().cmp(&b.title.to_lowercase()))
    });
    Ok(list)
}

/// Đưa cửa sổ lên trước (và bỏ thu nhỏ) để chuột trúng đúng cửa sổ
pub async fn activate(id: u64) -> bool {
    let Ok(conn) = Connection::session().await else {
        return false;
    };
    let Ok(proxy) = bridge_proxy(&conn).await else {
        return false;
    };
    match tokio::time::timeout(CALL_TIMEOUT, proxy.call_method("Activate", &(id,))).await {
        Ok(Ok(reply)) => reply.body().deserialize::<bool>().unwrap_or(false),
        _ => false,
    }
}

/// Nâng cửa sổ chỉ khi nó chưa được focus; trả `true` nếu thật sự đã nâng. Bản tiện ích cũ chưa có
/// `ActivateIfNeeded` thì lùi về `Activate`.
pub async fn activate_if_needed(id: u64) -> bool {
    let Ok(conn) = Connection::session().await else {
        return false;
    };
    let Ok(proxy) = bridge_proxy(&conn).await else {
        return false;
    };
    match tokio::time::timeout(CALL_TIMEOUT, proxy.call_method("ActivateIfNeeded", &(id,))).await {
        Ok(Ok(reply)) => reply.body().deserialize::<bool>().unwrap_or(false),
        Ok(Err(_)) => activate(id).await,
        Err(_) => false,
    }
}

/// Sự kiện của một cửa sổ đang quay
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WindowEvent {
    Closed,
    Resized(i32, i32),
}

/// Theo dõi đóng/đổi cỡ của cửa sổ `id` qua tín hiệu của extension. Kênh đóng khi `rx` bị bỏ.
pub async fn watch(id: u64) -> Result<mpsc::Receiver<WindowEvent>, String> {
    let conn = Connection::session()
        .await
        .map_err(err("Không nối được session D-Bus"))?;
    let proxy = bridge_proxy(&conn).await.map_err(|e| e.message)?;
    let mut closed = proxy
        .receive_signal("WindowClosed")
        .await
        .map_err(err("Không nghe được WindowClosed"))?;
    let mut resized = proxy
        .receive_signal("WindowResized")
        .await
        .map_err(err("Không nghe được WindowResized"))?;
    let (tx, rx) = mpsc::channel(8);
    tokio::spawn(async move {
        let _keep = conn;
        loop {
            let event = tokio::select! {
                msg = closed.next() => {
                    let Some(msg) = msg else { break };
                    match msg.body().deserialize::<u64>() {
                        Ok(got) if got == id => Some(WindowEvent::Closed),
                        _ => None,
                    }
                }
                msg = resized.next() => {
                    let Some(msg) = msg else { break };
                    match msg.body().deserialize::<(u64, i32, i32)>() {
                        Ok((got, w, h)) if got == id => Some(WindowEvent::Resized(w, h)),
                        _ => None,
                    }
                }
                _ = tx.closed() => break,
            };
            if let Some(ev) = event {
                if tx.send(ev).await.is_err() {
                    break;
                }
            }
        }
    });
    Ok(rx)
}

#[derive(Default)]
struct Held {
    buttons: HashSet<i32>,
    keycodes: HashSet<u32>,
    keysyms: HashSet<u32>,
}

/// Phiên Mutter đang quay (và điều khiển) một cửa sổ. Đóng bằng [`MutterSession::close`].
pub struct MutterSession {
    conn: Connection,
    /// Phiên RemoteDesktop (có khi Mutter cho phép) — dùng để gửi chuột/bàn phím
    rd: Option<Proxy<'static>>,
    sc: Proxy<'static>,
    stream_path: String,
    pub node_id: u32,
    win: WindowInfo,
    held: Mutex<Held>,
    last_raise: Mutex<Option<Instant>>,
}

async fn proxy_for(
    conn: &Connection,
    dest: &'static str,
    path: impl TryInto<zbus::zvariant::ObjectPath<'static>, Error = zbus::zvariant::Error>,
    iface: &'static str,
) -> Result<Proxy<'static>, String> {
    Proxy::new(
        conn,
        dest,
        path.try_into().map_err(err("Đường dẫn D-Bus"))?,
        iface,
    )
    .await
    .map_err(err("Không tạo được proxy D-Bus"))
}

impl MutterSession {
    pub fn control_available(&self) -> bool {
        self.rd.is_some()
    }

    /// Mở phiên quay cửa sổ `win`. Có RemoteDesktop thì liên kết để điều khiển; không có thì chỉ xem.
    pub async fn open(win: &WindowInfo) -> Result<Self, String> {
        let conn = Connection::session()
            .await
            .map_err(err("Không nối được session D-Bus"))?;

        // RemoteDesktop (tuỳ chọn): lỗi thì quay ở chế độ chỉ xem
        let mut rd: Option<Proxy<'static>> = None;
        let mut rd_id: Option<String> = None;
        match proxy_for(&conn, RD_DEST, RD_PATH, RD_IFACE).await {
            Ok(root) => match root.call_method("CreateSession", &()).await {
                Ok(reply) => {
                    if let Ok(path) = reply.body().deserialize::<OwnedObjectPath>() {
                        if let Ok(p) =
                            proxy_for(&conn, RD_DEST, path.as_str().to_owned(), RD_SESSION_IFACE)
                                .await
                        {
                            rd_id = p.get_property::<String>("SessionId").await.ok();
                            rd = Some(p);
                        }
                    }
                }
                Err(e) => tracing::info!("📺 Mutter RemoteDesktop không dùng được ({e}); chỉ xem"),
            },
            Err(e) => tracing::info!("📺 Mutter RemoteDesktop không có ({e}); chỉ xem"),
        }
        if rd_id.is_none() {
            rd = None;
        }

        let sc_root = proxy_for(&conn, SC_DEST, SC_PATH, SC_IFACE).await?;
        let mut props: HashMap<&str, Value> = HashMap::new();
        if let Some(id) = rd_id.as_deref() {
            props.insert("remote-desktop-session-id", Value::from(id));
        }
        let sc_path: OwnedObjectPath = sc_root
            .call_method("CreateSession", &(props,))
            .await
            .map_err(err("ScreenCast.CreateSession thất bại"))?
            .body()
            .deserialize()
            .map_err(err("Phản hồi CreateSession không hợp lệ"))?;
        let sc = proxy_for(
            &conn,
            SC_DEST,
            sc_path.as_str().to_owned(),
            SC_SESSION_IFACE,
        )
        .await?;

        let mut opts: HashMap<&str, Value> = HashMap::new();
        opts.insert("window-id", Value::from(win.id));
        opts.insert("cursor-mode", Value::from(CURSOR_EMBEDDED));
        let stream_path: OwnedObjectPath = sc
            .call_method("RecordWindow", &(opts,))
            .await
            .map_err(|e| format!("Mutter không cho quay cửa sổ này (RecordWindow): {e}"))?
            .body()
            .deserialize()
            .map_err(err("Phản hồi RecordWindow không hợp lệ"))?;
        let stream = proxy_for(
            &conn,
            SC_DEST,
            stream_path.as_str().to_owned(),
            SC_STREAM_IFACE,
        )
        .await?;
        // Đăng ký tín hiệu TRƯỚC khi Start để không lỡ node id
        let mut added = stream
            .receive_signal("PipeWireStreamAdded")
            .await
            .map_err(err("Không nghe được PipeWireStreamAdded"))?;

        let start_target = rd.as_ref().unwrap_or(&sc);
        start_target
            .call_method("Start", &())
            .await
            .map_err(err("Không bắt đầu được phiên quay cửa sổ"))?;

        let node_id = match tokio::time::timeout(CALL_TIMEOUT, added.next()).await {
            Ok(Some(msg)) => msg
                .body()
                .deserialize::<u32>()
                .map_err(err("node PipeWire không hợp lệ"))?,
            _ => {
                let _ = start_target.call_method("Stop", &()).await;
                return Err("Mutter không cấp luồng PipeWire cho cửa sổ".into());
            }
        };

        Ok(Self {
            conn,
            rd,
            sc,
            stream_path: stream_path.as_str().to_owned(),
            node_id,
            win: win.clone(),
            held: Mutex::new(Held::default()),
            last_raise: Mutex::new(None),
        })
    }

    pub async fn close(&self) {
        if self.rd.is_some() {
            let _ = self.send_input(RemoteInputEvent::ReleaseAll).await;
        }
        let target = self.rd.as_ref().unwrap_or(&self.sc);
        let _ = target.call_method("Stop", &()).await;
        let _ = &self.conn;
    }

    async fn raise_if_due(&self) {
        let due = match self.last_raise.lock() {
            Ok(mut g) => {
                let due = g.is_none_or(|t| t.elapsed() >= RAISE_EVERY);
                if due {
                    *g = Some(Instant::now());
                }
                due
            }
            Err(_) => false,
        };
        if due {
            // Chỉ nâng khi cần: cửa sổ đã focus thì không giành focus của người dùng
            activate_if_needed(self.win.id).await;
        }
    }

    async fn call(
        &self,
        method: &'static str,
        body: impl serde::Serialize + zbus::zvariant::DynamicType,
    ) -> Result<(), String> {
        let rd = self
            .rd
            .as_ref()
            .ok_or("Mutter không cho điều khiển cửa sổ (chỉ xem)")?;
        rd.call_method(method, &body)
            .await
            .map_err(err("Mutter input"))?;
        Ok(())
    }

    /// Đặt con trỏ tới `(nx, ny)` trên cửa sổ
    async fn place(&self, nx: f64, ny: f64) -> Result<(), String> {
        let (x, y) = stream_point(&self.win, nx, ny);
        self.call(
            "NotifyPointerMotionAbsolute",
            (self.stream_path.as_str(), x, y),
        )
        .await
    }

    async fn button(&self, code: i32, pressed: bool) -> Result<(), String> {
        if let Ok(mut h) = self.held.lock() {
            if pressed {
                h.buttons.insert(code);
            } else {
                h.buttons.remove(&code);
            }
        }
        self.call("NotifyPointerButton", (code, pressed)).await
    }

    async fn keycode(&self, code: u32, pressed: bool) -> Result<(), String> {
        if let Ok(mut h) = self.held.lock() {
            if pressed {
                h.keycodes.insert(code);
            } else {
                h.keycodes.remove(&code);
            }
        }
        self.call("NotifyKeyboardKeycode", (code, pressed)).await
    }

    async fn keysym(&self, sym: u32, pressed: bool) -> Result<(), String> {
        if let Ok(mut h) = self.held.lock() {
            if pressed {
                h.keysyms.insert(sym);
            } else {
                h.keysyms.remove(&sym);
            }
        }
        self.call("NotifyKeyboardKeysym", (sym, pressed)).await
    }

    /// Gửi sự kiện chuột/bàn phím vào cửa sổ. Toạ độ chuẩn hoá theo khung cửa sổ đang quay.
    pub async fn send_input(&self, event: RemoteInputEvent) -> Result<(), String> {
        if self.rd.is_none() {
            return Err("Phiên quay cửa sổ chưa có quyền điều khiển (chỉ xem)".into());
        }
        match event {
            RemoteInputEvent::Move { x, y } => self.place(x, y).await?,
            RemoteInputEvent::MouseDown { button, x, y } => {
                self.raise_if_due().await;
                if let (Some(nx), Some(ny)) = (x, y) {
                    self.place(nx, ny).await?;
                }
                self.button(button_to_evdev(button), true).await?;
            }
            RemoteInputEvent::MouseUp { button, x, y } => {
                if let (Some(nx), Some(ny)) = (x, y) {
                    self.place(nx, ny).await?;
                }
                self.button(button_to_evdev(button), false).await?;
            }
            RemoteInputEvent::Scroll { dx, dy } => {
                let sy = scroll_steps(dy);
                if sy != 0 {
                    self.call("NotifyPointerAxisDiscrete", (0u32, sy)).await?;
                }
                let sx = scroll_steps(dx);
                if sx != 0 {
                    self.call("NotifyPointerAxisDiscrete", (1u32, sx)).await?;
                }
            }
            RemoteInputEvent::KeyDown { key, text } => {
                if let Some(code) = key_to_evdev(&key) {
                    self.keycode(code as u32, true).await?;
                } else if let Some(sym) = key_to_keysym(&key) {
                    self.keysym(sym as u32, true).await?;
                } else if let Some(ch) = text.as_deref().and_then(|t| t.chars().next()) {
                    if let Some(sym) = char_to_keysym(ch) {
                        self.keysym(sym as u32, true).await?;
                        self.keysym(sym as u32, false).await?;
                    }
                }
            }
            RemoteInputEvent::KeyUp { key } => {
                if let Some(code) = key_to_evdev(&key) {
                    self.keycode(code as u32, false).await?;
                } else if let Some(sym) = key_to_keysym(&key) {
                    self.keysym(sym as u32, false).await?;
                }
            }
            RemoteInputEvent::Text { text } => {
                for ch in text.chars() {
                    if let Some(sym) = char_to_keysym(ch) {
                        self.keysym(sym as u32, true).await?;
                        self.keysym(sym as u32, false).await?;
                    }
                }
            }
            RemoteInputEvent::ReleaseAll => {
                let (buttons, keycodes, keysyms) = match self.held.lock() {
                    Ok(mut h) => (
                        h.buttons.drain().collect::<Vec<_>>(),
                        h.keycodes.drain().collect::<Vec<_>>(),
                        h.keysyms.drain().collect::<Vec<_>>(),
                    ),
                    Err(_) => Default::default(),
                };
                for b in buttons {
                    let _ = self.button(b, false).await;
                }
                for k in keycodes {
                    let _ = self.keycode(k, false).await;
                }
                for s in keysyms {
                    let _ = self.keysym(s, false).await;
                }
            }
        }
        Ok(())
    }
}

/// Chạy `gst-launch-1.0 -v pipewiresrc path=N num-buffers=1 ! videoconvert ! fakesink` để biết kích thước khung của stream.
/// Node vừa được Mutter báo có thể chưa kết nối được ngay ("target not found"), nên thử lại tới ~8 giây.
pub async fn probe_stream_size(node_id: u32) -> Result<(u32, u32), String> {
    let deadline = Instant::now() + Duration::from_secs(8);
    let mut last = String::from("Không đọc được kích thước khung của luồng cửa sổ");
    loop {
        let mut cmd = tokio::process::Command::new("gst-launch-1.0");
        cmd.args([
            "-v",
            "pipewiresrc",
            &format!("path={node_id}"),
            "num-buffers=1",
            "!",
            // Không có videoconvert thì pipewiresrc nối thẳng fakesink không thương lượng được định dạng
            // và báo "target not found" dù node vẫn còn.
            "videoconvert",
            "!",
            "fakesink",
        ])
        .stdin(std::process::Stdio::null())
        .kill_on_drop(true);
        match tokio::time::timeout(Duration::from_secs(4), cmd.output()).await {
            Ok(Ok(out)) => {
                let text = String::from_utf8_lossy(&out.stdout);
                if let Some(size) = super::parse_stream_size(&text) {
                    return Ok(size);
                }
                let stderr = String::from_utf8_lossy(&out.stderr);
                if let Some(line) = stderr.lines().find(|l| l.contains("ERROR")) {
                    last = format!(
                        "Không đọc được kích thước khung của luồng cửa sổ: {}",
                        line.trim()
                    );
                }
            }
            Ok(Err(e)) => return Err(format!("Không chạy được gst-launch-1.0: {e}")),
            Err(_) => last = "Hết thời gian đọc kích thước luồng cửa sổ".to_string(),
        }
        if Instant::now() >= deadline {
            return Err(last);
        }
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn windows_sorted_focused_first_then_app() {
        let json = r#"[
            {"id":1,"title":"b","app":"Zed","w":10,"h":10},
            {"id":2,"title":"a","app":"calc","w":10,"h":10},
            {"id":3,"title":"c","app":"zzz","w":10,"h":10,"focused":true}
        ]"#;
        let list = parse_windows(json).unwrap();
        assert_eq!(list.iter().map(|w| w.id).collect::<Vec<_>>(), vec![3, 2, 1]);
    }

    #[test]
    fn invalid_json_is_an_error() {
        assert!(parse_windows("not json").is_err());
    }

    #[test]
    fn missing_extension_message_mentions_uuid() {
        let e = missing_extension_error();
        assert!(e.needs_extension && e.message.contains(EXTENSION_UUID));
    }
}
