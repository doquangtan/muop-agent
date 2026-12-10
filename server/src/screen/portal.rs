//! Mở phiên chia sẻ màn hình (và điều khiển chuột/bàn phím từ xa) qua `xdg-desktop-portal`.
//!
//! Trên Wayland không có cách nào khác để đọc khung hình và gửi phím/chuột mà không hỏi người dùng.
//! Khi bật chế độ điều khiển, máy chủ mở phiên kết hợp `RemoteDesktop` + `ScreenCast` trên cùng một
//! `session_handle`: hộp thoại GNOME hiện một lần duy nhất cho cả màn hình và chuột/bàn phím,
//! kèm `restore_token` (`persist_mode = 2`) để các lần sau không hỏi lại.
//! Nếu môi trường không hỗ trợ `RemoteDesktop`, tự động lùi về `ScreenCast` thuần (chỉ xem).

use super::input::{
    button_to_evdev, char_to_keysym, key_to_evdev, key_to_keysym, scroll_steps, RemoteInputEvent,
};
use futures_util::StreamExt;
use std::collections::{HashMap, HashSet};
use std::os::fd::OwnedFd;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use zbus::proxy::{Builder as ProxyBuilder, CacheProperties, SignalStream};
use zbus::zvariant::{ObjectPath, OwnedObjectPath, OwnedValue, Value};
use zbus::{Connection, Proxy};

const PORTAL_DEST: &str = "org.freedesktop.portal.Desktop";
const PORTAL_PATH: &str = "/org/freedesktop/portal/desktop";
const SCREENCAST_IFACE: &str = "org.freedesktop.portal.ScreenCast";
const REMOTE_DESKTOP_IFACE: &str = "org.freedesktop.portal.RemoteDesktop";
const REQUEST_IFACE: &str = "org.freedesktop.portal.Request";
const SESSION_IFACE: &str = "org.freedesktop.portal.Session";

/// Thời gian tối đa chờ người dùng xác nhận trong hộp thoại của portal
const USER_TIMEOUT: Duration = Duration::from_secs(180);

/// Nguồn: 1 = màn hình (monitor). Cursor: 2 = vẽ con trỏ vào khung hình.
const SOURCE_MONITOR: u32 = 1;
const CURSOR_EMBEDDED: u32 = 2;
/// Thiết bị RemoteDesktop: 1 = bàn phím, 2 = chuột (pointer)
const DEVICE_KEYBOARD: u32 = 1;
const DEVICE_POINTER: u32 = 2;
/// Trục cuộn cho `NotifyPointerAxisDiscrete`: 0 = dọc, 1 = ngang
const AXIS_VERTICAL: u32 = 0;
const AXIS_HORIZONTAL: u32 = 1;
/// persist_mode 2: nhớ quyền cho đến khi người dùng thu hồi
const PERSIST_UNTIL_REVOKED: u32 = 2;

type Results = HashMap<String, OwnedValue>;

#[derive(Default)]
struct HeldInputs {
    buttons: HashSet<i32>,
    keycodes: HashSet<i32>,
    keysyms: HashSet<i32>,
}

/// Phiên portal đang mở (ScreenCast hoặc RemoteDesktop + ScreenCast). Đóng bằng [`PortalSession::close`].
pub struct PortalSession {
    conn: Connection,
    session: OwnedObjectPath,
    remote_proxy: Option<Proxy<'static>>,
    node_id: u32,
    coord_size: (f64, f64),
    control_enabled: bool,
    held: Mutex<HeldInputs>,
}

/// Kết quả mở phiên: phiên portal, fd của PipeWire remote, id node màn hình và trạng thái quyền điều khiển
pub struct OpenedStream {
    pub session: Arc<PortalSession>,
    pub fd: OwnedFd,
    pub node_id: u32,
    /// Kích thước màn hình nguồn (pixel logic), nếu portal báo
    pub source_size: Option<(u32, u32)>,
    /// Token mới do portal trả về (nếu có), dùng cho lần mở sau
    pub restore_token: Option<String>,
    /// Phiên này có quyền gửi chuột và bàn phím qua RemoteDesktop không
    pub control_enabled: bool,
    /// Thông báo giải thích khi `control_enabled == false`
    pub control_error: String,
}

enum PortalError {
    Cancelled,
    Other(String),
}

static TOKEN_COUNTER: AtomicU64 = AtomicU64::new(0);

/// Handle token hợp lệ cho portal (chỉ gồm chữ và số)
fn new_token(prefix: &str) -> String {
    let n = TOKEN_COUNTER.fetch_add(1, Ordering::Relaxed);
    format!("{prefix}{}x{n}", std::process::id())
}

/// Tên người gửi (":1.42") đổi thành "1_42" theo quy tắc đường dẫn request của portal
fn sanitize_sender(unique: &str) -> String {
    unique.trim_start_matches(':').replace('.', "_")
}

fn err<E: std::fmt::Display>(ctx: &'static str) -> impl FnOnce(E) -> String {
    move |e| format!("{ctx}: {e}")
}

/// Đọc `Response` của một request portal: (code, results). Code 0 = thành công, 1 = người dùng hủy.
async fn read_response(stream: &mut SignalStream<'_>) -> Result<Results, PortalError> {
    let msg = tokio::time::timeout(USER_TIMEOUT, stream.next())
        .await
        .map_err(|_| PortalError::Other("Hết thời gian chờ xác nhận chia sẻ màn hình".into()))?
        .ok_or_else(|| PortalError::Other("Portal đóng kênh phản hồi".into()))?;
    let (code, results): (u32, Results) = msg
        .body()
        .deserialize()
        .map_err(|e| PortalError::Other(format!("Không đọc được phản hồi của portal: {e}")))?;
    match code {
        0 => Ok(results),
        1 => Err(PortalError::Cancelled),
        _ => Err(PortalError::Other(
            "Portal từ chối yêu cầu chia sẻ màn hình".into(),
        )),
    }
}

async fn uncached_proxy(
    conn: &Connection,
    path: String,
    iface: &'static str,
) -> Result<Proxy<'static>, zbus::Error> {
    ProxyBuilder::<Proxy<'static>>::new(conn)
        .destination(PORTAL_DEST)?
        .path(path)?
        .interface(iface)?
        .cache_properties(CacheProperties::No)
        .build()
        .await
}

/// Proxy của request portal, tạo trước khi gọi để không bỏ lỡ `Response`
async fn request_proxy(
    conn: &Connection,
    sender: &str,
    handle_token: &str,
) -> Result<Proxy<'static>, String> {
    let path = format!(
        "{PORTAL_PATH}/request/{}/{handle_token}",
        sanitize_sender(sender)
    );
    uncached_proxy(conn, path, REQUEST_IFACE)
        .await
        .map_err(err("Không tạo được request portal"))
}

fn str_value(v: &OwnedValue) -> Option<String> {
    String::try_from(v.try_clone().ok()?).ok()
}

fn u32_value(v: &OwnedValue) -> Option<u32> {
    u32::try_from(v.try_clone().ok()?).ok()
}

/// `session_handle` là kiểu `s` (chuỗi) trong spec portal, không phải `o` (object path)
fn session_path(v: &OwnedValue) -> Result<OwnedObjectPath, String> {
    let text = String::try_from(v.try_clone().map_err(err("session_handle"))?)
        .map_err(err("session_handle"))?;
    OwnedObjectPath::try_from(text).map_err(err("session_handle"))
}

/// Mục đầu của `streams` (kiểu `a(ua{sv})`): (node id, thuộc tính)
fn first_stream(v: &OwnedValue) -> Result<(u32, Results), String> {
    let streams: Vec<(u32, Results)> = v
        .try_clone()
        .map_err(err("streams"))?
        .try_into()
        .map_err(err("streams"))?;
    streams
        .into_iter()
        .next()
        .ok_or_else(|| "Không có màn hình nào được chọn".to_string())
}

/// Kích thước màn hình trong thuộc tính `size` (kiểu `(ii)`)
fn stream_size(props: &Results) -> Option<(u32, u32)> {
    let (w, h): (i32, i32) = props.get("size")?.try_clone().ok()?.try_into().ok()?;
    (w > 0 && h > 0).then_some((w as u32, h as u32))
}

async fn close_raw_session(conn: &Connection, session: &OwnedObjectPath) {
    if let Ok(proxy) = uncached_proxy(conn, session.as_str().to_string(), SESSION_IFACE).await {
        let _ = proxy.call_method("Close", &()).await;
    }
}

/// Mở phiên portal: nếu `with_control` thì thử kết hợp `RemoteDesktop` + `ScreenCast`
/// để điều khiển chuột/bàn phím; nếu desktop không hỗ trợ `RemoteDesktop` thì lùi về `ScreenCast` thuần.
pub async fn open(
    restore_token: Option<String>,
    with_control: bool,
) -> Result<OpenedStream, String> {
    if !crate::infra::platform::IS_LINUX {
        return Err("Quay màn hình chỉ hỗ trợ Linux (xdg-desktop-portal và PipeWire)".into());
    }
    if with_control {
        match open_remote_desktop(restore_token).await {
            Ok(stream) => return Ok(stream),
            Err(PortalError::Cancelled) => return Err("Đã hủy chia sẻ màn hình".into()),
            Err(PortalError::Other(reason)) => {
                tracing::warn!(
                    "RemoteDesktop portal không khả dụng ({reason}), lùi về ScreenCast chỉ xem"
                );
                let mut fallback = open_screencast_only(None).await?;
                fallback.control_error = format!(
                    "Môi trường desktop không hỗ trợ điều khiển từ xa (RemoteDesktop portal): {reason}"
                );
                return Ok(fallback);
            }
        }
    }
    let mut stream = open_screencast_only(restore_token).await?;
    stream.control_error =
        "Phiên chia sẻ màn hình hiện tại chưa có quyền điều khiển chuột và bàn phím. Bấm \"Bật quyền điều khiển\" để cấp quyền.".into();
    Ok(stream)
}

/// Mở phiên kết hợp `RemoteDesktop` + `ScreenCast` trên cùng `session_handle`
async fn open_remote_desktop(restore_token: Option<String>) -> Result<OpenedStream, PortalError> {
    let conn = Connection::session()
        .await
        .map_err(|e| PortalError::Other(format!("Không kết nối được session D-Bus: {e}")))?;
    let sender = conn
        .unique_name()
        .map(|n| n.to_string())
        .ok_or_else(|| PortalError::Other("Session D-Bus chưa có tên".into()))?;
    let remote = uncached_proxy(&conn, PORTAL_PATH.to_string(), REMOTE_DESKTOP_IFACE)
        .await
        .map_err(|e| PortalError::Other(format!("Không tìm thấy RemoteDesktop portal: {e}")))?;
    let screencast = uncached_proxy(&conn, PORTAL_PATH.to_string(), SCREENCAST_IFACE)
        .await
        .map_err(|e| PortalError::Other(format!("Không tìm thấy ScreenCast portal: {e}")))?;

    // 1. RemoteDesktop.CreateSession
    let create_token = new_token("rdcreate");
    let create = request_proxy(&conn, &sender, &create_token)
        .await
        .map_err(PortalError::Other)?;
    let mut create_stream = create
        .receive_signal("Response")
        .await
        .map_err(|e| PortalError::Other(format!("Không lắng nghe được portal: {e}")))?;
    let mut opts: HashMap<&str, Value> = HashMap::new();
    let session_token = new_token("rdsession");
    opts.insert("handle_token", Value::from(create_token.as_str()));
    opts.insert("session_handle_token", Value::from(session_token.as_str()));
    remote
        .call_method("CreateSession", &(opts))
        .await
        .map_err(|e| PortalError::Other(format!("RemoteDesktop.CreateSession thất bại: {e}")))?;
    let created = read_response(&mut create_stream).await?;
    drop(create_stream);
    let session = session_path(
        created
            .get("session_handle")
            .ok_or_else(|| PortalError::Other("Portal không trả về session_handle".into()))?,
    )
    .map_err(PortalError::Other)?;
    let session_ref: ObjectPath<'_> = session.as_ref();

    // 2. RemoteDesktop.SelectDevices (persist_mode + restore_token chỉ đặt ở đây khi kết hợp với ScreenCast)
    let dev_token = new_token("rddev");
    let dev = request_proxy(&conn, &sender, &dev_token)
        .await
        .map_err(PortalError::Other)?;
    let mut dev_stream = dev
        .receive_signal("Response")
        .await
        .map_err(|e| PortalError::Other(format!("Không lắng nghe được portal: {e}")))?;
    let mut dev_opts: HashMap<&str, Value> = HashMap::new();
    dev_opts.insert("handle_token", Value::from(dev_token.as_str()));
    dev_opts.insert("types", Value::from(DEVICE_KEYBOARD | DEVICE_POINTER));
    dev_opts.insert("persist_mode", Value::from(PERSIST_UNTIL_REVOKED));
    if let Some(tok) = restore_token.as_deref().filter(|t| !t.is_empty()) {
        dev_opts.insert("restore_token", Value::from(tok));
    }
    if let Err(e) = remote
        .call_method("SelectDevices", &(session_ref.clone(), dev_opts))
        .await
    {
        close_raw_session(&conn, &session).await;
        return Err(PortalError::Other(format!(
            "RemoteDesktop.SelectDevices thất bại: {e}"
        )));
    }
    if let Err(e) = read_response(&mut dev_stream).await {
        close_raw_session(&conn, &session).await;
        return Err(e);
    }
    drop(dev_stream);

    // 3. ScreenCast.SelectSources trên cùng phiên (không truyền persist_mode/restore_token theo spec)
    let select_token = new_token("rdsrc");
    let select = request_proxy(&conn, &sender, &select_token)
        .await
        .map_err(PortalError::Other)?;
    let mut select_stream = select
        .receive_signal("Response")
        .await
        .map_err(|e| PortalError::Other(format!("Không lắng nghe được portal: {e}")))?;
    let mut sel: HashMap<&str, Value> = HashMap::new();
    sel.insert("handle_token", Value::from(select_token.as_str()));
    sel.insert("types", Value::from(SOURCE_MONITOR));
    sel.insert("multiple", Value::from(false));
    sel.insert("cursor_mode", Value::from(CURSOR_EMBEDDED));
    if let Err(e) = screencast
        .call_method("SelectSources", &(session_ref.clone(), sel))
        .await
    {
        close_raw_session(&conn, &session).await;
        return Err(PortalError::Other(format!(
            "ScreenCast.SelectSources thất bại: {e}"
        )));
    }
    if let Err(e) = read_response(&mut select_stream).await {
        close_raw_session(&conn, &session).await;
        return Err(e);
    }
    drop(select_stream);

    // 4. RemoteDesktop.Start: hộp thoại xác nhận một lần cho cả màn hình lẫn chuột/bàn phím
    let start_token = new_token("rdstart");
    let start = request_proxy(&conn, &sender, &start_token)
        .await
        .map_err(PortalError::Other)?;
    let mut start_stream = start
        .receive_signal("Response")
        .await
        .map_err(|e| PortalError::Other(format!("Không lắng nghe được portal: {e}")))?;
    let mut start_opts: HashMap<&str, Value> = HashMap::new();
    start_opts.insert("handle_token", Value::from(start_token.as_str()));
    if let Err(e) = remote
        .call_method("Start", &(session_ref.clone(), "", start_opts))
        .await
    {
        close_raw_session(&conn, &session).await;
        return Err(PortalError::Other(format!(
            "RemoteDesktop.Start thất bại: {e}"
        )));
    }
    let started = match read_response(&mut start_stream).await {
        Ok(res) => res,
        Err(e) => {
            close_raw_session(&conn, &session).await;
            return Err(e);
        }
    };
    drop(start_stream);

    let (node_id, props) = match started
        .get("streams")
        .ok_or_else(|| "Portal không trả về danh sách màn hình".to_string())
        .and_then(first_stream)
    {
        Ok(pair) => pair,
        Err(e) => {
            close_raw_session(&conn, &session).await;
            return Err(PortalError::Other(e));
        }
    };
    let source_size = stream_size(&props);
    let devices = started.get("devices").and_then(u32_value).unwrap_or(0);
    let control_enabled = (devices & (DEVICE_KEYBOARD | DEVICE_POINTER)) != 0;
    let control_error = if control_enabled {
        String::new()
    } else {
        "Quyền điều khiển chuột/bàn phím chưa được bật trong hộp thoại chia sẻ màn hình của hệ thống.".into()
    };
    let new_restore = started.get("restore_token").and_then(str_value);

    // 5. ScreenCast.OpenPipeWireRemote
    let reply = match screencast
        .call_method(
            "OpenPipeWireRemote",
            &(session_ref.clone(), HashMap::<&str, Value>::new()),
        )
        .await
    {
        Ok(r) => r,
        Err(e) => {
            close_raw_session(&conn, &session).await;
            return Err(PortalError::Other(format!(
                "OpenPipeWireRemote thất bại: {e}"
            )));
        }
    };
    let fd: zbus::zvariant::OwnedFd = match reply.body().deserialize() {
        Ok(f) => f,
        Err(e) => {
            close_raw_session(&conn, &session).await;
            return Err(PortalError::Other(format!(
                "Không nhận được fd PipeWire: {e}"
            )));
        }
    };
    let fd: OwnedFd = fd.into();
    let (cw, ch) = source_size.unwrap_or((1920, 1080));

    let remote_owned = uncached_proxy(&conn, PORTAL_PATH.to_string(), REMOTE_DESKTOP_IFACE)
        .await
        .map_err(|e| PortalError::Other(format!("Không tạo được proxy điều khiển: {e}")))?;

    let portal_session = Arc::new(PortalSession {
        conn,
        session,
        remote_proxy: Some(remote_owned),
        node_id,
        coord_size: (cw as f64, ch as f64),
        control_enabled,
        held: Mutex::new(HeldInputs::default()),
    });

    Ok(OpenedStream {
        session: portal_session,
        fd,
        node_id,
        source_size,
        restore_token: new_restore,
        control_enabled,
        control_error,
    })
}

/// Mở phiên ScreenCast thuần (chỉ xem, không điều khiển)
async fn open_screencast_only(restore_token: Option<String>) -> Result<OpenedStream, String> {
    let conn = Connection::session()
        .await
        .map_err(err("Không kết nối được session D-Bus"))?;
    let sender = conn
        .unique_name()
        .map(|n| n.to_string())
        .ok_or("Session D-Bus chưa có tên")?;
    let portal = uncached_proxy(&conn, PORTAL_PATH.to_string(), SCREENCAST_IFACE)
        .await
        .map_err(err("Không tìm thấy xdg-desktop-portal ScreenCast"))?;

    // 1. CreateSession
    let create_token = new_token("create");
    let create = request_proxy(&conn, &sender, &create_token).await?;
    let mut create_stream = create
        .receive_signal("Response")
        .await
        .map_err(err("Không lắng nghe được portal"))?;
    let mut opts: HashMap<&str, Value> = HashMap::new();
    let session_token = new_token("session");
    opts.insert("handle_token", Value::from(create_token.as_str()));
    opts.insert("session_handle_token", Value::from(session_token.as_str()));
    portal
        .call_method("CreateSession", &(opts))
        .await
        .map_err(err("CreateSession thất bại"))?;
    let created = read_response(&mut create_stream)
        .await
        .map_err(|e| match e {
            PortalError::Cancelled => "Đã hủy chia sẻ màn hình".to_string(),
            PortalError::Other(msg) => msg,
        })?;
    drop(create_stream);
    let session = session_path(
        created
            .get("session_handle")
            .ok_or("Portal không trả về session_handle")?,
    )?;
    let session_ref: ObjectPath<'_> = session.as_ref();

    // 2. SelectSources
    let select_token = new_token("select");
    let select = request_proxy(&conn, &sender, &select_token).await?;
    let mut select_stream = select
        .receive_signal("Response")
        .await
        .map_err(err("Không lắng nghe được portal"))?;
    let mut sel: HashMap<&str, Value> = HashMap::new();
    sel.insert("handle_token", Value::from(select_token.as_str()));
    sel.insert("types", Value::from(SOURCE_MONITOR));
    sel.insert("multiple", Value::from(false));
    sel.insert("cursor_mode", Value::from(CURSOR_EMBEDDED));
    sel.insert("persist_mode", Value::from(PERSIST_UNTIL_REVOKED));
    if let Some(tok) = restore_token.as_deref().filter(|t| !t.is_empty()) {
        sel.insert("restore_token", Value::from(tok));
    }
    portal
        .call_method("SelectSources", &(session_ref.clone(), sel))
        .await
        .map_err(err("SelectSources thất bại"))?;
    read_response(&mut select_stream)
        .await
        .map_err(|e| match e {
            PortalError::Cancelled => "Đã hủy chia sẻ màn hình".to_string(),
            PortalError::Other(msg) => msg,
        })?;
    drop(select_stream);

    // 3. Start
    let start_token = new_token("start");
    let start = request_proxy(&conn, &sender, &start_token).await?;
    let mut start_stream = start
        .receive_signal("Response")
        .await
        .map_err(err("Không lắng nghe được portal"))?;
    let mut start_opts: HashMap<&str, Value> = HashMap::new();
    start_opts.insert("handle_token", Value::from(start_token.as_str()));
    portal
        .call_method("Start", &(session_ref.clone(), "", start_opts))
        .await
        .map_err(err("Start thất bại"))?;
    let started = read_response(&mut start_stream)
        .await
        .map_err(|e| match e {
            PortalError::Cancelled => "Đã hủy chia sẻ màn hình".to_string(),
            PortalError::Other(msg) => msg,
        })?;
    drop(start_stream);

    let (node_id, props) = first_stream(
        started
            .get("streams")
            .ok_or("Portal không trả về danh sách màn hình")?,
    )?;
    let source_size = stream_size(&props);
    let new_restore = started.get("restore_token").and_then(str_value);

    // 4. OpenPipeWireRemote
    let reply = portal
        .call_method(
            "OpenPipeWireRemote",
            &(session_ref.clone(), HashMap::<&str, Value>::new()),
        )
        .await
        .map_err(err("OpenPipeWireRemote thất bại"))?;
    let fd: zbus::zvariant::OwnedFd = reply
        .body()
        .deserialize()
        .map_err(err("Không nhận được fd PipeWire"))?;
    let fd: OwnedFd = fd.into();
    let (cw, ch) = source_size.unwrap_or((1920, 1080));

    Ok(OpenedStream {
        session: Arc::new(PortalSession {
            conn,
            session,
            remote_proxy: None,
            node_id,
            coord_size: (cw as f64, ch as f64),
            control_enabled: false,
            held: Mutex::new(HeldInputs::default()),
        }),
        fd,
        node_id,
        source_size,
        restore_token: new_restore,
        control_enabled: false,
        control_error: String::new(),
    })
}

impl PortalSession {
    pub fn control_enabled(&self) -> bool {
        self.control_enabled && self.remote_proxy.is_some()
    }

    async fn move_abs(&self, proxy: &Proxy<'static>, nx: f64, ny: f64) -> Result<(), String> {
        let x = nx.clamp(0.0, 1.0) * self.coord_size.0;
        let y = ny.clamp(0.0, 1.0) * self.coord_size.1;
        let opts: HashMap<&str, Value> = HashMap::new();
        proxy
            .call_method(
                "NotifyPointerMotionAbsolute",
                &(self.session.as_ref(), opts, self.node_id, x, y),
            )
            .await
            .map_err(err("NotifyPointerMotionAbsolute"))?;
        Ok(())
    }

    async fn pointer_button(
        &self,
        proxy: &Proxy<'static>,
        code: i32,
        pressed: bool,
    ) -> Result<(), String> {
        if let Ok(mut h) = self.held.lock() {
            if pressed {
                h.buttons.insert(code);
            } else {
                h.buttons.remove(&code);
            }
        }
        let opts: HashMap<&str, Value> = HashMap::new();
        proxy
            .call_method(
                "NotifyPointerButton",
                &(
                    self.session.as_ref(),
                    opts,
                    code,
                    if pressed { 1u32 } else { 0u32 },
                ),
            )
            .await
            .map_err(err("NotifyPointerButton"))?;
        Ok(())
    }

    async fn key_code(
        &self,
        proxy: &Proxy<'static>,
        code: i32,
        pressed: bool,
    ) -> Result<(), String> {
        if let Ok(mut h) = self.held.lock() {
            if pressed {
                h.keycodes.insert(code);
            } else {
                h.keycodes.remove(&code);
            }
        }
        let opts: HashMap<&str, Value> = HashMap::new();
        proxy
            .call_method(
                "NotifyKeyboardKeycode",
                &(
                    self.session.as_ref(),
                    opts,
                    code,
                    if pressed { 1u32 } else { 0u32 },
                ),
            )
            .await
            .map_err(err("NotifyKeyboardKeycode"))?;
        Ok(())
    }

    async fn key_sym(&self, proxy: &Proxy<'static>, sym: i32, pressed: bool) -> Result<(), String> {
        if let Ok(mut h) = self.held.lock() {
            if pressed {
                h.keysyms.insert(sym);
            } else {
                h.keysyms.remove(&sym);
            }
        }
        let opts: HashMap<&str, Value> = HashMap::new();
        proxy
            .call_method(
                "NotifyKeyboardKeysym",
                &(
                    self.session.as_ref(),
                    opts,
                    sym,
                    if pressed { 1u32 } else { 0u32 },
                ),
            )
            .await
            .map_err(err("NotifyKeyboardKeysym"))?;
        Ok(())
    }

    /// Gửi sự kiện chuột / bàn phím tới phiên RemoteDesktop đang mở.
    pub async fn send_input(&self, event: RemoteInputEvent) -> Result<(), String> {
        let Some(proxy) = self.remote_proxy.as_ref().filter(|_| self.control_enabled) else {
            return Err("Phiên màn hình chưa bật quyền điều khiển từ xa".into());
        };
        match event {
            RemoteInputEvent::Move { x, y } => self.move_abs(proxy, x, y).await?,
            RemoteInputEvent::MouseDown { button, x, y } => {
                if let (Some(nx), Some(ny)) = (x, y) {
                    self.move_abs(proxy, nx, ny).await?;
                }
                self.pointer_button(proxy, button_to_evdev(button), true)
                    .await?;
            }
            RemoteInputEvent::MouseUp { button, x, y } => {
                if let (Some(nx), Some(ny)) = (x, y) {
                    self.move_abs(proxy, nx, ny).await?;
                }
                self.pointer_button(proxy, button_to_evdev(button), false)
                    .await?;
            }
            RemoteInputEvent::Scroll { dx, dy } => {
                let sy = scroll_steps(dy);
                if sy != 0 {
                    let opts: HashMap<&str, Value> = HashMap::new();
                    proxy
                        .call_method(
                            "NotifyPointerAxisDiscrete",
                            &(self.session.as_ref(), opts, AXIS_VERTICAL, sy),
                        )
                        .await
                        .map_err(err("NotifyPointerAxisDiscrete(V)"))?;
                }
                let sx = scroll_steps(dx);
                if sx != 0 {
                    let opts: HashMap<&str, Value> = HashMap::new();
                    proxy
                        .call_method(
                            "NotifyPointerAxisDiscrete",
                            &(self.session.as_ref(), opts, AXIS_HORIZONTAL, sx),
                        )
                        .await
                        .map_err(err("NotifyPointerAxisDiscrete(H)"))?;
                }
            }
            RemoteInputEvent::KeyDown { key, text } => {
                if let Some(code) = key_to_evdev(&key) {
                    self.key_code(proxy, code, true).await?;
                } else if let Some(sym) = key_to_keysym(&key) {
                    self.key_sym(proxy, sym, true).await?;
                } else if let Some(ch) = text.as_deref().and_then(|t| t.chars().next()) {
                    if let Some(sym) = char_to_keysym(ch) {
                        self.key_sym(proxy, sym, true).await?;
                        self.key_sym(proxy, sym, false).await?;
                    }
                }
            }
            RemoteInputEvent::KeyUp { key } => {
                if let Some(code) = key_to_evdev(&key) {
                    self.key_code(proxy, code, false).await?;
                } else if let Some(sym) = key_to_keysym(&key) {
                    self.key_sym(proxy, sym, false).await?;
                }
            }
            RemoteInputEvent::Text { text } => {
                for ch in text.chars() {
                    if let Some(sym) = char_to_keysym(ch) {
                        self.key_sym(proxy, sym, true).await?;
                        self.key_sym(proxy, sym, false).await?;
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
                    Err(_) => (Vec::new(), Vec::new(), Vec::new()),
                };
                for btn in buttons {
                    let _ = self.pointer_button(proxy, btn, false).await;
                }
                for code in keycodes {
                    let _ = self.key_code(proxy, code, false).await;
                }
                for sym in keysyms {
                    let _ = self.key_sym(proxy, sym, false).await;
                }
            }
        }
        Ok(())
    }

    /// Đóng phiên portal để dừng chia sẻ và ẩn chỉ báo
    pub async fn close(&self) {
        if self.control_enabled() {
            let _ = self.send_input(RemoteInputEvent::ReleaseAll).await;
        }
        close_raw_session(&self.conn, &self.session).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use zbus::zvariant::{Array, Structure};

    #[test]
    fn session_handle_is_a_string() {
        let v = OwnedValue::try_from(Value::from(
            "/org/freedesktop/portal/desktop/session/1_2/abc",
        ))
        .unwrap();
        let path = session_path(&v).unwrap();
        assert_eq!(
            path.as_str(),
            "/org/freedesktop/portal/desktop/session/1_2/abc"
        );
    }

    #[test]
    fn first_stream_reads_node_and_size() {
        let mut props: HashMap<String, Value> = HashMap::new();
        props.insert("size".into(), Value::from((1920i32, 1080i32)));
        let entry = Value::Structure(Structure::from((77u32, props)));
        let array = Value::Array(Array::from(vec![entry]));
        let v = OwnedValue::try_from(array).unwrap();
        let (node, props) = first_stream(&v).unwrap();
        assert_eq!(node, 77);
        assert_eq!(stream_size(&props), Some((1920, 1080)));
    }
}
