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
const DISPLAY_CONFIG: &str = "org.gnome.Mutter.DisplayConfig";
const DISPLAY_CONFIG_PATH: &str = "/org/gnome/Mutter/DisplayConfig";
const POWER_SAVE_MODE: &str = "PowerSaveMode";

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

/// Thông tin một màn hình trong phiên ScreenCast portal
#[derive(Debug, Clone)]
pub struct PortalStreamInfo {
    pub node_id: u32,
    /// Kích thước màn hình nguồn (pixel logic), nếu portal báo
    pub size: Option<(u32, u32)>,
    /// Mã định danh màn hình do portal báo (nếu có)
    pub id: String,
}

/// Phiên portal đang mở (ScreenCast hoặc RemoteDesktop + ScreenCast). Đóng bằng [`PortalSession::close`].
pub struct PortalSession {
    conn: Connection,
    session: OwnedObjectPath,
    remote_proxy: Option<Proxy<'static>>,
    /// Màn hình đang điều khiển (`node_id`, `(coord_w, coord_h)`); đổi được khi chuyển màn hình
    active: Mutex<(u32, (f64, f64))>,
    control_enabled: bool,
    held: Mutex<HeldInputs>,
}

/// Kết quả mở phiên: phiên portal, fd của PipeWire remote, danh sách màn hình và trạng thái quyền điều khiển
pub struct OpenedStream {
    pub session: Arc<PortalSession>,
    pub fd: OwnedFd,
    pub streams: Vec<PortalStreamInfo>,
    /// Token mới do portal trả về (nếu có), dùng cho lần mở sau
    pub restore_token: Option<String>,
    /// Phiên này có quyền gửi chuột và bàn phím qua RemoteDesktop không
    pub control_enabled: bool,
    /// Thông báo giải thích khi `control_enabled == false`
    pub control_error: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum PortalError {
    /// Người dùng hủy hộp thoại hoặc phiên bị dừng từ bên ngoài
    Cancelled,
    /// Người dùng không chọn màn hình, từ chối hoặc hết giờ — KHÔNG mở hộp thoại dự phòng
    Rejected(String),
    /// Môi trường không hỗ trợ RemoteDesktop portal — có thể lùi về ScreenCast chỉ xem
    Unsupported(String),
}

impl PortalError {
    #[cfg_attr(not(test), allow(dead_code))]
    fn is_fallback_allowed(&self) -> bool {
        matches!(self, Self::Unsupported(_))
    }
}

/// Thông báo khi người dùng bấm Chia sẻ mà không chọn màn hình nào
const NO_SCREEN_SELECTED_MSG: &str =
    "Không có màn hình nào được chọn. Hãy chọn ít nhất 1 màn hình rồi bấm Chia sẻ.";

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
/// Nếu có `cancel`, việc gọi `ScreenManager::stop()` sẽ hủy chờ ngay lập tức thay vì kẹt tới hết `USER_TIMEOUT`.
async fn read_response(
    stream: &mut SignalStream<'_>,
    mut cancel: Option<(&mut tokio::sync::watch::Receiver<u64>, u64)>,
    code2_unsupported: bool,
) -> Result<Results, PortalError> {
    let next_msg = async {
        match cancel.as_mut() {
            Some((rx, expected)) => {
                let expected = *expected;
                if *rx.borrow() != expected {
                    return Err(PortalError::Cancelled);
                }
                tokio::select! {
                    biased;
                    _ = wait_cancelled(rx, expected) => {
                        tracing::info!("📺 portal read_response bị hủy qua cancel_rx (expected={expected}, actual={})", *rx.borrow());
                        Err(PortalError::Cancelled)
                    }
                    res = tokio::time::timeout(USER_TIMEOUT, stream.next()) => {
                        match res {
                            Ok(Some(msg)) => Ok(msg),
                            Ok(None) => Err(PortalError::Rejected("Portal đóng kênh phản hồi".into())),
                            Err(_) => Err(PortalError::Rejected("Hết thời gian chờ xác nhận chia sẻ màn hình".into())),
                        }
                    }
                }
            }
            None => match tokio::time::timeout(USER_TIMEOUT, stream.next()).await {
                Ok(Some(msg)) => Ok(msg),
                Ok(None) => Err(PortalError::Rejected("Portal đóng kênh phản hồi".into())),
                Err(_) => Err(PortalError::Rejected(
                    "Hết thời gian chờ xác nhận chia sẻ màn hình".into(),
                )),
            },
        }
    }
    .await?;
    let (code, results): (u32, Results) = next_msg
        .body()
        .deserialize()
        .map_err(|e| PortalError::Rejected(format!("Không đọc được phản hồi của portal: {e}")))?;
    match code {
        0 => Ok(results),
        1 => Err(PortalError::Cancelled),
        _ if code2_unsupported => Err(PortalError::Unsupported(
            "Portal từ chối yêu cầu chia sẻ màn hình".into(),
        )),
        _ => Err(PortalError::Rejected(
            "Không cấp quyền hoặc chưa chọn màn hình để chia sẻ.".into(),
        )),
    }
}

async fn wait_cancelled(rx: &mut tokio::sync::watch::Receiver<u64>, expected: u64) {
    while *rx.borrow() == expected {
        if rx.changed().await.is_err() {
            std::future::pending::<()>().await;
        }
    }
}

async fn uncached_proxy(
    conn: &Connection,
    path: String,
    iface: &'static str,
) -> Result<Proxy<'static>, zbus::Error> {
    uncached_service_proxy(conn, PORTAL_DEST, path, iface).await
}

async fn uncached_service_proxy(
    conn: &Connection,
    destination: &'static str,
    path: String,
    iface: &'static str,
) -> Result<Proxy<'static>, zbus::Error> {
    ProxyBuilder::<Proxy<'static>>::new(conn)
        .destination(destination)?
        .path(path)?
        .interface(iface)?
        .cache_properties(CacheProperties::No)
        .build()
        .await
}

/// Không cần phiên RemoteDesktop. Đọc lại qua Properties.Get, không dùng giá trị cache.
pub(super) async fn wake_mutter_display() -> Result<(), String> {
    // Test REST và ScreenManager phải chạy được cả trên máy GNOME mà không bật màn thật.
    #[cfg(test)]
    let connection = Err(zbus::Error::Failure("Không có D-Bus session".into()));
    #[cfg(not(test))]
    let connection = Connection::session().await;
    let conn = connection.map_err(err("Không kết nối được D-Bus phiên người dùng"))?;
    let proxy = uncached_service_proxy(
        &conn,
        DISPLAY_CONFIG,
        DISPLAY_CONFIG_PATH.into(),
        DISPLAY_CONFIG,
    )
    .await
    .map_err(err("Không tạo được proxy Mutter DisplayConfig"))?;
    let mode: i32 = proxy
        .get_property(POWER_SAVE_MODE)
        .await
        .map_err(err("Không đọc được PowerSaveMode"))?;
    if mode == 0 {
        return Ok(());
    }
    proxy
        .set_property(POWER_SAVE_MODE, 0i32)
        .await
        .map_err(err("Không đặt được PowerSaveMode về 0"))?;
    let after: i32 = proxy
        .get_property(POWER_SAVE_MODE)
        .await
        .map_err(err("Không đọc lại được PowerSaveMode"))?;
    if after != 0 {
        return Err(format!("PowerSaveMode vẫn là {after} sau khi yêu cầu bật"));
    }
    Ok(())
}

/// Tạo proxy tới `org.gnome.Mutter.DisplayConfig` trên session bus để lắng nghe `MonitorsChanged` / `PowerSaveMode`.
/// Bật cache property để `receive_property_changed` nhận được tín hiệu `PropertiesChanged` mà không đóng stream ngay.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(super) async fn display_config() -> zbus::Result<Proxy<'static>> {
    let conn = Connection::session().await?;
    zbus::proxy::Builder::<Proxy<'static>>::new(&conn)
        .destination(DISPLAY_CONFIG)?
        .path(DISPLAY_CONFIG_PATH)?
        .interface(DISPLAY_CONFIG)?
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

/// Đọc toàn bộ danh sách màn hình từ `streams` (kiểu `a(ua{sv})`)
fn parse_streams(v: &OwnedValue) -> Result<Vec<PortalStreamInfo>, String> {
    let raw: Vec<(u32, Results)> = v
        .try_clone()
        .map_err(err("streams"))?
        .try_into()
        .map_err(err("streams"))?;
    let streams: Vec<PortalStreamInfo> = raw
        .into_iter()
        .map(|(node_id, props)| {
            let size = stream_size(&props);
            let id = props.get("id").and_then(str_value).unwrap_or_default();
            PortalStreamInfo { node_id, size, id }
        })
        .collect();
    if streams.is_empty() {
        return Err("Không có màn hình nào được chọn".to_string());
    }
    Ok(streams)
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

pub(super) const LOCKED: &str =
    "Máy chủ đang khóa. Hãy mở khóa trên máy chủ để GNOME cho phép tạo phiên chia sẻ mới.";

// GNOME chặn CreateSession khi khóa, kể cả khi restore token hợp lệ.
// Desktop khác không có dịch vụ này vẫn dùng quyết định của portal.
pub(super) async fn screensaver() -> zbus::Result<Proxy<'static>> {
    let conn = Connection::session().await?;
    uncached_service_proxy(
        &conn,
        "org.gnome.ScreenSaver",
        "/org/gnome/ScreenSaver".into(),
        "org.gnome.ScreenSaver",
    )
    .await
}

async fn locked() -> bool {
    let query = async {
        screensaver()
            .await?
            .call::<_, _, bool>("GetActive", &())
            .await
    };
    matches!(
        tokio::time::timeout(Duration::from_secs(2), query).await,
        Ok(Ok(true))
    )
}

/// Chỉ dùng khi tự bật bằng quyền đã lưu. Đăng ký trước khi đọc trạng thái để
/// không bỏ lỡ tín hiệu nếu người dùng vừa mở khóa.
pub(super) async fn wait_for_unlock() -> zbus::Result<()> {
    let proxy = screensaver().await?;
    let mut changes = proxy.receive_signal("ActiveChanged").await?;
    while proxy.call::<_, _, bool>("GetActive", &()).await? {
        if changes.next().await.is_none() {
            return Err(zbus::Error::Failure("Mất kết nối GNOME ScreenSaver".into()));
        }
    }
    Ok(())
}

/// Phiên bản có hỗ trợ hủy tức thì qua `cancel_rx` (gọi `Session.Close` để đóng hộp thoại hệ thống).
/// Nếu `with_control` thì thử kết hợp `RemoteDesktop` + `ScreenCast`; chỉ lùi về `ScreenCast` thuần
/// khi desktop không hỗ trợ `RemoteDesktop` (không mở hộp thoại thứ 2 khi người dùng hủy, từ chối,
/// không chọn màn hình hoặc hết giờ).
pub async fn open_cancellable(
    restore_token: Option<String>,
    with_control: bool,
    allow_view_fallback: bool,
    cancel_rx: Option<tokio::sync::watch::Receiver<u64>>,
    cancel_gen: u64,
) -> Result<OpenedStream, String> {
    if !crate::infra::platform::IS_LINUX {
        return Err("Quay màn hình chỉ hỗ trợ Linux (xdg-desktop-portal và PipeWire)".into());
    }
    if locked().await {
        return Err(LOCKED.into());
    }
    if with_control {
        match open_remote_desktop(restore_token, cancel_rx.clone(), cancel_gen).await {
            Ok(stream) => return Ok(stream),
            Err(PortalError::Cancelled) => return Err("Đã hủy chia sẻ màn hình".into()),
            Err(PortalError::Rejected(reason)) => return Err(reason),
            Err(PortalError::Unsupported(reason)) => {
                if locked().await {
                    return Err(LOCKED.into());
                }
                if !allow_view_fallback {
                    return Err(reason);
                }
                tracing::warn!(
                    "RemoteDesktop portal không khả dụng ({reason}), lùi về ScreenCast chỉ xem"
                );
                let mut fallback = open_screencast_only(None, cancel_rx, cancel_gen).await?;
                fallback.control_error = format!(
                    "Môi trường desktop không hỗ trợ điều khiển từ xa (RemoteDesktop portal): {reason}"
                );
                return Ok(fallback);
            }
        }
    }
    let mut stream = open_screencast_only(restore_token, cancel_rx, cancel_gen).await?;
    stream.control_error =
        "Phiên chia sẻ màn hình hiện tại chưa có quyền điều khiển chuột và bàn phím. Bấm \"Bật quyền điều khiển\" để cấp quyền.".into();
    Ok(stream)
}

/// Mở phiên kết hợp `RemoteDesktop` + `ScreenCast` trên cùng `session_handle`
async fn open_remote_desktop(
    restore_token: Option<String>,
    mut cancel_rx: Option<tokio::sync::watch::Receiver<u64>>,
    cancel_gen: u64,
) -> Result<OpenedStream, PortalError> {
    let conn = Connection::session()
        .await
        .map_err(|e| PortalError::Unsupported(format!("Không kết nối được session D-Bus: {e}")))?;
    let sender = conn
        .unique_name()
        .map(|n| n.to_string())
        .ok_or_else(|| PortalError::Unsupported("Session D-Bus chưa có tên".into()))?;
    let remote = uncached_proxy(&conn, PORTAL_PATH.to_string(), REMOTE_DESKTOP_IFACE)
        .await
        .map_err(|e| {
            PortalError::Unsupported(format!("Không tìm thấy RemoteDesktop portal: {e}"))
        })?;
    let screencast = uncached_proxy(&conn, PORTAL_PATH.to_string(), SCREENCAST_IFACE)
        .await
        .map_err(|e| PortalError::Unsupported(format!("Không tìm thấy ScreenCast portal: {e}")))?;

    // 1. RemoteDesktop.CreateSession
    let create_token = new_token("rdcreate");
    let create = request_proxy(&conn, &sender, &create_token)
        .await
        .map_err(PortalError::Unsupported)?;
    let mut create_stream = create
        .receive_signal("Response")
        .await
        .map_err(|e| PortalError::Unsupported(format!("Không lắng nghe được portal: {e}")))?;
    let mut opts: HashMap<&str, Value> = HashMap::new();
    let session_token = new_token("rdsession");
    opts.insert("handle_token", Value::from(create_token.as_str()));
    opts.insert("session_handle_token", Value::from(session_token.as_str()));
    remote
        .call_method("CreateSession", &(opts))
        .await
        .map_err(|e| {
            PortalError::Unsupported(format!("RemoteDesktop.CreateSession thất bại: {e}"))
        })?;
    let created = read_response(
        &mut create_stream,
        cancel_rx.as_mut().map(|rx| (rx, cancel_gen)),
        true,
    )
    .await?;
    drop(create_stream);
    let session =
        session_path(created.get("session_handle").ok_or_else(|| {
            PortalError::Unsupported("Portal không trả về session_handle".into())
        })?)
        .map_err(PortalError::Unsupported)?;
    let session_ref: ObjectPath<'_> = session.as_ref();

    // 2. RemoteDesktop.SelectDevices (persist_mode + restore_token chỉ đặt ở đây khi kết hợp với ScreenCast)
    let dev_token = new_token("rddev");
    let dev = request_proxy(&conn, &sender, &dev_token)
        .await
        .map_err(PortalError::Unsupported)?;
    let mut dev_stream = dev
        .receive_signal("Response")
        .await
        .map_err(|e| PortalError::Unsupported(format!("Không lắng nghe được portal: {e}")))?;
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
        return Err(PortalError::Unsupported(format!(
            "RemoteDesktop.SelectDevices thất bại: {e}"
        )));
    }
    if let Err(e) = read_response(
        &mut dev_stream,
        cancel_rx.as_mut().map(|rx| (rx, cancel_gen)),
        true,
    )
    .await
    {
        close_raw_session(&conn, &session).await;
        return Err(e);
    }
    drop(dev_stream);

    // 3. ScreenCast.SelectSources trên cùng phiên (không truyền persist_mode/restore_token theo spec)
    let select_token = new_token("rdsrc");
    let select = request_proxy(&conn, &sender, &select_token)
        .await
        .map_err(PortalError::Rejected)?;
    let mut select_stream = select
        .receive_signal("Response")
        .await
        .map_err(|e| PortalError::Rejected(format!("Không lắng nghe được portal: {e}")))?;
    let mut sel: HashMap<&str, Value> = HashMap::new();
    sel.insert("handle_token", Value::from(select_token.as_str()));
    sel.insert("types", Value::from(SOURCE_MONITOR));
    sel.insert("multiple", Value::from(true));
    sel.insert("cursor_mode", Value::from(CURSOR_EMBEDDED));
    if let Err(e) = screencast
        .call_method("SelectSources", &(session_ref.clone(), sel))
        .await
    {
        close_raw_session(&conn, &session).await;
        return Err(PortalError::Rejected(format!(
            "ScreenCast.SelectSources thất bại: {e}"
        )));
    }
    if let Err(e) = read_response(
        &mut select_stream,
        cancel_rx.as_mut().map(|rx| (rx, cancel_gen)),
        false,
    )
    .await
    {
        close_raw_session(&conn, &session).await;
        return Err(e);
    }
    drop(select_stream);

    // 4. RemoteDesktop.Start: hộp thoại xác nhận một lần cho cả màn hình lẫn chuột/bàn phím
    let start_token = new_token("rdstart");
    let start = request_proxy(&conn, &sender, &start_token)
        .await
        .map_err(PortalError::Rejected)?;
    let mut start_stream = start
        .receive_signal("Response")
        .await
        .map_err(|e| PortalError::Rejected(format!("Không lắng nghe được portal: {e}")))?;
    let mut start_opts: HashMap<&str, Value> = HashMap::new();
    start_opts.insert("handle_token", Value::from(start_token.as_str()));
    if let Err(e) = remote
        .call_method("Start", &(session_ref.clone(), "", start_opts))
        .await
    {
        close_raw_session(&conn, &session).await;
        return Err(PortalError::Rejected(format!(
            "RemoteDesktop.Start thất bại: {e}"
        )));
    }
    let started = match read_response(
        &mut start_stream,
        cancel_rx.as_mut().map(|rx| (rx, cancel_gen)),
        false,
    )
    .await
    {
        Ok(res) => res,
        Err(e) => {
            close_raw_session(&conn, &session).await;
            return Err(e);
        }
    };
    drop(start_stream);

    let streams = match started
        .get("streams")
        .ok_or_else(|| NO_SCREEN_SELECTED_MSG.to_string())
        .and_then(parse_streams)
    {
        Ok(list) => list,
        Err(_) => {
            close_raw_session(&conn, &session).await;
            return Err(PortalError::Rejected(NO_SCREEN_SELECTED_MSG.into()));
        }
    };
    let first = &streams[0];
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
            return Err(PortalError::Rejected(format!(
                "OpenPipeWireRemote thất bại: {e}"
            )));
        }
    };
    let fd: zbus::zvariant::OwnedFd = match reply.body().deserialize() {
        Ok(f) => f,
        Err(e) => {
            close_raw_session(&conn, &session).await;
            return Err(PortalError::Rejected(format!(
                "Không nhận được fd PipeWire: {e}"
            )));
        }
    };
    let fd: OwnedFd = fd.into();
    let (cw, ch) = first.size.unwrap_or((1920, 1080));

    let remote_owned = uncached_proxy(&conn, PORTAL_PATH.to_string(), REMOTE_DESKTOP_IFACE)
        .await
        .map_err(|e| PortalError::Rejected(format!("Không tạo được proxy điều khiển: {e}")))?;

    let portal_session = Arc::new(PortalSession {
        conn,
        session,
        remote_proxy: Some(remote_owned),
        active: Mutex::new((first.node_id, (cw as f64, ch as f64))),
        control_enabled,
        held: Mutex::new(HeldInputs::default()),
    });

    Ok(OpenedStream {
        session: portal_session,
        fd,
        streams,
        restore_token: new_restore,
        control_enabled,
        control_error,
    })
}

/// Mở phiên ScreenCast thuần (chỉ xem, không điều khiển)
async fn open_screencast_only(
    restore_token: Option<String>,
    mut cancel_rx: Option<tokio::sync::watch::Receiver<u64>>,
    cancel_gen: u64,
) -> Result<OpenedStream, String> {
    fn map_portal_err(e: PortalError) -> String {
        match e {
            PortalError::Cancelled => "Đã hủy chia sẻ màn hình".to_string(),
            PortalError::Rejected(msg) | PortalError::Unsupported(msg) => msg,
        }
    }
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
    let created = read_response(
        &mut create_stream,
        cancel_rx.as_mut().map(|rx| (rx, cancel_gen)),
        false,
    )
    .await
    .map_err(map_portal_err)?;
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
    sel.insert("multiple", Value::from(true));
    sel.insert("cursor_mode", Value::from(CURSOR_EMBEDDED));
    sel.insert("persist_mode", Value::from(PERSIST_UNTIL_REVOKED));
    if let Some(tok) = restore_token.as_deref().filter(|t| !t.is_empty()) {
        sel.insert("restore_token", Value::from(tok));
    }
    if let Err(e) = portal
        .call_method("SelectSources", &(session_ref.clone(), sel))
        .await
    {
        close_raw_session(&conn, &session).await;
        return Err(format!("SelectSources thất bại: {e}"));
    }
    if let Err(e) = read_response(
        &mut select_stream,
        cancel_rx.as_mut().map(|rx| (rx, cancel_gen)),
        false,
    )
    .await
    {
        close_raw_session(&conn, &session).await;
        return Err(map_portal_err(e));
    }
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
    if let Err(e) = portal
        .call_method("Start", &(session_ref.clone(), "", start_opts))
        .await
    {
        close_raw_session(&conn, &session).await;
        return Err(format!("Start thất bại: {e}"));
    }
    let started = match read_response(
        &mut start_stream,
        cancel_rx.as_mut().map(|rx| (rx, cancel_gen)),
        false,
    )
    .await
    {
        Ok(res) => res,
        Err(e) => {
            close_raw_session(&conn, &session).await;
            return Err(map_portal_err(e));
        }
    };
    drop(start_stream);

    let streams = match started
        .get("streams")
        .ok_or_else(|| NO_SCREEN_SELECTED_MSG.to_string())
        .and_then(parse_streams)
    {
        Ok(list) => list,
        Err(_) => {
            close_raw_session(&conn, &session).await;
            return Err(NO_SCREEN_SELECTED_MSG.to_string());
        }
    };
    let first = &streams[0];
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
    let (cw, ch) = first.size.unwrap_or((1920, 1080));

    Ok(OpenedStream {
        session: Arc::new(PortalSession {
            conn,
            session,
            remote_proxy: None,
            active: Mutex::new((first.node_id, (cw as f64, ch as f64))),
            control_enabled: false,
            held: Mutex::new(HeldInputs::default()),
        }),
        fd,
        streams,
        restore_token: new_restore,
        control_enabled: false,
        control_error: String::new(),
    })
}

impl PortalSession {
    pub fn control_enabled(&self) -> bool {
        self.control_enabled && self.remote_proxy.is_some()
    }

    /// Cập nhật màn hình đang nhận chuột theo toạ độ tuyệt đối
    pub fn set_active_stream(&self, node_id: u32, size: Option<(u32, u32)>) {
        let (cw, ch) = size.unwrap_or((1920, 1080));
        if let Ok(mut guard) = self.active.lock() {
            *guard = (node_id, (cw as f64, ch as f64));
        }
    }

    /// Đặt con trỏ tới `(nx, ny)` trên màn hình
    async fn place(&self, proxy: &Proxy<'static>, nx: f64, ny: f64) -> Result<(), String> {
        let (node_id, coord_size) = self
            .active
            .lock()
            .map(|g| *g)
            .unwrap_or((0, (1920.0, 1080.0)));
        let x = nx.clamp(0.0, 1.0) * coord_size.0;
        let y = ny.clamp(0.0, 1.0) * coord_size.1;
        let opts: HashMap<&str, Value> = HashMap::new();
        proxy
            .call_method(
                "NotifyPointerMotionAbsolute",
                &(self.session.as_ref(), opts, node_id, x, y),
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
            RemoteInputEvent::Move { x, y } => self.place(proxy, x, y).await?,
            RemoteInputEvent::MouseDown { button, x, y } => {
                if let (Some(nx), Some(ny)) = (x, y) {
                    self.place(proxy, nx, ny).await?;
                }
                self.pointer_button(proxy, button_to_evdev(button), true)
                    .await?;
            }
            RemoteInputEvent::MouseUp { button, x, y } => {
                if let (Some(nx), Some(ny)) = (x, y) {
                    self.place(proxy, nx, ny).await?;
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

    /// Đợi tín hiệu `org.freedesktop.portal.Session.Closed` do hệ thống/compositor đóng phiên.
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub async fn wait_closed(&self) -> bool {
        let Ok(proxy) =
            uncached_proxy(&self.conn, self.session.as_str().to_string(), SESSION_IFACE).await
        else {
            return false;
        };
        let Ok(mut signals) = proxy.receive_signal("Closed").await else {
            return false;
        };
        signals.next().await.is_some()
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
    fn parse_streams_reads_multiple_nodes_and_sizes() {
        let mut p1: HashMap<String, Value> = HashMap::new();
        p1.insert("size".into(), Value::from((1920i32, 1080i32)));
        p1.insert("id".into(), Value::from("HDMI-1"));
        let mut p2: HashMap<String, Value> = HashMap::new();
        p2.insert("size".into(), Value::from((2560i32, 1440i32)));
        let e1 = Value::Structure(Structure::from((77u32, p1)));
        let e2 = Value::Structure(Structure::from((88u32, p2)));
        let array = Value::Array(Array::from(vec![e1, e2]));
        let v = OwnedValue::try_from(array).unwrap();
        let streams = parse_streams(&v).unwrap();
        assert_eq!(streams.len(), 2);
        assert_eq!(streams[0].node_id, 77);
        assert_eq!(streams[0].size, Some((1920, 1080)));
        assert_eq!(streams[0].id, "HDMI-1");
        assert_eq!(streams[1].node_id, 88);
        assert_eq!(streams[1].size, Some((2560, 1440)));
    }

    #[test]
    fn only_unsupported_errors_trigger_screencast_fallback() {
        assert!(PortalError::Unsupported("no iface".into()).is_fallback_allowed());
        assert!(!PortalError::Cancelled.is_fallback_allowed());
        assert!(!PortalError::Rejected(NO_SCREEN_SELECTED_MSG.into()).is_fallback_allowed());
    }
}
