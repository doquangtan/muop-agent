//! Quay màn hình và phát khung hình JPEG cho web, desktop và mobile, kèm điều khiển chuột/bàn phím từ xa.
//!
//! - Bật/tắt bằng checkbox trên system tray (xem `infra/tray.rs`) hoặc menu bar trên macOS.
//! - Chụp qua portal `RemoteDesktop` + `ScreenCast` + GStreamer (Linux) hoặc `ffmpeg` + `CoreGraphics` (macOS),
//!   hạ xuống 720p, mã hoá JPEG (`capture.rs`).
//! - Khung mới nhất ở `FrameHub` (`frames.rs`), client lấy bằng HTTP long-poll: `GET /api/screen/frame?after=<seq>`.
//!   Không dùng RTSP: trình duyệt không phát được RTSP.
//!
//! Socket.IO:
//! - `screen:status` (server → tất cả): `{streaming, starting, error, width, height, fps, viewerUrl, controlAvailable, controlError}`
//! - `screen:remote-info` (server → từng socket): `{isRemoteClient}`
//! - `screen:input` (client từ máy khác → server): sự kiện chuột và bàn phím (`input.rs`)
//! - `screen:enable-control` (client từ máy khác → server, có ack): bật quyền điều khiển từ xa

pub mod capture;
pub mod frames;
pub mod input;
pub mod jpeg;
pub mod mac;
pub mod mac_input;
pub mod mac_permissions;
pub mod portal;
pub mod tiles;
pub mod uinput_install;
mod unlock;
pub mod window;

use crate::desktop::{ledger, policy, policy::PointerPolicy};
use futures_util::StreamExt;
use serde::Serialize;
use socketioxide::SocketIo;
use std::collections::HashSet;
use std::os::fd::OwnedFd;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::Duration;
use tokio::io::AsyncReadExt;
use tokio::process::Child;
use tokio::runtime::Handle;
use tokio::sync::{watch, Mutex as AsyncMutex, Notify};
use tokio::task::JoinHandle;

/// Chờ portal/desktop sẵn sàng sau khi tray đăng ký (lúc boot, phiên đồ hoạ có thể chưa xong)
const AUTOSTART_DELAY: Duration = Duration::from_secs(5);
/// Số lần thử tự bật; lỗi do người dùng huỷ hộp thoại thì không thử lại
const AUTOSTART_ATTEMPTS: u32 = 3;
const AUTOSTART_RETRY_EVERY: Duration = Duration::from_secs(15);
/// Chờ ngắn sau tín hiệu `PrepareForSleep(false)` để PipeWire/compositor ổn định và pipeline cũ kịp thoát
const RESUME_SETTLE_DELAY: Duration = Duration::from_secs(2);
/// Thời gian tối đa chờ portal trả lời khi khôi phục âm thầm bằng restore token.
/// Quá ngưỡng này nghĩa là token không hợp lệ và portal đang mở hộp thoại hỏi người dùng → hủy ngay.
const SILENT_RESTORE_TIMEOUT: Duration = Duration::from_secs(4);
/// Giới hạn riêng từng đường để D-Bus không chặn dự phòng hoặc giữ kết quả đã thành công.
const WAKE_PATH_TIMEOUT: Duration = Duration::from_secs(2);

const LOGIN1_DEST: &str = "org.freedesktop.login1";
const LOGIN1_PATH: &str = "/org/freedesktop/login1";
const LOGIN1_MANAGER_IFACE: &str = "org.freedesktop.login1.Manager";

pub const REAPPROVAL_REQUIRED_MSG: &str = "Cần duyệt lại chia sẻ màn hình trên máy chủ";

/// Thông tin một màn hình có sẵn trong phiên stream
#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenInfo {
    /// Chỉ số màn hình (0, 1, ...)
    pub index: usize,
    /// Nhãn hiển thị
    pub name: String,
    pub width: u32,
    pub height: u32,
    pub active: bool,
}

#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ScreenStatus {
    /// Luồng đang chạy
    pub streaming: bool,
    /// Đang mở phiên portal (có thể đang chờ người dùng xác nhận)
    pub starting: bool,
    /// Lỗi của lần bật gần nhất, rỗng nếu không có
    pub error: String,
    /// Chiều rộng khung hình (px)
    pub width: u32,
    /// Chiều cao khung hình (px)
    pub height: u32,
    pub fps: u32,
    /// Địa chỉ trang xem màn hình (web app), rỗng khi chưa bật
    pub viewer_url: String,
    /// Máy chủ sẵn sàng nhận chuột và bàn phím từ xa
    pub control_available: bool,
    /// Lý do nếu chưa điều khiển được (rỗng khi sẵn sàng)
    pub control_error: String,
    /// Chỉ số màn hình đang stream (`0`-based)
    pub active_screen: usize,
    /// Danh sách các màn hình trong phiên hiện tại
    pub screens: Vec<ScreenInfo>,
    /// Nguồn đang quay: `monitor` (cả màn hình) hoặc `window` (một cửa sổ)
    pub source: String,
    /// Cửa sổ đang quay khi `source == "window"`
    pub active_window: Option<window::ActiveWindow>,
    /// Máy chủ đang ở màn hình khóa (Linux: GNOME ScreenSaver/logind, macOS: CGSession)
    pub screen_locked: bool,
}

/// Một khung JPEG đầy đủ lấy từ `TileHub` cho REST / MCP
#[derive(Debug, Clone)]
pub struct CapturedFrame {
    pub seq: u64,
    pub width: u32,
    pub height: u32,
    pub changed: bool,
    pub viewer_url: String,
    pub control_available: bool,
    pub jpeg: Vec<u8>,
}

/// Sự kiện điều khiển kèm thời gian chờ tuỳ chọn sau khi thực thi (ms)
#[derive(Debug, Clone)]
pub struct TimedInputEvent {
    pub event: input::RemoteInputEvent,
    pub delay_ms: u64,
}

/// Giới hạn chờ tối đa giữa hai bước trong một lô input
const MAX_INPUT_STEP_DELAY_MS: u64 = 5_000;

const POINTER_DENIED: &str =
    "Chính sách đang chặn dùng chuột. Hãy dùng các công cụ desk_* để thao tác trực tiếp.";
const INPUT_SESSION_EXPIRED: &str =
    "Phiên điều khiển đã hết hạn, hãy bật lại điều khiển trên máy chủ";

impl input::RemoteInputEvent {
    pub fn is_pointer(&self) -> bool {
        match self {
            Self::Move { .. }
            | Self::MouseDown { .. }
            | Self::MouseUp { .. }
            | Self::Scroll { .. } => true,
            Self::KeyDown { .. } | Self::KeyUp { .. } | Self::Text { .. } | Self::ReleaseAll => {
                false
            }
        }
    }
}

#[derive(Clone)]
enum InputBackend {
    Linux(Arc<portal::PortalSession>),
    Mac(Arc<mac_input::MacInputController>),
    /// Quay riêng một cửa sổ trên Linux (phiên Mutter RemoteDesktop)
    Window(Arc<window::linux::MutterSession>),
    #[cfg(test)]
    Fake(Arc<Result<(), String>>),
}

impl InputBackend {
    fn same_session(&self, other: &Self) -> bool {
        match (self, other) {
            (Self::Linux(a), Self::Linux(b)) => Arc::ptr_eq(a, b),
            (Self::Window(a), Self::Window(b)) => Arc::ptr_eq(a, b),
            #[cfg(test)]
            (Self::Fake(a), Self::Fake(b)) => Arc::ptr_eq(a, b),
            _ => false,
        }
    }
}

type CachedScreenRgb = (u16, u16, Arc<Vec<u8>>);

/// Một phiên đang chạy: tiến trình chụp, task đọc khung và bộ đệm khung từng màn hình để đổi nhanh
/// kể cả khi màn hình đích đang đứng yên (0 FPS trên Wayland).
struct Running {
    generation: u64,
    child: Child,
    reader: JoinHandle<()>,
    monitor: Option<MonitorSession>,
    mac_screens: Vec<mac::MacScreenDevice>,
    active_screen: usize,
    /// Có giá trị khi đang quay riêng một cửa sổ
    window: Option<window::manager::WindowRun>,
}

/// Tài nguyên của phiên đã duyệt. Pipeline gst có thể dừng mà phiên này vẫn còn.
struct MonitorSession<P = Arc<portal::PortalSession>> {
    portal: P,
    portal_fd: OwnedFd,
    portal_streams: Vec<portal::PortalStreamInfo>,
    cached_screens: Vec<Option<CachedScreenRgb>>,
    input: Option<InputBackend>,
    control_error: String,
}

impl<P> MonitorSession<P> {
    /// Đổi giữa hai cửa sổ (kể cả khi đổi cỡ) phải giữ nguyên phiên đang cất.
    fn park(current: &mut Option<Self>, parked: &mut Option<Self>) {
        if let Some(monitor) = current.take() {
            *parked = Some(monitor);
        }
    }
}

impl MonitorSession {
    fn expire_input(&mut self, failed: &InputBackend) {
        if self.input.as_ref().is_some_and(|b| b.same_session(failed)) {
            self.input = None;
            self.control_error = INPUT_SESSION_EXPIRED.into();
        }
    }

    async fn release_input(&self) {
        if self.input.is_some() {
            let _ = self
                .portal
                .send_input(input::RemoteInputEvent::ReleaseAll)
                .await;
        }
    }
}

const STREAM_OFF: &str = "Stream đang tắt, hãy bật stream trước khi chọn màn";
const NEED_RESTART: &str = "Cần bật lại stream";

/// Kết quả thử dựng lại luồng màn hình từ `parked_monitor` sau khi `select_window` thất bại.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(in crate::screen) enum WindowFailRecovery<R> {
    /// Không có phiên màn hình đã cất để dựng lại
    NoParkedSession,
    /// Đã dựng lại được luồng màn hình từ phiên đã duyệt
    Restored { index: usize, run: R },
    /// Dựng lại thất bại nhưng phiên đã duyệt vẫn được giữ nguyên trong `parked_monitor`
    RestoreFailedKeptParked(String),
}

/// Chọn chỉ số màn hình hợp lệ để dựng lại từ `parked_monitor` sau lỗi chọn cửa sổ:
/// ưu tiên màn hình đang quay ngay trước đó, sau đó `preferred_screen`, cuối cùng là màn `0`.
pub(in crate::screen) fn choose_restore_screen(
    prev_screen: Option<usize>,
    preferred_screen: usize,
    stream_count: usize,
) -> Option<usize> {
    if stream_count == 0 {
        return None;
    }
    if let Some(prev) = prev_screen.filter(|&i| i < stream_count) {
        return Some(prev);
    }
    if preferred_screen < stream_count {
        return Some(preferred_screen);
    }
    Some(0)
}

/// Quyết định thuần cho bước khôi phục stream sau khi máy dậy từ suspend/sleep.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum ResumeDecision {
    /// Người dùng không bật stream (`want_stream == false`), bỏ qua
    SkipNotWanted,
    /// Luồng đang chạy hoặc đang bật sẵn (idempotent)
    AlreadyActive,
    /// macOS: khởi chạy lại luồng ffmpeg
    StartMac,
    /// Linux: khôi phục âm thầm bằng restore token đã lưu (không mở hộp thoại)
    RestorePortal { with_control: bool, token: String },
    /// Token thiếu/sai hoặc đã từng bị từ chối — tuyệt đối không mở hộp thoại portal
    NeedReapproval,
}

/// Kết quả khôi phục stream sau wake (dùng cho log và REST `POST /api/screen/resume`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ResumeOutcome {
    SkippedNotWanted,
    AlreadyActive,
    Resumed,
    Failed(String),
}

/// Phân loại lỗi khi gọi portal ở chế độ khôi phục âm thầm (không hiện hộp thoại).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum SilentPortalFailure {
    /// Người dùng hoặc tác vụ khác đã chủ động dừng/khởi tạo mới: không ghi đè trạng thái
    ExternalCancel,
    /// Portal chờ duyệt (timeout) hoặc từ chối token: đặt lỗi cần duyệt lại, không lặp lại
    NeedReapproval,
}

/// Tín hiệu `org.freedesktop.login1.Manager.PrepareForSleep(bool)`:
/// `true` = chuẩn bị ngủ, `false` = vừa dậy sau suspend → kích hoạt khôi phục.
pub(crate) fn should_trigger_resume_on_sleep_signal(going_to_sleep: bool) -> bool {
    !going_to_sleep
}

/// Khóa trong bảng `app_settings` (SQLite) lưu cấu hình bật/tắt quay màn hình sau lần cấp quyền đầu tiên.
/// - Chưa có khóa (`None`): chưa từng cấp quyền (hoặc bản cũ trước khi có khóa)
/// - `"1"`: người dùng đã duyệt và đang muốn bật stream (tự bật lại sau restart / mở khóa / resume)
/// - `"0"`: người dùng đã chủ động tắt stream (luôn giữ tắt sau restart / mở khóa / resume)
const SCREEN_STREAM_ENABLED_KEY: &str = "screen_stream_enabled";

/// Thời gian chờ ngắn sau khi mở khóa màn hình để compositor/Portal ổn định trước khi khôi phục stream âm thầm
const UNLOCK_RESUME_DELAY: Duration = Duration::from_secs(1);

pub(crate) fn parse_stream_enabled_pref(raw: Option<&str>) -> Option<bool> {
    match raw.map(str::trim) {
        Some("1" | "true") => Some(true),
        Some("0" | "false") => Some(false),
        _ => None,
    }
}

/// Quyết định có tự bật stream theo cấu hình DB hay không:
/// - Đã có cấu hình rõ ràng trong DB (`Some(v)`): luôn tuân theo `v` (bật hoặc tắt).
/// - Chưa có trong DB (`None`): chỉ tự bật trên máy Linux đã cấp quyền trước đợt nâng cấp (`has_token`),
///   máy mới chưa cấp quyền lần đầu sẽ không tự bật.
pub(crate) fn decide_autostart_enabled(saved_pref: Option<bool>, has_token: bool) -> bool {
    match saved_pref {
        Some(enabled) => enabled,
        None => has_token,
    }
}

fn load_stream_enabled_pref() -> Option<bool> {
    if cfg!(test) {
        return None;
    }
    parse_stream_enabled_pref(
        crate::infra::store::get_app_setting(SCREEN_STREAM_ENABLED_KEY).as_deref(),
    )
}

fn save_stream_enabled_pref(enabled: bool) {
    if cfg!(test) {
        return;
    }
    let val = if enabled { "1" } else { "0" };
    if !crate::infra::store::set_app_setting(SCREEN_STREAM_ENABLED_KEY, val) {
        tracing::warn!("📺 Không lưu được cấu hình {SCREEN_STREAM_ENABLED_KEY}={val} vào SQLite");
    }
}

fn has_any_restore_token() -> bool {
    if cfg!(test) {
        return false;
    }
    load_remote_restore_token().is_some() || load_restore_token().is_some()
}

/// Khoảng chờ giữa các lần tự tắt-bật lại stream khi luồng đang chạy bị ngắt bất ngờ.
const RECONNECT_BACKOFFS: [Duration; 3] = [
    Duration::from_millis(500),
    Duration::from_secs(2),
    Duration::from_secs(5),
];

/// Chu kỳ kiểm tra sức khỏe định kỳ của luồng quay đang chạy (PipeWire nodes / tiến trình / display).
const HEALTH_CHECK_INTERVAL: Duration = Duration::from_secs(30);

/// Thời gian chờ ổn định sau tín hiệu `MonitorsChanged` / `PowerSaveMode -> 0` trước khi kiểm tra PipeWire node.
#[cfg(target_os = "linux")]
const DISPLAY_CHANGE_SETTLE_DELAY: Duration = Duration::from_millis(1500);

/// Đọc tập `id` các node PipeWire còn sống (không ở trạng thái `"error"`) từ đầu ra JSON của `pw-dump Node`.
pub(crate) fn parse_live_pipewire_node_ids(raw: &str) -> Option<HashSet<u32>> {
    #[derive(serde::Deserialize)]
    struct PwInfo {
        #[serde(default)]
        state: String,
    }
    #[derive(serde::Deserialize)]
    struct PwObject {
        id: u32,
        #[serde(rename = "type", default)]
        kind: String,
        #[serde(default)]
        info: Option<PwInfo>,
    }
    let items: Vec<PwObject> = serde_json::from_str(raw).ok()?;
    let mut live = HashSet::new();
    for item in items {
        if item.kind != "PipeWire:Interface:Node" {
            continue;
        }
        let is_error = item
            .info
            .as_ref()
            .is_some_and(|i| i.state.eq_ignore_ascii_case("error"));
        if !is_error {
            live.insert(item.id);
        }
    }
    Some(live)
}

/// Trả danh sách `node_id` trong phiên Portal đã biến mất hoặc rơi vào trạng thái lỗi trên PipeWire.
pub(crate) fn missing_pipewire_nodes(expected: &[u32], live: &HashSet<u32>) -> Vec<u32> {
    expected
        .iter()
        .copied()
        .filter(|id| !live.contains(id))
        .collect()
}

#[cfg(target_os = "linux")]
async fn query_live_pipewire_nodes() -> Option<HashSet<u32>> {
    let bin = tokio::task::spawn_blocking(|| crate::infra::tools::locate_uncached("pw-dump"))
        .await
        .ok()??;
    let output = tokio::time::timeout(
        Duration::from_secs(3),
        tokio::process::Command::new(&bin)
            .arg("Node")
            .stdin(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .output(),
    )
    .await
    .ok()?
    .ok()?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8(output.stdout).ok()?;
    parse_live_pipewire_node_ids(&text)
}

/// Quyết định có được tự tắt rồi bật lại stream khi luồng bị ngắt/lỗi chuyển màn hay không:
/// chỉ tự nối lại khi máy đã được approve (có restore token trên Linux hoặc quyền Ghi màn hình
/// trên macOS), cấu hình DB đang bật (`want_stream`), màn hình không bị khóa và không bị chặn duyệt lại.
pub(crate) fn decide_auto_reconnect(
    want_stream: bool,
    screen_locked: bool,
    reapproval_required: bool,
    is_macos: bool,
    has_remote_token: bool,
    has_screencast_token: bool,
    mac_granted: bool,
) -> bool {
    if !want_stream || screen_locked || reapproval_required {
        return false;
    }
    if is_macos {
        mac_granted
    } else {
        has_remote_token || has_screencast_token
    }
}

/// Máy trạng thái thuần quyết định hành động khôi phục sau resume mà không chạm D-Bus hay đĩa.
pub(crate) fn decide_resume(
    want_stream: bool,
    is_active: bool,
    is_macos: bool,
    reapproval_required: bool,
    remote_token: Option<&str>,
    screencast_token: Option<&str>,
) -> ResumeDecision {
    if !want_stream {
        return ResumeDecision::SkipNotWanted;
    }
    if is_active {
        return ResumeDecision::AlreadyActive;
    }
    if is_macos {
        return ResumeDecision::StartMac;
    }
    if reapproval_required {
        return ResumeDecision::NeedReapproval;
    }
    if let Some(tok) = remote_token.map(str::trim).filter(|t| !t.is_empty()) {
        return ResumeDecision::RestorePortal {
            with_control: true,
            token: tok.to_string(),
        };
    }
    if let Some(tok) = screencast_token.map(str::trim).filter(|t| !t.is_empty()) {
        return ResumeDecision::RestorePortal {
            with_control: false,
            token: tok.to_string(),
        };
    }
    ResumeDecision::NeedReapproval
}

/// Phân loại kết quả lỗi từ `portal::open_cancellable` trong chế độ khôi phục âm thầm.
pub(crate) fn classify_silent_portal_error(
    timed_out: bool,
    cancelled_externally: bool,
    _err: &str,
) -> SilentPortalFailure {
    if cancelled_externally && !timed_out {
        return SilentPortalFailure::ExternalCancel;
    }
    SilentPortalFailure::NeedReapproval
}

pub struct ScreenManager {
    /// Socket.IO: dùng để phát trạng thái quay màn hình
    io: SocketIo,
    /// Runtime của Tokio, để gọi từ thread của tray (không nằm trong runtime)
    rt: Option<Handle>,
    status: Mutex<ScreenStatus>,
    running: AsyncMutex<Option<Running>>,
    /// Chỉ thay đổi khi đang giữ khóa running, không giữ khóa này qua await.
    parked_monitor: Mutex<Option<MonitorSession>>,
    input: RwLock<Option<InputBackend>>,
    controllers: Mutex<HashSet<String>>,
    preferred_screen: Mutex<usize>,
    /// macOS: các màn hình được cấp trong tray (chỉ số trong danh sách avfoundation). `None` = tất cả.
    mac_granted: Mutex<Option<Vec<usize>>>,
    /// Cờ trong RAM (không lưu đĩa): người dùng đang bật stream, chỉ xóa khi chủ động `stop()`.
    want_stream: AtomicBool,
    /// Đã thất bại khôi phục âm thầm vì thiếu/sai token; chặn mở lại portal cho tới khi người dùng tự bật lại.
    reapproval_required: AtomicBool,
    /// Trạng thái màn hình khóa hiện tại (cập nhật realtime qua D-Bus trên Linux / CGSession trên macOS).
    screen_locked: AtomicBool,
    /// Chống chạy chồng nhiều vòng tự tắt-bật lại stream khi pipeline bị ngắt liên tiếp.
    reconnecting: AtomicBool,
    /// Khóa tuần tự hóa thao tác khôi phục sau wake (idempotent giữa PrepareForSleep và REST).
    resume_lock: AsyncMutex<()>,
    generation: AtomicU64,
    /// Bộ đếm hủy thao tác khởi tạo / hộp thoại portal đang chờ xác nhận (không bị khóa bởi `running`)
    start_gen: AtomicU64,
    cancel_tx: watch::Sender<u64>,
    /// Giữ ít nhất 1 receiver sống suốt vòng đời `ScreenManager`, nếu không `watch::Sender::send` sẽ bỏ qua giá trị mới khi receiver count = 0.
    _cancel_rx: watch::Receiver<u64>,
    state_notify: Arc<Notify>,
    /// Khung JPEG mới nhất (tương thích ngược cho client cũ / web)
    frames: Arc<frames::FrameHub>,
    /// Hub cập nhật ô bẩn 1080p (`/api/screen/tiles`)
    tiles: Arc<tiles::TileHub>,
}

impl ScreenManager {
    pub fn new(io: SocketIo) -> Arc<Self> {
        let (cancel_tx, _cancel_rx) = watch::channel(0u64);
        let initial_want =
            decide_autostart_enabled(load_stream_enabled_pref(), has_any_restore_token());
        Arc::new(Self {
            io,
            rt: Handle::try_current().ok(),
            status: Mutex::new(ScreenStatus {
                width: 1920,
                height: capture::TARGET_HEIGHT,
                fps: capture::MAX_FPS,
                source: "monitor".into(),
                ..Default::default()
            }),
            running: AsyncMutex::new(None),
            parked_monitor: Mutex::new(None),
            input: RwLock::new(None),
            controllers: Mutex::new(HashSet::new()),
            preferred_screen: Mutex::new(0),
            mac_granted: Mutex::new(None),
            want_stream: AtomicBool::new(initial_want),
            reapproval_required: AtomicBool::new(false),
            screen_locked: AtomicBool::new(false),
            reconnecting: AtomicBool::new(false),
            resume_lock: AsyncMutex::new(()),
            generation: AtomicU64::new(0),
            start_gen: AtomicU64::new(0),
            cancel_tx,
            _cancel_rx,
            state_notify: Arc::new(Notify::new()),
            frames: frames::FrameHub::new(),
            tiles: tiles::TileHub::new(),
        })
    }

    #[track_caller]
    fn bump_start_gen(&self) -> u64 {
        let next = self.start_gen.fetch_add(1, Ordering::SeqCst) + 1;
        let caller = std::panic::Location::caller();
        tracing::info!("📺 bump_start_gen -> {next} (caller={caller})");
        let _ = self.cancel_tx.send(next);
        next
    }

    /// Khung hình để client lấy (long-poll / MJPEG cũ), dùng cho `/api/screen/frame` & `/api/screen/stream`
    pub fn frames(&self) -> Arc<frames::FrameHub> {
        self.frames.clone()
    }

    /// Hub cập nhật từng ô bẩn 1080p, dùng cho route `/api/screen/tiles`
    pub fn tiles(&self) -> Arc<tiles::TileHub> {
        self.tiles.clone()
    }

    /// Gọi một lần khi server khởi động: dọn tiến trình quay màn hình còn sót, lắng nghe
    /// `PrepareForSleep` (Linux) hoặc yêu cầu quyền Ghi màn hình (macOS).
    pub fn init(self: &Arc<Self>) {
        if crate::infra::platform::IS_LINUX {
            capture::kill_orphan_captures();
            self.start_linux_sleep_watcher();
        }
        if crate::infra::platform::IS_MACOS {
            self.start_mac_permissions();
            // Tự bật lại quay màn hình trên macOS nếu vừa restart do lỗi luồng HOẶC cấu hình DB đang bật
            let resume_crash = mac::take_resume_request();
            if resume_crash || self.want_stream() {
                if let Some(rt) = self.rt.clone() {
                    let this = self.clone();
                    rt.spawn(async move {
                        tokio::time::sleep(Duration::from_secs(3)).await;
                        if this.is_active() || (!resume_crash && !this.want_stream()) {
                            return;
                        }
                        tracing::info!(
                            "📺 Tự bật quay màn hình macOS theo cấu hình đã lưu (resume_crash={resume_crash})"
                        );
                        this.start_mac(None).await;
                    });
                }
            }
        }
        self.start_lock_watcher();
        self.start_health_watchers();
    }

    /// Khởi động các bộ giám sát sức khỏe luồng quay nền (chỉ chạy một lần):
    /// - Linux: lắng nghe `Mutter.DisplayConfig` (`MonitorsChanged` / `PowerSaveMode -> 0`) + kiểm tra PipeWire node định kỳ.
    /// - macOS: kiểm tra định kỳ tiến trình `ffmpeg` và danh sách màn hình `CGGetActiveDisplayList`.
    fn start_health_watchers(self: &Arc<Self>) {
        if cfg!(test) {
            return;
        }
        static STARTED: AtomicBool = AtomicBool::new(false);
        if STARTED.swap(true, Ordering::SeqCst) {
            return;
        }
        let this = self.clone();
        let spawn = |rt: &Handle| {
            #[cfg(target_os = "linux")]
            rt.spawn(watch_linux_display_changes(this.clone()));
            rt.spawn(watch_stream_health(this));
        };
        if let Some(rt) = self.rt.clone() {
            spawn(&rt);
        } else if let Ok(rt) = Handle::try_current() {
            spawn(&rt);
        }
    }

    /// Theo dõi trạng thái khóa/mở khóa màn hình theo thời gian thực để phát `screen:status`
    /// khi thay đổi (Linux: tín hiệu D-Bus `ScreenSaver.ActiveChanged`; macOS: `CGSession`).
    fn start_lock_watcher(self: &Arc<Self>) {
        static STARTED: AtomicBool = AtomicBool::new(false);
        if STARTED.swap(true, Ordering::SeqCst) {
            return;
        }
        let this = self.clone();
        let spawn = |rt: &Handle| {
            #[cfg(target_os = "linux")]
            rt.spawn(watch_linux_lock_state(this));
            #[cfg(target_os = "macos")]
            rt.spawn(watch_mac_lock_state(this));
            #[cfg(not(any(target_os = "linux", target_os = "macos")))]
            let _ = this;
        };
        if let Some(rt) = self.rt.clone() {
            spawn(&rt);
        } else if let Ok(rt) = Handle::try_current() {
            spawn(&rt);
        }
    }

    /// Linux: chạy task nền lắng nghe `org.freedesktop.login1.Manager.PrepareForSleep` trên system D-Bus.
    fn start_linux_sleep_watcher(self: &Arc<Self>) {
        static STARTED: AtomicBool = AtomicBool::new(false);
        if STARTED.swap(true, Ordering::SeqCst) {
            return;
        }
        let this = self.clone();
        if let Some(rt) = self.rt.clone() {
            rt.spawn(watch_linux_prepare_for_sleep(this));
        } else if let Ok(rt) = Handle::try_current() {
            rt.spawn(watch_linux_prepare_for_sleep(this));
        } else {
            tracing::warn!("📺 Không có runtime Tokio để lắng nghe PrepareForSleep");
        }
    }

    pub fn want_stream(&self) -> bool {
        self.want_stream.load(Ordering::SeqCst)
    }

    pub fn set_want_stream(&self, want: bool) {
        self.want_stream.store(want, Ordering::SeqCst);
        if want {
            self.reapproval_required.store(false, Ordering::SeqCst);
        }
    }

    pub fn status(&self) -> ScreenStatus {
        let mut s = self.status.lock().map(|s| s.clone()).unwrap_or_default();
        s.screen_locked = self.screen_locked.load(Ordering::SeqCst);
        s
    }

    /// Cập nhật cờ `screen_locked`; chỉ phát `screen:status` khi trạng thái thật sự đổi.
    /// Khi chuyển từ khóa sang mở khóa và cấu hình DB đang bật stream, tự khôi phục luồng âm thầm.
    pub(super) fn set_screen_locked(self: &Arc<Self>, locked: bool) {
        let prev = self.screen_locked.swap(locked, Ordering::SeqCst);
        if prev != locked {
            tracing::info!("🔒 Trạng thái khóa màn hình máy chủ đổi: {prev} -> {locked}");
            self.emit_status();
            if prev && !locked {
                self.schedule_resume_after_unlock();
            }
        }
    }

    /// Đọc lại trạng thái khóa từ hệ điều hành (bỏ qua trong unit test để không phụ thuộc desktop thật).
    pub async fn refresh_lock_state(self: &Arc<Self>) {
        if cfg!(test) {
            return;
        }
        if let Some(locked) = unlock::is_screen_locked().await {
            self.set_screen_locked(locked);
        }
    }

    /// Sau khi màn hình mở khóa: nếu cấu hình DB đang muốn bật stream (`want_stream == true`)
    /// và luồng chưa chạy thì thử khôi phục âm thầm sau một nhịp ngắn để compositor ổn định.
    fn schedule_resume_after_unlock(self: &Arc<Self>) {
        if cfg!(test) || !self.want_stream() || self.is_active() {
            return;
        }
        // Xóa cờ từng từ chối token lúc màn hình khóa để thử khôi phục lại một lần sau khi mở khóa.
        self.reapproval_required.store(false, Ordering::SeqCst);
        let this = self.clone();
        let spawn = |rt: &Handle| {
            rt.spawn(async move {
                tokio::time::sleep(UNLOCK_RESUME_DELAY).await;
                if !this.want_stream()
                    || this.is_active()
                    || this.screen_locked.load(Ordering::SeqCst)
                {
                    return;
                }
                tracing::info!("📺 Màn hình vừa mở khóa, tự khôi phục luồng quay theo cấu hình DB");
                let outcome = this.resume_after_wake().await;
                tracing::info!("📺 Kết quả khôi phục luồng quay sau mở khóa: {outcome:?}");
            });
        };
        if let Some(rt) = self.rt.clone() {
            spawn(&rt);
        } else if let Ok(rt) = Handle::try_current() {
            spawn(&rt);
        }
    }

    /// Checkbox của tray: đang bật (kể cả lúc chờ xác nhận)
    pub fn is_active(&self) -> bool {
        let s = self.status();
        s.streaming || s.starting
    }

    fn set_input(&self, backend: Option<InputBackend>) {
        if let Ok(mut guard) = self.input.write() {
            *guard = backend;
        }
    }

    /// macOS: cấp quyền lần lượt khi khởi động (xem `mac_permissions`). Chạy một lần.
    #[cfg(target_os = "macos")]
    fn start_mac_permissions(self: &Arc<Self>) {
        static STARTED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
        if STARTED.swap(true, Ordering::SeqCst) {
            return;
        }
        if let Some(rt) = self.rt.clone() {
            rt.spawn(mac_permissions::run());
        }
    }

    #[cfg(not(target_os = "macos"))]
    fn start_mac_permissions(self: &Arc<Self>) {}

    /// macOS: danh sách các màn hình được cấp (`None` = tất cả)
    pub fn mac_granted_snapshot(&self) -> Option<Vec<usize>> {
        self.mac_granted.lock().ok().and_then(|g| g.clone())
    }

    /// macOS: toàn bộ màn hình quay được (lấy từ đang quay nếu có, không thì hỏi ffmpeg)
    pub async fn mac_displays(self: &Arc<Self>) -> Result<Vec<mac::MacScreenDevice>, String> {
        let running = self
            .running
            .lock()
            .await
            .as_ref()
            .map(|r| r.mac_screens.clone())
            .filter(|l| !l.is_empty());
        if let Some(list) = running {
            return Ok(list);
        }
        let ffmpeg = crate::infra::tools::require("ffmpeg")?;
        mac::list_screens(&ffmpeg).await
    }

    /// macOS: cấp cho chip Flutter và phím tắt các màn hình trong `granted` (ít nhất một màn).
    /// Nếu màn đang quay không còn được cấp thì chuyển sang màn được cấp đầu tiên.
    pub async fn mac_set_granted(
        self: &Arc<Self>,
        mut granted: Vec<usize>,
    ) -> Result<ScreenStatus, String> {
        if !crate::infra::platform::IS_MACOS {
            return Err("Chỉ macOS mới chọn màn hình trong menu bar".into());
        }
        let displays = self.mac_displays().await?;
        granted.sort_unstable();
        granted.dedup();
        if granted.is_empty() {
            return Err("Phải cấp ít nhất một màn hình".into());
        }
        if let Some(bad) = granted.iter().find(|i| **i >= displays.len()) {
            return Err(format!(
                "Chỉ số màn hình {bad} không hợp lệ (hiện có {} màn hình)",
                displays.len()
            ));
        }
        if let Ok(mut g) = self.mac_granted.lock() {
            *g = Some(granted.clone());
        }
        let active = self.running.lock().await.as_ref().map(|r| r.active_screen);
        if let Some(active) = active {
            if !granted.contains(&active) {
                self.select_screen(granted[0]).await?;
                return Ok(self.status());
            }
            let screens = self
                .running
                .lock()
                .await
                .as_ref()
                .map(|r| r.mac_screens.clone())
                .unwrap_or_default();
            let infos = mac_screen_infos(&screens, active, Some(&granted));
            self.update_status(|s| s.screens = infos);
        }
        Ok(self.status())
    }

    /// Mở lại hộp thoại chọn màn hình trên máy chủ. Chỉ gọi từ tray (Linux): đây là nơi duy nhất
    /// người dùng chọn màn hình, app Flutter không còn nút chọn lại.
    pub fn reselect_from_tray(self: &Arc<Self>) {
        tracing::info!("📺 Yêu cầu chọn lại màn hình từ tray");
        self.set_want_stream(true);
        let this = self.clone();
        let Some(rt) = self.rt.clone() else {
            tracing::error!("Không có runtime Tokio để mở chọn màn hình");
            return;
        };
        rt.spawn(async move {
            this.ensure_started_opts(true, true, None).await;
        });
    }

    /// Bật nếu đang tắt, tắt nếu đang bật. Gọi được từ bất kỳ thread nào.
    pub fn toggle(self: &Arc<Self>) {
        let turn_on = !self.is_active();
        tracing::info!("📺 Yêu cầu bật/tắt quay màn hình từ tray (bật: {turn_on})");
        let this = self.clone();
        let Some(rt) = self.rt.clone() else {
            tracing::error!("Không có runtime Tokio để bật quay màn hình");
            return;
        };
        rt.spawn(async move {
            if this.is_active() {
                this.stop().await;
            } else {
                this.start().await;
            }
        });
    }

    fn update_status(&self, f: impl FnOnce(&mut ScreenStatus)) {
        let mut became_streaming = false;
        if let Ok(mut s) = self.status.lock() {
            let was_streaming = s.streaming;
            f(&mut s);
            became_streaming = !was_streaming && s.streaming;
        }
        if became_streaming {
            self.want_stream.store(true, Ordering::SeqCst);
            self.reapproval_required.store(false, Ordering::SeqCst);
            save_stream_enabled_pref(true);
        }
        self.state_notify.notify_waiters();
        self.emit_status();
    }

    fn emit_status(&self) {
        let status = self.status();
        if let Some(ns) = self.io.of("/") {
            let _ = ns.emit("screen:status", &status);
        }
        crate::infra::tray::refresh();
    }

    /// Bật quay màn hình theo nền tảng: macOS dùng ffmpeg (`mac.rs`), Linux dùng portal RemoteDesktop + ScreenCast.
    pub async fn start(self: &Arc<Self>) {
        self.set_want_stream(true);
        self.reset_source_to_monitor();
        if crate::infra::platform::IS_MACOS {
            self.start_mac(None).await;
        } else {
            self.start_portal(true, None).await;
        }
    }

    /// Bỏ trạng thái "quay cửa sổ" còn sót (cửa sổ đã đóng) trước khi quay màn hình
    fn reset_source_to_monitor(&self) {
        if self.status().source != "monitor" {
            self.update_status(|s| {
                s.source = "monitor".into();
                s.active_window = None;
            });
        }
    }

    /// Yêu cầu bật quyền điều khiển từ xa (khi luồng đang chạy nhưng chưa có quyền, hoặc mở lại cài đặt macOS).
    pub async fn enable_control(self: &Arc<Self>) -> ScreenStatus {
        self.enable_control_at(None).await
    }

    async fn enable_control_at(self: &Arc<Self>, index: Option<usize>) -> ScreenStatus {
        self.set_want_stream(true);
        // Quay cửa sổ: quyền điều khiển đi cùng phiên quay, bật lại sẽ làm mất cửa sổ đang chọn
        if self.status().source == "window" {
            return self.status();
        }
        if crate::infra::platform::IS_MACOS {
            let granted = mac_input::accessibility_granted();
            if !granted {
                mac_input::open_accessibility_settings();
            }
            let streaming = self.status().streaming;
            if streaming && granted {
                self.set_input(Some(InputBackend::Mac(Arc::new(
                    mac_input::MacInputController::new(),
                ))));
            }
            self.update_status(|s| {
                s.control_available = s.streaming && granted;
                s.control_error = if granted {
                    String::new()
                } else {
                    mac_input::ACCESSIBILITY_MSG.into()
                };
            });
            return self.status();
        }
        let current = self.status();
        if current.streaming && current.control_available {
            return current;
        }
        if current.starting {
            tracing::info!("📺 enable_control: đang chờ xác nhận chia sẻ màn hình, không hủy hộp thoại hiện tại");
            let _ =
                tokio::time::timeout(Duration::from_secs(3), self.state_notify.notified()).await;
            let after = self.status();
            if after.streaming && after.control_available {
                return after;
            }
            if after.starting || after.streaming {
                return after;
            }
        }
        tracing::info!("📺 Bật quyền điều khiển màn hình qua portal");
        self.start_portal_with_restore_opts(
            true,
            load_remote_restore_token(),
            index,
            false,
            current.streaming,
        )
        .await;
        self.status()
    }

    async fn start_initial(
        self: &Arc<Self>,
        with_control: bool,
        index: Option<usize>,
    ) -> ScreenStatus {
        if crate::infra::platform::IS_MACOS {
            if !self.is_active() {
                self.start_mac(index).await;
            }
            if with_control && !self.status().control_available {
                return self.enable_control_at(index).await;
            }
            return self.status();
        }
        if with_control {
            return self.enable_control_at(index).await;
        }
        if !self.is_active() {
            self.start_portal(false, index).await;
        }
        self.status()
    }

    /// Đảm bảo luồng màn hình đang chạy (không bật lại nếu đã đạt yêu cầu `with_control`).
    pub async fn ensure_started(self: &Arc<Self>, with_control: bool) -> ScreenStatus {
        self.ensure_started_opts(with_control, false, None).await
    }

    /// Bật (hoặc mở lại chọn nguồn mới nếu `reselect == true`, hoặc chọn chỉ số màn hình `screen_index`).
    pub async fn ensure_started_opts(
        self: &Arc<Self>,
        with_control: bool,
        reselect: bool,
        screen_index: Option<usize>,
    ) -> ScreenStatus {
        self.set_want_stream(true);
        if reselect && !crate::infra::platform::IS_MACOS {
            tracing::info!("📺 Yêu cầu mở lại hộp thoại chọn màn hình (reselect=true, with_control={with_control})");
            if self.is_active() || self.has_parked_monitor() {
                self.stop_internal(false).await;
            }
            self.start_portal_with_restore(with_control, None, screen_index)
                .await;
            return self.status();
        }
        let current = self.status();
        let parked_info = if crate::infra::platform::IS_MACOS {
            None
        } else {
            self.parked_monitor_info()
        };
        if let Some(index) = screen_index {
            let from_window = current.source == "window";
            let can_switch = if from_window {
                crate::infra::platform::IS_MACOS || parked_info.is_some()
            } else {
                !with_control || current.control_available
            };
            let can_resume_parked = !current.streaming
                && parked_info.is_some_and(|(_, has_control)| !with_control || has_control);
            if (current.streaming && can_switch) || can_resume_parked {
                return self
                    .select_screen(index)
                    .await
                    .unwrap_or_else(|error| ScreenStatus {
                        error,
                        ..self.status()
                    });
            }
            if from_window || parked_info.is_some() {
                // Chỉ screen_start được mở phiên mới khi không có phiên màn hình để quay lại.
                self.stop_internal(false).await;
            }
        } else if current.streaming && (!with_control || current.control_available) {
            return current;
        } else if !current.streaming {
            if let Some((stream_count, has_control)) = parked_info {
                if !with_control || has_control {
                    if let Some(index) =
                        choose_restore_screen(None, self.requested_screen(None), stream_count)
                    {
                        if let Ok(status) = self.select_screen(index).await {
                            return status;
                        }
                    }
                } else {
                    self.stop_internal(false).await;
                }
            }
        }
        self.start_initial(with_control, screen_index).await
    }

    fn has_parked_monitor(&self) -> bool {
        self.parked_monitor.lock().unwrap().is_some()
    }

    fn parked_monitor_info(&self) -> Option<(usize, bool)> {
        let parked = self.parked_monitor.lock().unwrap();
        parked
            .as_ref()
            .map(|m| (m.portal_streams.len(), m.input.is_some()))
    }

    fn requested_screen(&self, index: Option<usize>) -> usize {
        index.unwrap_or_else(|| self.preferred_screen.lock().map(|g| *g).unwrap_or(0))
    }

    pub(in crate::screen) fn remember_screen(&self, index: usize) {
        if let Ok(mut pref) = self.preferred_screen.lock() {
            *pref = index;
        }
    }

    /// Kiểm tra trước khi lấy phiên ra khỏi chỗ lưu để yêu cầu sai không làm mất phiên.
    fn prepare_linux_switch<P>(
        &self,
        current: &mut Option<MonitorSession<P>>,
        parked: &mut Option<MonitorSession<P>>,
        active: Option<usize>,
        index: usize,
    ) -> Result<Option<OwnedFd>, String> {
        let monitor = current.as_ref().or(parked.as_ref()).ok_or(NEED_RESTART)?;
        if index >= monitor.portal_streams.len() {
            return Err(format!(
                "Chỉ số màn hình {index} không hợp lệ (phiên đã duyệt có {} màn hình)",
                monitor.portal_streams.len()
            ));
        }
        if active == Some(index) {
            self.remember_screen(index);
            return Ok(None);
        }
        let fd = monitor
            .portal_fd
            .try_clone()
            .map_err(|e| format!("Không nhân bản được PipeWire fd: {e}"))?;
        if current.is_none() {
            *current = parked.take();
        }
        self.remember_screen(index);
        Ok(Some(fd))
    }

    /// Thử dựng lại phiên màn hình từ `parked_slot` sau khi chọn cửa sổ lỗi.
    /// Nếu `launch` thất bại thì trả phiên đã duyệt về lại `parked_slot`, KHÔNG đóng portal.
    pub(in crate::screen) async fn try_restore_parked_monitor<P, R, F, Fut>(
        &self,
        parked_slot: &Mutex<Option<MonitorSession<P>>>,
        prev_screen: Option<usize>,
        launch: F,
    ) -> WindowFailRecovery<(MonitorSession<P>, R)>
    where
        F: FnOnce(MonitorSession<P>, usize, OwnedFd) -> Fut,
        Fut: std::future::Future<
            Output = Result<(MonitorSession<P>, R), (MonitorSession<P>, String)>,
        >,
    {
        let prepared = {
            let mut parked = parked_slot.lock().unwrap();
            let stream_count = parked.as_ref().map(|m| m.portal_streams.len()).unwrap_or(0);
            match choose_restore_screen(prev_screen, self.requested_screen(None), stream_count) {
                None => Ok(None),
                Some(index) => {
                    let mut restored = None;
                    match self.prepare_linux_switch(&mut restored, &mut parked, None, index) {
                        Ok(Some(fd)) => Ok(restored.map(|m| (m, index, fd))),
                        Ok(None) => Ok(None),
                        Err(err) => Err(err),
                    }
                }
            }
        };
        let (monitor, index, fd) = match prepared {
            Ok(Some(v)) => v,
            Ok(None) => return WindowFailRecovery::NoParkedSession,
            Err(err) => return WindowFailRecovery::RestoreFailedKeptParked(err),
        };
        match launch(monitor, index, fd).await {
            Ok((monitor, run)) => WindowFailRecovery::Restored {
                index,
                run: (monitor, run),
            },
            Err((monitor, err)) => {
                let mut slot = Some(monitor);
                let mut parked = parked_slot.lock().unwrap();
                MonitorSession::park(&mut slot, &mut parked);
                WindowFailRecovery::RestoreFailedKeptParked(err)
            }
        }
    }

    /// Linux: sau khi `select_window` thất bại, không đóng `parked_monitor`; thử dựng lại luồng màn
    /// hình từ phiên đã duyệt. Trả `true` nếu dựng lại thành công (đã cập nhật `guard` và `status`).
    pub(in crate::screen) async fn restore_parked_monitor_after_window_error(
        self: &Arc<Self>,
        guard: &mut Option<Running>,
        prev_screen: Option<usize>,
        window_error: &str,
    ) -> bool {
        let generation = self.generation.fetch_add(1, Ordering::Relaxed) + 1;
        let err_for_status = window_error.to_string();
        let outcome = self
            .try_restore_parked_monitor(
                &self.parked_monitor,
                prev_screen,
                |mut monitor, idx, fd| {
                    let this = self.clone();
                    let err = err_for_status.clone();
                    async move {
                        match this
                            .launch_linux_monitor(&mut monitor, idx, fd, generation, Some(err))
                            .await
                        {
                            Ok(run) => Ok((monitor, run)),
                            Err(restore_err) => Err((monitor, restore_err)),
                        }
                    }
                },
            )
            .await;
        match outcome {
            WindowFailRecovery::Restored {
                index,
                run: (monitor, (child, reader)),
            } => {
                *guard = Some(Running {
                    generation,
                    child,
                    reader,
                    monitor: Some(monitor),
                    mac_screens: Vec::new(),
                    active_screen: index,
                    window: None,
                });
                tracing::info!(
                    "📺 Chọn cửa sổ lỗi, đã tự dựng lại luồng màn hình #{index} từ phiên đã duyệt"
                );
                true
            }
            WindowFailRecovery::RestoreFailedKeptParked(restore_err) => {
                tracing::warn!(
                    "📺 Chọn cửa sổ lỗi và chưa dựng lại được luồng màn hình ({restore_err}); vẫn giữ phiên đã duyệt"
                );
                false
            }
            WindowFailRecovery::NoParkedSession => false,
        }
    }

    /// Dựng lại luồng màn hình từ `parked_monitor` khi chưa có `Running` (ví dụ người dùng bấm
    /// "Toàn màn hình" sau lần chọn cửa sổ lỗi mà tự khôi phục trước đó cũng thất bại).
    async fn resume_parked_linux_screen(
        self: &Arc<Self>,
        guard: &mut Option<Running>,
        index: usize,
    ) -> Result<ScreenStatus, String> {
        let mut restored_monitor = None;
        let fd = {
            let mut parked = self.parked_monitor.lock().unwrap();
            if parked.is_none() {
                return Err(STREAM_OFF.into());
            }
            match self.prepare_linux_switch(&mut restored_monitor, &mut parked, None, index)? {
                Some(fd) => fd,
                None => return Ok(self.status()),
            }
        };
        let Some(mut monitor) = restored_monitor else {
            return Err(STREAM_OFF.into());
        };
        self.clear_input();
        self.frames.clear();
        self.tiles.clear();
        let new_gen = self.generation.fetch_add(1, Ordering::Relaxed) + 1;
        match self
            .launch_linux_monitor(&mut monitor, index, fd, new_gen, None)
            .await
        {
            Ok((child, reader)) => {
                *guard = Some(Running {
                    generation: new_gen,
                    child,
                    reader,
                    monitor: Some(monitor),
                    mac_screens: Vec::new(),
                    active_screen: index,
                    window: None,
                });
                Ok(self.status())
            }
            Err(error) => {
                monitor.portal.close().await;
                self.update_status(|s| {
                    s.streaming = false;
                    s.starting = false;
                    s.viewer_url.clear();
                    s.control_available = false;
                    s.control_error.clear();
                    s.screens.clear();
                    s.error = error.clone();
                    s.source = "monitor".into();
                    s.active_window = None;
                });
                Err(error)
            }
        }
    }

    /// REST, socket và MCP chỉ được đổi trong phiên đã duyệt, không tự bật stream.
    pub async fn select_screen(self: &Arc<Self>, index: usize) -> Result<ScreenStatus, String> {
        let has_parked = !crate::infra::platform::IS_MACOS && self.has_parked_monitor();
        if !self.status().streaming && !has_parked {
            return Err(STREAM_OFF.into());
        }
        let mut guard = self.running.lock().await;
        if guard.is_none() {
            if crate::infra::platform::IS_MACOS {
                return Err(STREAM_OFF.into());
            }
            let res = self.resume_parked_linux_screen(&mut guard, index).await;
            return match res {
                Ok(status) => Ok(status),
                Err(error) => {
                    drop(guard);
                    if !cfg!(test) && error != STREAM_OFF && self.can_auto_reconnect() {
                        tracing::warn!(
                            "📺 Khôi phục màn hình #{index} từ phiên treo gặp lỗi ({error}); tự tắt bật lại luồng để kết nối lại"
                        );
                        if self.reconnect_approved_stream(Some(index)).await {
                            return Ok(self.status());
                        }
                    }
                    Err(error)
                }
            };
        }
        let r = guard.as_mut().ok_or(STREAM_OFF)?;
        let from_window = r.window.is_some();
        let mac = crate::infra::platform::IS_MACOS;
        let granted = self.mac_granted_snapshot();
        let fd = if mac {
            if !mac::screen_access_granted() {
                return Err(mac::PERMISSION_MSG.into());
            }
            if granted.as_ref().is_some_and(|g| !g.contains(&index)) {
                return Err(format!(
                    "Màn hình {index} chưa được cấp. Hãy chọn màn hình quay trên thanh menu của máy chủ."
                ));
            }
            let total = if from_window {
                let ffmpeg = crate::infra::tools::require("ffmpeg")?;
                mac::list_screens(&ffmpeg).await?.len()
            } else {
                r.mac_screens.len()
            };
            if index >= total {
                return Err(format!(
                    "Chỉ số màn hình {index} không hợp lệ (hiện có {total} màn hình)"
                ));
            }
            if !from_window && r.active_screen == index {
                self.remember_screen(index);
                return Ok(self.status());
            }
            None
        } else {
            let mut parked = self.parked_monitor.lock().unwrap();
            let Some(fd) = self.prepare_linux_switch(
                &mut r.monitor,
                &mut parked,
                (!from_window).then_some(r.active_screen),
                index,
            )?
            else {
                return Ok(self.status());
            };
            Some(fd)
        };
        self.clear_input();
        if !from_window {
            self.cache_monitor_frame(r);
            if let Some(monitor) = &r.monitor {
                monitor.release_input().await;
            }
        }
        r.generation = self.generation.fetch_add(1, Ordering::Relaxed) + 1;
        stop_pipeline(r).await;
        if let Some(window) = r.window.take() {
            window.close().await;
        }
        self.frames.clear();
        self.tiles.clear();

        let result = match fd {
            Some(fd) => self.switch_linux(r, index, fd).await,
            None => self.switch_mac(r, index, granted.as_deref()).await,
        };
        if let Err(error) = result {
            if let Some(monitor) = r.monitor.take() {
                monitor.portal.close().await;
            }
            *guard = None;
            self.update_status(|s| {
                s.streaming = false;
                s.viewer_url.clear();
                s.control_available = false;
                s.control_error.clear();
                s.screens.clear();
                s.error = error.clone();
                s.source = "monitor".into();
                s.active_window = None;
            });
            drop(guard);
            if !cfg!(test) && self.can_auto_reconnect() {
                tracing::warn!(
                    "📺 Chuyển sang màn hình #{index} gặp lỗi ({error}); máy đã được cấp quyền nên tự tắt bật lại luồng để kết nối lại"
                );
                if self.reconnect_approved_stream(Some(index)).await {
                    return Ok(self.status());
                }
            }
            return Err(error);
        }
        Ok(self.status())
    }

    async fn switch_mac(
        self: &Arc<Self>,
        r: &mut Running,
        index: usize,
        granted: Option<&[usize]>,
    ) -> Result<(), String> {
        let new_gen = r.generation;
        let (mut child, stdout, frame_w, frame_h, chosen, screens) =
            mac::start_screen(index, granted).await?;
        if chosen != index {
            let _ = child.start_kill();
            let _ = child.wait().await;
            return Err("Màn hình đã chọn không còn trong danh sách được cấp".into());
        }
        let manager = self.clone();
        let frames = self.frames.clone();
        let tiles = self.tiles.clone();
        let reader = tokio::spawn(async move {
            capture::read_raw_frames(stdout, frame_w, frame_h, tiles, frames).await;
            manager.capture_ended(new_gen).await;
        });
        if let Err(reason) = wait_first_frame(&mut child, &self.frames).await {
            let _ = child.start_kill();
            let _ = child.wait().await;
            reader.abort();
            self.frames.clear();
            self.tiles.clear();
            return Err(reason);
        }
        let control = mac_input::accessibility_granted();
        if control {
            let ctrl = Arc::new(mac_input::MacInputController::new());
            ctrl.set_display_id(screens[chosen].display_id);
            self.set_input(Some(InputBackend::Mac(ctrl)));
        }
        self.remember_screen(chosen);
        let screen_infos = mac_screen_infos(&screens, chosen, granted);
        r.child = child;
        r.reader = reader;
        r.mac_screens = screens;
        r.active_screen = chosen;
        self.update_status(|s| {
            s.source = "monitor".into();
            s.active_window = None;
            s.width = frame_w;
            s.height = frame_h;
            s.active_screen = chosen;
            s.screens = screen_infos;
            s.control_available = control;
            s.control_error = if control {
                String::new()
            } else {
                mac_input::ACCESSIBILITY_MSG.into()
            };
        });
        Ok(())
    }

    fn cache_monitor_frame(&self, r: &mut Running) {
        if let Some(monitor) = r.monitor.as_mut() {
            if let Some(snap) = self.tiles.snapshot_latest() {
                if let Some(slot) = monitor.cached_screens.get_mut(r.active_screen) {
                    *slot = Some(snap);
                }
            }
        }
    }

    async fn launch_linux_monitor(
        self: &Arc<Self>,
        monitor: &mut MonitorSession,
        index: usize,
        cloned_fd: OwnedFd,
        generation: u64,
        preserve_error: Option<String>,
    ) -> Result<(Child, JoinHandle<()>), String> {
        let target = &monitor.portal_streams[index];
        let (out_w, out_h) = match target.size {
            Some((w, h)) => capture::output_size(w, h),
            None => capture::output_size(0, 0),
        };
        let mut tiles_rx = self.tiles.subscribe();
        let source =
            capture::pipewire_source(std::os::fd::AsRawFd::as_raw_fd(&cloned_fd), target.node_id);
        let args = capture::pipeline_args(&source, out_w, out_h);
        let (mut child, stdout) = capture::spawn(args, Some(cloned_fd))?;
        let manager = self.clone();
        let frames = self.frames.clone();
        let tiles = self.tiles.clone();
        let reader = tokio::spawn(async move {
            capture::read_raw_frames(stdout, out_w, out_h, tiles, frames).await;
            manager.capture_ended(generation).await;
        });

        // Đợi tối đa 350ms xem màn hình mới có gửi khung trực tiếp không; nếu màn hình đứng yên (0 FPS trên Wayland),
        // phát ngay snapshot đã đệm sẵn vào TileHub để UI/client thấy ngay lập tức thay vì màn đen.
        let _ = tokio::time::timeout(Duration::from_millis(350), tiles_rx.changed()).await;
        if let Ok(Some(_)) = child.try_wait() {
            reader.abort();
            self.frames.clear();
            self.tiles.clear();
            return Err("Pipeline quay màn hình mới dừng ngay sau khi chuyển".into());
        }
        if self.tiles.snapshot_latest().is_none() {
            if let Some((cw, ch, rgb)) = monitor
                .cached_screens
                .get(index)
                .and_then(|c| c.as_ref())
                .cloned()
            {
                let epoch = self.tiles.current_epoch();
                let tiles_hub = self.tiles.clone();
                let frames_hub = self.frames.clone();
                let _ = tokio::task::spawn_blocking(move || {
                    if let Some(_seq) = tiles_hub.publish_rgb_snapshot(epoch, cw, ch, rgb) {
                        if frames_hub.has_subscribers() {
                            if let Some((_, jpeg)) = tiles_hub.latest_full_jpeg() {
                                frames_hub.publish((*jpeg).clone());
                            }
                        }
                    }
                })
                .await;
            }
        } else if let Some(snap) = self.tiles.snapshot_latest() {
            if let Some(slot) = monitor.cached_screens.get_mut(index) {
                *slot = Some(snap);
            }
        }
        monitor
            .portal
            .set_active_stream(target.node_id, target.size);
        self.set_input(monitor.input.clone());
        let screen_infos = portal_screen_infos(&monitor.portal_streams, index);
        let url = viewer_url();
        self.update_status(|s| {
            s.starting = false;
            s.streaming = true;
            s.source = "monitor".into();
            s.active_window = None;
            s.viewer_url = url.clone();
            s.fps = capture::MAX_FPS;
            s.control_available = monitor.input.is_some();
            s.control_error = monitor.control_error.clone();
            s.width = out_w;
            s.height = out_h;
            s.active_screen = index;
            s.screens = screen_infos;
            if let Some(err) = preserve_error {
                s.error = err;
            } else {
                s.error.clear();
            }
        });
        tracing::info!("📺 Đã chuyển sang màn hình #{index} ({out_w}x{out_h})");
        Ok((child, reader))
    }

    async fn switch_linux(
        self: &Arc<Self>,
        r: &mut Running,
        index: usize,
        cloned_fd: OwnedFd,
    ) -> Result<(), String> {
        let new_gen = r.generation;
        let monitor = r.monitor.as_mut().ok_or(NEED_RESTART)?;
        let (child, reader) = self
            .launch_linux_monitor(monitor, index, cloned_fd, new_gen, None)
            .await?;
        r.child = child;
        r.reader = reader;
        r.active_screen = index;
        Ok(())
    }

    /// Đảm bảo kênh điều khiển chuột/bàn phím trên máy hiện tại đã sẵn sàng (dùng cho MCP cục bộ,
    /// không bị chặn loopback như app).
    pub async fn ensure_control_ready(self: &Arc<Self>) -> Result<ScreenStatus, String> {
        if self.input.read().ok().and_then(|g| g.clone()).is_some() {
            return Ok(self.status());
        }
        if self.status().starting {
            let _ =
                tokio::time::timeout(Duration::from_secs(3), self.state_notify.notified()).await;
            if self.input.read().ok().and_then(|g| g.clone()).is_some() {
                return Ok(self.status());
            }
            let st = self.status();
            if st.starting {
                return Err(
                    "Máy chủ đang chờ người dùng chọn màn hình trong hộp thoại chia sẻ (hoặc bấm Hủy chờ).".into(),
                );
            }
        }
        // Gửi lại input sau khi hết phiên không được bật hộp thoại trên màn khóa.
        if self.status().control_error == INPUT_SESSION_EXPIRED {
            return Err(INPUT_SESSION_EXPIRED.into());
        }
        let status = self.ensure_started(true).await;
        if self.input.read().ok().and_then(|g| g.clone()).is_some() {
            return Ok(status);
        }
        // macOS: nếu đã cấp Accessibility nhưng quay màn hình chưa chạy được vẫn cho phép điều khiển HID
        if crate::infra::platform::IS_MACOS && mac_input::accessibility_granted() {
            self.set_input(Some(InputBackend::Mac(Arc::new(
                mac_input::MacInputController::new(),
            ))));
            self.update_status(|s| {
                s.control_available = true;
                s.control_error.clear();
            });
            return Ok(self.status());
        }
        let msg = if !status.control_error.is_empty() {
            status.control_error
        } else if !status.error.is_empty() {
            status.error
        } else {
            "Chưa bật được quyền điều khiển trên máy hiện tại".to_string()
        };
        Err(msg)
    }

    /// Chụp / lấy khung JPEG hiện tại từ luồng màn hình; tự bật stream nếu `auto_start == true`.
    pub async fn capture_jpeg(
        self: &Arc<Self>,
        auto_start: bool,
        wait_newer: bool,
        wait_ms: u64,
    ) -> Result<CapturedFrame, String> {
        if auto_start && !self.is_active() {
            self.ensure_started(true).await;
        }
        let tiles = self.tiles();
        let mut rx = tiles.subscribe();
        let before_seq = *rx.borrow();
        let timeout = Duration::from_millis(wait_ms.clamp(100, 10_000));
        if wait_newer || before_seq == 0 {
            let _ = tokio::time::timeout(timeout, rx.wait_for(|&seq| seq > before_seq)).await;
        }
        let tiles_for_jpeg = tiles.clone();
        let jpeg_res = tokio::task::spawn_blocking(move || tiles_for_jpeg.latest_full_jpeg())
            .await
            .map_err(|e| format!("Lỗi tác vụ nén khung hình: {e}"))?;
        let status = self.status();
        let Some((seq, jpeg)) = jpeg_res else {
            let msg = if !status.error.is_empty() {
                status.error
            } else if !status.streaming {
                "Luồng màn hình chưa bật (gọi screen_start hoặc đặt autoStart=true)".to_string()
            } else {
                "Chưa nhận được khung hình nào từ luồng màn hình".to_string()
            };
            return Err(msg);
        };
        Ok(CapturedFrame {
            seq,
            width: status.width,
            height: status.height,
            changed: seq > before_seq,
            viewer_url: status.viewer_url,
            control_available: status.control_available,
            jpeg: (*jpeg).clone(),
        })
    }

    /// Áp dụng chính sách dùng chuột từ REST và chỉ ghi sổ khi yêu cầu được phép thực thi.
    pub async fn authorize_mcp_input(
        &self,
        has_pointer: bool,
        reason: &str,
        event_count: usize,
    ) -> Result<(), String> {
        if !has_pointer {
            return Ok(());
        }

        self.authorize_pointer_access("mcp", reason, event_count)
            .await
            .map(|_| ())
    }

    /// Áp dụng chính sách dùng chuột (`allow` / `deny`, không mở hộp thoại hỏi).
    pub async fn authorize_pointer_access(
        &self,
        source: &str,
        reason: &str,
        _event_count: usize,
    ) -> Result<PointerPolicy, String> {
        let policy = policy::current().await?;
        match policy {
            PointerPolicy::Allow => {
                ledger::record_pointer(reason, source);
                Ok(policy)
            }
            PointerPolicy::Deny => Err(POINTER_DENIED.into()),
        }
    }

    /// Kiểm tra nhanh chính sách dùng chuột cho sự kiện `screen:input` (không mở hộp thoại).
    pub async fn check_pointer_allowed_now(&self) -> Result<(), (PointerPolicy, String)> {
        let policy = policy::current()
            .await
            .map_err(|e| (PointerPolicy::Deny, e))?;
        self.check_pointer_policy(policy)
            .map_err(|msg| (policy, msg.into()))
    }

    fn check_pointer_policy(&self, policy: PointerPolicy) -> Result<(), &'static str> {
        match policy {
            PointerPolicy::Allow => Ok(()),
            PointerPolicy::Deny => Err(POINTER_DENIED),
        }
    }

    /// Thực thi tuần tự một lô sự kiện điều khiển trên máy hiện tại; nếu lỗi giữa chừng thì tự nhả phím/chuột.
    pub async fn execute_input_batch(
        self: &Arc<Self>,
        controller_id: &str,
        auto_enable_control: bool,
        events: Vec<TimedInputEvent>,
        ax_only: bool,
    ) -> Result<ScreenStatus, String> {
        if auto_enable_control {
            self.ensure_control_ready().await?;
        }
        if ax_only {
            return self.ax_only_click(&events).await;
        }
        #[cfg(target_os = "macos")]
        if let Some((nx, ny)) = Self::mac_single_click(&events) {
            let backend = self.input.read().ok().and_then(|g| g.clone());
            if let Some(InputBackend::Mac(ctrl)) = backend {
                let (x, y) = ctrl.global_point(nx, ny);
                // Nút AX bấm được không cần đưa con trỏ thật tới đó; lỗi thì rơi về chuột HID.
                if crate::desktop::accessibility::press_at(x, y)
                    .await
                    .unwrap_or(false)
                {
                    return Ok(self.status());
                }
            }
        }
        for step in events {
            if let Err(e) = self.send_input(controller_id, step.event).await {
                // Phiên hết hạn đã bị gỡ. Không gửi ReleaseAll sang phiên mới.
                if e != INPUT_SESSION_EXPIRED {
                    let _ = self
                        .send_input(controller_id, input::RemoteInputEvent::ReleaseAll)
                        .await;
                }
                return Err(e);
            }
            if step.delay_ms > 0 {
                tokio::time::sleep(Duration::from_millis(
                    step.delay_ms.min(MAX_INPUT_STEP_DELAY_MS),
                ))
                .await;
            }
        }
        Ok(self.status())
    }

    /// Nhận diện đúng một lần click chuột trái (move, mouse_down, mouse_up cùng toạ độ).
    /// Trả toạ độ chuẩn hoá của lần click; drag, click đôi và nút khác không khớp.
    #[cfg_attr(not(target_os = "macos"), allow(dead_code))]
    fn mac_single_click(events: &[TimedInputEvent]) -> Option<(f64, f64)> {
        use input::{MouseButton, RemoteInputEvent as E};
        let [a, b, c] = events else { return None };
        let (
            E::Move { x: mx, y: my },
            E::MouseDown {
                button: MouseButton::Left,
                x: Some(dx),
                y: Some(dy),
            },
            E::MouseUp {
                button: MouseButton::Left,
                x: Some(ux),
                y: Some(uy),
            },
        ) = (&a.event, &b.event, &c.event)
        else {
            return None;
        };
        let same = |p: f64, q: f64| (p - q).abs() < 1e-9;
        (same(*mx, *dx) && same(*mx, *ux) && same(*my, *dy) && same(*my, *uy)).then_some((*mx, *my))
    }

    /// Click chỉ qua trợ năng (AXPress tại điểm click), không đưa con trỏ thật tới đó.
    /// Không có nút bấm được tại điểm đó thì trả lỗi, không rơi về chuột.
    async fn ax_only_click(
        self: &Arc<Self>,
        events: &[TimedInputEvent],
    ) -> Result<ScreenStatus, String> {
        #[cfg(target_os = "macos")]
        {
            let Some((nx, ny)) = Self::mac_single_click(events) else {
                return Err(
                    "axOnly chỉ áp dụng cho một lần click trái (không kéo, không click đôi)."
                        .into(),
                );
            };
            let backend = self.input.read().ok().and_then(|g| g.clone());
            let Some(InputBackend::Mac(ctrl)) = backend else {
                return Err("Điều khiển từ xa chưa sẵn sàng trên máy chủ".into());
            };
            let (x, y) = ctrl.global_point(nx, ny);
            return match crate::desktop::accessibility::press_at(x, y).await {
                Ok(true) => Ok(self.status()),
                Ok(false) => Err(
                    "Không có nút bấm được qua trợ năng tại điểm này. Không đưa con trỏ tới để tránh chiếm chuột."
                        .into(),
                ),
                Err(error) => Err(error),
            };
        }
        #[cfg(not(target_os = "macos"))]
        {
            let _ = events;
            Err("axOnly chỉ dùng được trên macOS.".into())
        }
    }

    /// Dùng chung với socket Flutter. Chính sách MCP chỉ áp dụng một lần trước lô REST.
    pub async fn send_input(
        &self,
        socket_id: &str,
        event: input::RemoteInputEvent,
    ) -> Result<(), String> {
        let backend = {
            let current = self.input.read().ok();
            let Some(backend) = current.as_deref().and_then(Option::as_ref) else {
                return Err("Điều khiển từ xa chưa sẵn sàng trên máy chủ".into());
            };
            if let Ok(mut set) = self.controllers.lock() {
                if matches!(event, input::RemoteInputEvent::ReleaseAll) {
                    set.remove(socket_id);
                } else {
                    set.insert(socket_id.to_string());
                }
            }
            backend.clone()
        };
        self.dispatch_input(&backend, event).await
    }

    async fn dispatch_input(
        &self,
        backend: &InputBackend,
        event: input::RemoteInputEvent,
    ) -> Result<(), String> {
        let pointer = event.is_pointer();
        let result = match backend {
            InputBackend::Linux(portal) => portal.send_input(event).await,
            InputBackend::Mac(mac_ctrl) => return mac_ctrl.send_input(event),
            InputBackend::Window(session) => session.send_input(event).await,
            #[cfg(test)]
            InputBackend::Fake(result) => result.as_ref().clone(),
        };
        let Err(error) = result else { return Ok(()) };
        if input::is_dead_input_session(&error) {
            self.expire_input_session(backend).await;
            return Err(INPUT_SESSION_EXPIRED.into());
        }
        // Không chuyển chi tiết lỗi D-Bus có thể chứa mã phím vào ack hoặc log socket.
        if !pointer && (error.starts_with("NotifyKeyboard") || error.starts_with("Mutter input")) {
            return Err("Không gửi được sự kiện bàn phím qua D-Bus".into());
        }
        Err(error)
    }

    async fn expire_input_session(&self, failed: &InputBackend) {
        // Đồng bộ với chuyển màn để không phục hồi backend chết từ phiên đã cất,
        // cũng không gỡ nhầm phiên mới khi lỗi D-Bus của phiên cũ đến muộn.
        let mut running = self.running.lock().await;
        if let Some(monitor) = running.as_mut().and_then(|r| r.monitor.as_mut()) {
            monitor.expire_input(failed);
        }
        if let Ok(mut parked) = self.parked_monitor.lock() {
            if let Some(monitor) = parked.as_mut() {
                monitor.expire_input(failed);
            }
        }
        let current = self.input.read().ok().and_then(|g| g.clone());
        if current.is_some_and(|b| b.same_session(failed)) {
            self.clear_input();
            self.update_status(|s| {
                s.control_available = false;
                s.control_error = INPUT_SESSION_EXPIRED.into();
            });
        }
    }

    /// Đánh thức màn hình khi máy còn thức nhưng màn hình đang tắt (mức A).
    /// - Linux: bật qua Mutter trước, sau đó thử dịch chuột 1 px qua kênh đang có.
    /// - macOS: chạy `caffeinate -u -t 5` (dò đường dẫn bằng `infra::tools`).
    pub async fn wake_display(&self) -> Result<(), String> {
        if crate::infra::platform::IS_MACOS {
            return wake_display_mac().await;
        }
        if crate::infra::platform::IS_LINUX {
            let power = tokio::time::timeout(WAKE_PATH_TIMEOUT, portal::wake_mutter_display())
                .await
                .unwrap_or_else(|_| Err("Hết thời gian chờ D-Bus".into()));
            let nudge = tokio::time::timeout(WAKE_PATH_TIMEOUT, self.nudge_display())
                .await
                .unwrap_or_else(|_| Err("Hết thời gian chờ kênh điều khiển".into()));
            return decide_wake_display_outcome(power, nudge);
        }
        Err("Hệ điều hành này chưa hỗ trợ đánh thức màn hình".into())
    }

    async fn nudge_display(&self) -> Result<(), String> {
        let backend = self.input.read().ok().and_then(|g| g.clone());
        let st = self.status();
        let Some(backend) = backend else {
            return Err(if st.control_error.is_empty() {
                "Chưa có kênh điều khiển chuột/bàn phím. Hãy bật stream kèm quyền điều khiển trước."
                    .into()
            } else {
                st.control_error
            });
        };
        let [nudge, back] = input::wake_display_nudge_events(st.width, st.height);
        self.dispatch_input(&backend, nudge).await?;
        tokio::time::sleep(Duration::from_millis(25)).await;
        self.dispatch_input(&backend, back).await
    }

    fn can_auto_reconnect(&self) -> bool {
        let mac_granted = if crate::infra::platform::IS_MACOS {
            mac::screen_access_granted()
        } else {
            false
        };
        decide_auto_reconnect(
            self.want_stream(),
            self.screen_locked.load(Ordering::SeqCst),
            self.reapproval_required.load(Ordering::SeqCst),
            crate::infra::platform::IS_MACOS,
            load_remote_restore_token().is_some(),
            load_restore_token().is_some(),
            mac_granted,
        )
    }

    /// Tự tắt sạch phiên cũ (giữ nguyên cấu hình DB `want_stream`) rồi bật lại âm thầm bằng
    /// quyền/restore token đã được cấp trước đó. Trả `true` khi luồng quay đã lên lại.
    async fn reconnect_approved_stream(self: &Arc<Self>, preferred_index: Option<usize>) -> bool {
        let _lock = self.resume_lock.lock().await;
        if !self.can_auto_reconnect() {
            return false;
        }
        if let Some(idx) = preferred_index {
            self.remember_screen(idx);
        }
        // Bước 1: tắt sạch nội bộ (không xóa want_stream / không ghi "0" vào DB)
        self.stop_internal(false).await;
        if !self.can_auto_reconnect() {
            return false;
        }
        // Bước 2: bật lại âm thầm theo nền tảng
        self.reset_source_to_monitor();
        if crate::infra::platform::IS_MACOS {
            self.start_mac(preferred_index).await;
        } else {
            let (with_control, token) = if let Some(tok) = load_remote_restore_token() {
                (true, tok)
            } else if let Some(tok) = load_restore_token() {
                (false, tok)
            } else {
                return false;
            };
            self.start_portal_with_restore_opts(
                with_control,
                Some(token),
                preferred_index,
                true,
                false,
            )
            .await;
        }
        let ok = self.status().streaming;
        if ok {
            tracing::info!("📺 Đã tự tắt bật lại và kết nối lại luồng quay màn hình thành công");
        }
        ok
    }

    /// Khi luồng quay đang chạy bị ngắt bất ngờ trên máy đã được cấp quyền: tự thử tắt-bật lại
    /// tối đa 3 lần với khoảng nghỉ tăng dần, dừng ngay nếu người dùng tắt hoặc màn hình khóa.
    fn schedule_reconnect_on_drop(self: &Arc<Self>) {
        if cfg!(test) || !self.can_auto_reconnect() {
            return;
        }
        if self.reconnecting.swap(true, Ordering::SeqCst) {
            return;
        }
        let this = self.clone();
        let spawn = |rt: &Handle| {
            rt.spawn(async move {
                struct ResetFlag(Arc<ScreenManager>);
                impl Drop for ResetFlag {
                    fn drop(&mut self) {
                        self.0.reconnecting.store(false, Ordering::SeqCst);
                    }
                }
                let _reset = ResetFlag(this.clone());
                for (idx, delay) in RECONNECT_BACKOFFS.iter().enumerate() {
                    tokio::time::sleep(*delay).await;
                    if this.is_active() || !this.can_auto_reconnect() {
                        return;
                    }
                    let attempt = idx + 1;
                    let total = RECONNECT_BACKOFFS.len();
                    tracing::info!(
                        "📺 Luồng quay màn hình bị ngắt bất ngờ, tự tắt bật lại để kết nối lại (lần {attempt}/{total})"
                    );
                    if this.reconnect_approved_stream(None).await {
                        return;
                    }
                }
                tracing::warn!(
                    "📺 Tự kết nối lại luồng quay màn hình không thành công sau {} lần thử",
                    RECONNECT_BACKOFFS.len()
                );
            });
        };
        if let Some(rt) = self.rt.clone() {
            spawn(&rt);
        } else if let Ok(rt) = Handle::try_current() {
            spawn(&rt);
        } else {
            self.reconnecting.store(false, Ordering::SeqCst);
        }
    }

    /// Xử lý tín hiệu `org.freedesktop.portal.Session.Closed` từ xdg-desktop-portal:
    /// chỉ tự reconnect nếu phiên vừa bị đóng vẫn là phiên đang chạy (hoặc đang treo) của server.
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    async fn on_portal_session_closed(
        self: &Arc<Self>,
        closed_portal: &Arc<portal::PortalSession>,
    ) {
        let still_current = {
            let guard = self.running.lock().await;
            let in_running = guard
                .as_ref()
                .and_then(|r| r.monitor.as_ref())
                .is_some_and(|m| Arc::ptr_eq(&m.portal, closed_portal));
            let in_parked = self
                .parked_monitor
                .lock()
                .ok()
                .and_then(|p| p.as_ref().map(|m| Arc::ptr_eq(&m.portal, closed_portal)))
                .unwrap_or(false);
            in_running || in_parked
        };
        if !still_current {
            return;
        }
        tracing::warn!(
            "📺 Phiên Portal bị hệ thống đóng (Session.Closed), kiểm tra tự tắt bật lại luồng"
        );
        self.schedule_reconnect_on_drop();
    }

    /// Kiểm tra chủ động sức khỏe luồng quay toàn màn hình đang chạy (không chờ đổi màn hình):
    /// - Phát hiện tiến trình `gst-launch`/`ffmpeg` đã thoát
    /// - Linux: phát hiện `node_id` PipeWire của bất kỳ màn hình nào (kể cả màn phụ) bị mất/lỗi
    ///   hoặc phiên điều khiển đã hết hạn (`INPUT_SESSION_EXPIRED`)
    /// - macOS: phát hiện màn hình đang quay không còn trong `CGGetActiveDisplayList`
    async fn verify_monitor_health(self: &Arc<Self>, reason: &str) {
        if cfg!(test) || !self.can_auto_reconnect() || self.reconnecting.load(Ordering::SeqCst) {
            return;
        }
        let status = self.status();
        if !status.streaming || status.source != "monitor" {
            return;
        }

        let (child_dead, expected_nodes, mac_display_id) = {
            let mut guard = self.running.lock().await;
            let Some(r) = guard.as_mut() else {
                return;
            };
            if r.window.is_some() {
                return;
            }
            let dead = !matches!(r.child.try_wait(), Ok(None));
            let nodes: Vec<u32> = r
                .monitor
                .as_ref()
                .map(|m| m.portal_streams.iter().map(|s| s.node_id).collect())
                .unwrap_or_default();
            let mac_id = r.mac_screens.get(r.active_screen).map(|s| s.display_id);
            (dead, nodes, mac_id)
        };

        if child_dead {
            tracing::warn!(
                "📺 Phát hiện tiến trình quay màn hình đã dừng khi {reason}, tự tắt bật lại luồng"
            );
            let _ = self.reconnect_approved_stream(None).await;
            return;
        }

        #[cfg(target_os = "linux")]
        {
            let _ = mac_display_id;
            if !status.control_available && status.control_error == INPUT_SESSION_EXPIRED {
                tracing::warn!(
                    "📺 Phiên điều khiển Portal đã hết hạn khi {reason}, tự tắt bật lại luồng để khôi phục"
                );
                let _ = self.reconnect_approved_stream(None).await;
                return;
            }
            if !expected_nodes.is_empty() {
                if let Some(live) = query_live_pipewire_nodes().await {
                    let missing = missing_pipewire_nodes(&expected_nodes, &live);
                    if !missing.is_empty() {
                        tracing::warn!(
                            "📺 Phát hiện PipeWire node màn hình bị mất ({missing:?}) khi {reason}, tự tắt bật lại luồng để kết nối lại"
                        );
                        let _ = self.reconnect_approved_stream(None).await;
                    }
                }
            }
        }

        #[cfg(target_os = "macos")]
        {
            let _ = expected_nodes;
            if let Some(did) = mac_display_id {
                if let Ok(displays) = tokio::task::spawn_blocking(mac::active_display_infos).await {
                    if !displays.is_empty() && !displays.iter().any(|(id, _, _)| *id == did) {
                        tracing::warn!(
                            "📺 Màn hình macOS #{did} không còn hoạt động khi {reason}, tự tắt bật lại luồng"
                        );
                        let _ = self.reconnect_approved_stream(None).await;
                    }
                }
            }
        }

        #[cfg(not(any(target_os = "linux", target_os = "macos")))]
        {
            let _ = (expected_nodes, mac_display_id);
        }
    }

    /// Khôi phục luồng quay sau khi máy dậy từ suspend/sleep (idempotent).
    /// Không làm gì khi `want_stream == false` hoặc luồng đang chạy.
    /// Trên Linux chỉ dùng restore token đã lưu; nếu thiếu/sai token hoặc portal cần hỏi quyền thì hủy
    /// và đặt `status.error = REAPPROVAL_REQUIRED_MSG`, không lặp vô hạn.
    pub async fn resume_after_wake(self: &Arc<Self>) -> ResumeOutcome {
        self.resume_with_tokens(load_remote_restore_token(), load_restore_token())
            .await
    }

    async fn resume_with_tokens(
        self: &Arc<Self>,
        remote_tok: Option<String>,
        sc_tok: Option<String>,
    ) -> ResumeOutcome {
        let _lock = self.resume_lock.lock().await;
        let decision = decide_resume(
            self.want_stream(),
            self.is_active(),
            crate::infra::platform::IS_MACOS,
            self.reapproval_required.load(Ordering::SeqCst),
            remote_tok.as_deref(),
            sc_tok.as_deref(),
        );
        match decision {
            ResumeDecision::SkipNotWanted => ResumeOutcome::SkippedNotWanted,
            ResumeDecision::AlreadyActive => ResumeOutcome::AlreadyActive,
            ResumeDecision::NeedReapproval => {
                self.reapproval_required.store(true, Ordering::SeqCst);
                self.update_status(|s| {
                    s.starting = false;
                    s.streaming = false;
                    s.error = REAPPROVAL_REQUIRED_MSG.into();
                });
                ResumeOutcome::Failed(REAPPROVAL_REQUIRED_MSG.into())
            }
            ResumeDecision::StartMac => {
                self.reset_source_to_monitor();
                self.start_mac(None).await;
                let st = self.status();
                if st.streaming {
                    ResumeOutcome::Resumed
                } else {
                    let err = if st.error.is_empty() {
                        "Không khôi phục được luồng quay màn hình trên macOS".into()
                    } else {
                        st.error
                    };
                    ResumeOutcome::Failed(err)
                }
            }
            ResumeDecision::RestorePortal {
                with_control,
                token,
            } => {
                self.reset_source_to_monitor();
                self.start_portal_with_restore_opts(with_control, Some(token), None, true, false)
                    .await;
                let st = self.status();
                if st.streaming {
                    ResumeOutcome::Resumed
                } else if !self.want_stream() {
                    ResumeOutcome::SkippedNotWanted
                } else {
                    let err = if st.error.is_empty() {
                        REAPPROVAL_REQUIRED_MSG.into()
                    } else {
                        st.error
                    };
                    ResumeOutcome::Failed(err)
                }
            }
        }
    }

    /// Khi socket ngắt kết nối: nếu socket này đang điều khiển thì nhả hết phím/chuột để tránh kẹt phím.
    pub async fn release_controller(&self, socket_id: &str) {
        let was_controlling = self
            .controllers
            .lock()
            .map(|mut set| set.remove(socket_id))
            .unwrap_or(false);
        if !was_controlling {
            return;
        }
        let backend = self.input.read().ok().and_then(|g| g.clone());
        if let Some(backend) = backend {
            let _ = self
                .dispatch_input(&backend, input::RemoteInputEvent::ReleaseAll)
                .await;
        }
    }

    /// macOS: ffmpeg chụp màn hình và gửi khung JPEG qua stdout; không cần portal.
    async fn start_mac(self: &Arc<Self>, index: Option<usize>) {
        let mut guard = self.running.lock().await;
        if guard.is_some() {
            return;
        }
        self.update_status(|s| {
            s.starting = true;
            s.error.clear();
            s.control_available = false;
            s.control_error.clear();
        });
        let preferred = self.requested_screen(index);
        let granted = self.mac_granted_snapshot();
        let (mut child, stdout, frame_w, frame_h, chosen, mac_screens) =
            match mac::start_screen(preferred, granted.as_deref()).await {
                Ok(c) => c,
                Err(e) => {
                    tracing::warn!("Không bật được quay màn hình trên macOS: {e}");
                    self.update_status(|s| {
                        s.starting = false;
                        s.error = e;
                    });
                    return;
                }
            };
        let generation = self.generation.fetch_add(1, Ordering::Relaxed) + 1;
        let manager = self.clone();
        let frames = self.frames.clone();
        let tiles = self.tiles.clone();
        let reader = tokio::spawn(async move {
            capture::read_raw_frames(stdout, frame_w, frame_h, tiles, frames).await;
            manager.capture_ended(generation).await;
        });

        // Phải có khung mới thì mới báo đang quay. ffmpeg chết, hoặc chạy mà không có khung
        // (thiết bị chụp lỗi) thì báo lỗi và tự khởi động lại máy chủ qua launchctl.
        if let Err(reason) = wait_first_frame(&mut child, &self.frames).await {
            let _ = child.start_kill();
            let _ = child.wait().await;
            reader.abort();
            self.frames.clear();
            self.tiles.clear();
            let granted = mac::screen_access_granted();
            let healing = granted && mac::heal_via_launchd(&reason, false);
            let message = if !granted {
                mac::PERMISSION_MSG.to_string()
            } else if healing {
                format!("{reason}. Đang tự khởi động lại máy chủ để sửa; chờ vài giây rồi bật lại")
            } else {
                format!("{reason} (xem log server)")
            };
            self.update_status(|s| {
                s.starting = false;
                s.error = message;
            });
            return;
        }

        let control_ok = mac_input::accessibility_granted();
        if control_ok {
            let ctrl = Arc::new(mac_input::MacInputController::new());
            if let Some(dev) = mac_screens.get(chosen) {
                ctrl.set_display_id(dev.display_id);
            }
            self.set_input(Some(InputBackend::Mac(ctrl)));
        } else {
            self.set_input(None);
        }

        if index == Some(chosen) && granted.as_ref().is_none_or(|g| g.contains(&chosen)) {
            self.remember_screen(chosen);
        }
        let screen_infos = mac_screen_infos(&mac_screens, chosen, granted.as_deref());
        let url = viewer_url();
        *guard = Some(Running {
            generation,
            child,
            reader,
            monitor: None,
            mac_screens,
            active_screen: chosen,
            window: None,
        });
        self.update_status(|s| {
            s.starting = false;
            s.streaming = true;
            s.source = "monitor".into();
            s.active_window = None;
            s.width = frame_w;
            s.height = frame_h;
            s.fps = capture::MAX_FPS;
            s.viewer_url = url.clone();
            s.control_available = control_ok;
            s.control_error = if control_ok {
                String::new()
            } else {
                mac_input::ACCESSIBILITY_MSG.into()
            };
            s.active_screen = chosen;
            s.screens = screen_infos;
        });
        tracing::info!(
            "📺 Bắt đầu quay màn hình (macOS #{chosen}) {frame_w}x{frame_h} (điều khiển: {control_ok}) — xem tại: {url}"
        );
    }

    /// Linux: mở phiên portal (`RemoteDesktop` + `ScreenCast` nếu `with_control`) và chạy GStreamer.
    async fn start_portal(self: &Arc<Self>, with_control: bool, index: Option<usize>) {
        let restore = if with_control {
            load_remote_restore_token()
        } else {
            load_restore_token()
        };
        self.start_portal_with_restore(with_control, restore, index)
            .await;
    }

    async fn start_portal_with_restore(
        self: &Arc<Self>,
        with_control: bool,
        restore: Option<String>,
        index: Option<usize>,
    ) {
        self.start_portal_with_restore_opts(with_control, restore, index, false, false)
            .await;
    }

    fn portal_failed(&self, generation: u64, error: String) {
        self.update_status(|s| {
            if *self.cancel_tx.borrow() != generation {
                return;
            }
            s.starting = false;
            if s.streaming {
                s.control_error = error;
            } else {
                s.error = error;
            }
        });
    }

    async fn start_portal_with_restore_opts(
        self: &Arc<Self>,
        with_control: bool,
        restore: Option<String>,
        index: Option<usize>,
        silent: bool,
        upgrade: bool,
    ) {
        if silent && restore.as_deref().map(str::trim).unwrap_or("").is_empty() {
            self.reapproval_required.store(true, Ordering::SeqCst);
            self.update_status(|s| {
                s.starting = false;
                s.streaming = false;
                s.error = REAPPROVAL_REQUIRED_MSG.into();
            });
            return;
        }
        // Giữ phiên chỉ xem cho đến khi phiên mới có quyền và xuất được hình.
        let running = self.running.lock().await;
        let previous = running.as_ref().map(|r| r.generation);
        if previous.is_some() != upgrade || self.status().starting {
            return;
        }
        let my_gen = self.bump_start_gen();
        let cancel_rx = self.cancel_tx.subscribe();
        self.update_status(|s| {
            s.starting = true;
            s.error.clear();
            s.control_available = false;
            s.control_error.clear();
        });

        drop(running);
        let (opened_res, timed_out) = if silent {
            let (portal_cancel_tx, portal_cancel_rx) = watch::channel(my_gen);
            let timed_out_flag = Arc::new(AtomicBool::new(false));
            let timed_out_bg = timed_out_flag.clone();
            let mut parent_rx = cancel_rx;
            let bridge = tokio::spawn(async move {
                tokio::select! {
                    _ = async {
                        while *parent_rx.borrow() == my_gen {
                            if parent_rx.changed().await.is_err() {
                                std::future::pending::<()>().await;
                            }
                        }
                    } => {
                        let _ = portal_cancel_tx.send(my_gen.wrapping_add(1));
                    }
                    _ = tokio::time::sleep(SILENT_RESTORE_TIMEOUT) => {
                        timed_out_bg.store(true, Ordering::SeqCst);
                        let _ = portal_cancel_tx.send(my_gen.wrapping_add(1));
                    }
                }
            });
            let res = portal::open_cancellable(
                restore,
                with_control,
                false,
                Some(portal_cancel_rx),
                my_gen,
            )
            .await;
            bridge.abort();
            (res, timed_out_flag.load(Ordering::SeqCst))
        } else {
            let res =
                portal::open_cancellable(restore, with_control, !upgrade, Some(cancel_rx), my_gen)
                    .await;
            (res, false)
        };
        let opened = match opened_res {
            Ok(o) => o,
            Err(e) => {
                let cancelled_externally = *self.cancel_tx.borrow() != my_gen;
                if e == portal::LOCKED {
                    self.portal_failed(my_gen, e);
                } else if silent {
                    match classify_silent_portal_error(timed_out, cancelled_externally, &e) {
                        SilentPortalFailure::ExternalCancel => {
                            tracing::info!("📺 Đã hủy khôi phục chia sẻ màn hình");
                        }
                        SilentPortalFailure::NeedReapproval => {
                            tracing::warn!(
                                "📺 Khôi phục chia sẻ màn hình âm thầm thất bại (timeout={timed_out}): {e}"
                            );
                            self.reapproval_required.store(true, Ordering::SeqCst);
                            self.update_status(|s| {
                                s.starting = false;
                                s.streaming = false;
                                s.error = REAPPROVAL_REQUIRED_MSG.into();
                            });
                        }
                    }
                } else if !cancelled_externally {
                    tracing::warn!("Không mở được quay màn hình: {e}");
                    self.portal_failed(my_gen, e);
                } else {
                    tracing::info!("📺 Đã hủy chờ xác nhận chia sẻ màn hình");
                }
                return;
            }
        };
        if *self.cancel_tx.borrow() != my_gen {
            opened.session.close().await;
            return;
        }
        if !upgrade && !crate::infra::isolation::is_isolated() {
            capture::kill_orphan_captures();
        }
        if let Some(tok) = opened
            .restore_token
            .as_deref()
            .filter(|t| !t.trim().is_empty())
        {
            if opened.control_enabled {
                save_remote_restore_token(tok);
            } else {
                save_restore_token(tok);
            }
        }

        if upgrade && !opened.control_enabled {
            opened.session.close().await;
            self.portal_failed(my_gen, "Phiên mới chưa được cấp quyền điều khiển.".into());
            return;
        }
        let chosen = self
            .requested_screen(index)
            .min(opened.streams.len().saturating_sub(1));
        let target = &opened.streams[chosen];
        opened
            .session
            .set_active_stream(target.node_id, target.size);

        let (out_w, out_h) = match target.size {
            Some((w, h)) => capture::output_size(w, h),
            None => capture::output_size(0, 0),
        };
        // Chụp trước 1 khung cho các màn hình phụ một cách tuần tự (mỗi lần chỉ chạy 1 `gst-launch` dùng fd)
        // để khi người dùng chuyển sang màn hình đứng yên 0 FPS trên Wayland vẫn hiển thị ngay lập tức.
        let mut cached_screens: Vec<Option<CachedScreenRgb>> = vec![None; opened.streams.len()];
        if opened.streams.len() > 1 {
            for (i, stream) in opened.streams.iter().enumerate() {
                if i == chosen || *self.cancel_tx.borrow() != my_gen {
                    continue;
                }
                let (sw, sh) = match stream.size {
                    Some((w, h)) => capture::output_size(w, h),
                    None => capture::output_size(0, 0),
                };
                if let Ok(fd_copy) = opened.fd.try_clone() {
                    if let Some(rgb) = capture::grab_single_frame(
                        fd_copy,
                        stream.node_id,
                        sw,
                        sh,
                        Duration::from_millis(900),
                    )
                    .await
                    {
                        cached_screens[i] = Some((sw as u16, sh as u16, rgb));
                    }
                }
            }
            if *self.cancel_tx.borrow() != my_gen {
                opened.session.close().await;
                return;
            }
        }

        let spawn_fd = match opened.fd.try_clone() {
            Ok(cloned) => cloned,
            Err(e) => {
                opened.session.close().await;
                if *self.cancel_tx.borrow() == my_gen {
                    self.portal_failed(my_gen, format!("Không nhân bản được PipeWire fd: {e}"));
                }
                return;
            }
        };
        let source =
            capture::pipewire_source(std::os::fd::AsRawFd::as_raw_fd(&spawn_fd), target.node_id);
        let args = capture::pipeline_args(&source, out_w, out_h);
        let (mut child, mut stdout) = match capture::spawn(args, Some(spawn_fd)) {
            Ok(c) => c,
            Err(e) => {
                tracing::warn!("Không chạy được pipeline quay màn hình: {e}");
                opened.session.close().await;
                if *self.cancel_tx.borrow() == my_gen {
                    self.portal_failed(my_gen, e);
                }
                return;
            }
        };

        // Không ghi vào FrameHub chung trước khi biết có thể thay phiên cũ.
        let mut first = Vec::new();
        let ready = if upgrade {
            first.resize(out_w as usize * out_h as usize * 3, 0);
            matches!(
                tokio::time::timeout(Duration::from_secs(5), stdout.read_exact(&mut first)).await,
                Ok(Ok(_))
            )
        } else {
            tokio::time::sleep(Duration::from_millis(300)).await;
            true
        };
        let mut guard = self.running.lock().await;
        if !ready
            || !matches!(child.try_wait(), Ok(None))
            || *self.cancel_tx.borrow() != my_gen
            || guard.as_ref().map(|r| r.generation) != previous
        {
            drop(guard);
            let _ = child.start_kill();
            let _ = child.wait().await;
            opened.session.close().await;
            self.portal_failed(my_gen, "Không nhận được hình từ phiên chia sẻ mới.".into());
            return;
        }
        if let Some(old) = guard.take() {
            self.clear_input();
            end_running(old).await;
            self.close_parked_monitor().await;
            self.frames.clear();
            self.tiles.clear();
        }
        let stdout = std::io::Cursor::new(first).chain(stdout);
        let generation = self.generation.fetch_add(1, Ordering::Relaxed) + 1;
        let manager = self.clone();
        let frames = self.frames.clone();
        let tiles = self.tiles.clone();
        let reader = tokio::spawn(async move {
            capture::read_raw_frames(stdout, out_w, out_h, tiles, frames).await;
            manager.capture_ended(generation).await;
        });

        let control_ok = opened.control_enabled;
        let control_err = opened.control_error;
        let input = control_ok.then(|| InputBackend::Linux(opened.session.clone()));
        self.set_input(input.clone());

        if index == Some(chosen) {
            self.remember_screen(chosen);
        }
        let screen_infos = portal_screen_infos(&opened.streams, chosen);
        let url = viewer_url();
        let watched_portal = opened.session.clone();
        *guard = Some(Running {
            generation,
            child,
            reader,
            monitor: Some(MonitorSession {
                portal: opened.session,
                portal_fd: opened.fd,
                portal_streams: opened.streams,
                cached_screens,
                input,
                control_error: control_err.clone(),
            }),
            mac_screens: Vec::new(),
            active_screen: chosen,
            window: None,
        });
        drop(guard);
        let closed_mgr = self.clone();
        tokio::spawn(async move {
            if watched_portal.wait_closed().await {
                closed_mgr.on_portal_session_closed(&watched_portal).await;
            }
        });
        self.update_status(|s| {
            s.starting = false;
            s.streaming = true;
            s.source = "monitor".into();
            s.active_window = None;
            s.width = out_w;
            s.height = out_h;
            s.viewer_url = url.clone();
            s.control_available = control_ok;
            s.control_error = control_err;
            s.active_screen = chosen;
            s.screens = screen_infos;
        });
        tracing::info!(
            "📺 Bắt đầu quay màn hình #{chosen} {out_w}x{out_h} (điều khiển: {control_ok}) — xem tại: {url}"
        );
    }

    /// Tự bật stream sau khi tray đăng ký dựa theo cấu hình lưu trong SQLite DB
    /// (chỉ bật khi đã được cấp quyền lần đầu và cấu hình đang bật; luôn tắt nếu người dùng đã tắt).
    pub async fn autostart(self: &Arc<Self>) {
        let has_remote = load_remote_restore_token().is_some();
        let has_sc = load_restore_token().is_some();
        let has_token = has_remote || has_sc;
        let saved_pref = load_stream_enabled_pref();
        if !decide_autostart_enabled(saved_pref, has_token) {
            tracing::info!(
                "📺 Không tự bật quay màn hình (db={saved_pref:?}, has_token={has_token})"
            );
            return;
        }
        let with_control = if has_remote {
            true
        } else if has_sc {
            false
        } else {
            tracing::info!("📺 Không tự bật quay màn hình: chưa được cấp quyền chia sẻ màn hình");
            return;
        };
        self.want_stream.store(true, Ordering::SeqCst);
        tokio::time::sleep(AUTOSTART_DELAY).await;
        for attempt in 1..=AUTOSTART_ATTEMPTS {
            if self.is_active() || !self.want_stream() {
                return;
            }
            tracing::info!(
                "📺 Tự bật quay màn hình theo cấu hình DB (lần {attempt}/{AUTOSTART_ATTEMPTS}, điều khiển: {with_control})"
            );
            let mut cancelled = self.cancel_tx.subscribe();
            let expected = (*cancelled.borrow()).wrapping_add(1);
            self.start_portal(with_control, None).await;
            let status = self.status();
            if status.error == portal::LOCKED {
                // Không thử lại định kỳ khi khóa. Dừng hoặc đổi nguồn hủy luôn
                // lần khôi phục sau mở khóa, kể cả khi tín hiệu tới muộn.
                cancelled.borrow_and_update();
                if *cancelled.borrow() != expected || !self.want_stream() {
                    return;
                }
                tokio::select! {
                    _ = cancelled.changed() => return,
                    result = portal::wait_for_unlock() => {
                        if result.is_err() || *cancelled.borrow() != expected || self.is_active() || !self.want_stream() {
                            return;
                        }
                    }
                }
                self.start_portal(with_control, None).await;
                return;
            }
            if status.streaming || status.error.contains("Đã hủy") {
                return;
            }
            tokio::time::sleep(AUTOSTART_RETRY_EVERY).await;
        }
        tracing::warn!("📺 Tự bật quay màn hình thất bại sau {AUTOSTART_ATTEMPTS} lần thử");
    }

    fn clear_input(&self) {
        let previous = self.input.write().ok().and_then(|mut g| g.take());
        if let Some(InputBackend::Mac(ctrl)) = previous {
            let _ = ctrl.send_input(input::RemoteInputEvent::ReleaseAll);
        }
        if let Ok(mut set) = self.controllers.lock() {
            set.clear();
        }
    }

    /// Gọi khi giữ khóa running. Lấy phiên ra trước khi chờ D-Bus đóng.
    async fn close_parked_monitor(&self) {
        let parked = self.parked_monitor.lock().unwrap().take();
        if let Some(monitor) = parked {
            monitor.portal.close().await;
        }
    }

    /// Dừng pipeline và đóng phiên portal (cũng hủy ngay nếu đang chờ hộp thoại portal).
    /// Xóa `want_stream` vì người dùng chủ động tắt.
    pub async fn stop(&self) {
        self.stop_internal(true).await;
    }

    async fn stop_internal(&self, clear_want_stream: bool) {
        if clear_want_stream {
            self.want_stream.store(false, Ordering::SeqCst);
            self.reapproval_required.store(false, Ordering::SeqCst);
            save_stream_enabled_pref(false);
        }
        self.bump_start_gen();
        let mut guard = self.running.lock().await;
        self.clear_input();
        self.update_status(|s| {
            s.streaming = false;
            s.starting = false;
            s.viewer_url.clear();
            s.control_available = false;
            s.control_error.clear();
            s.screens.clear();
            s.source = "monitor".into();
            s.active_window = None;
        });
        let running = guard.take();
        self.close_parked_monitor().await;
        self.frames.clear();
        self.tiles.clear();
        if let Some(r) = running {
            end_running(r).await;
            tracing::info!("📺 Đã dừng quay màn hình");
        }
    }

    /// Pipeline kết thúc do lỗi hoặc nguồn bị đóng (không phải do người dùng tắt)
    async fn capture_ended(self: &Arc<Self>, generation: u64) {
        let mut guard = self.running.lock().await;
        let matches = guard.as_ref().is_some_and(|r| r.generation == generation);
        if !matches {
            return;
        }
        self.clear_input();
        self.close_parked_monitor().await;
        self.frames.clear();
        self.tiles.clear();
        if guard.as_ref().is_some_and(|r| r.window.is_some()) {
            // Quay cửa sổ: phân biệt đổi cỡ / cửa sổ đóng / lỗi
            if let Some(r) = guard.take() {
                self.window_capture_ended(r).await;
            }
            return;
        }
        if let Some(r) = guard.take() {
            if let Some(monitor) = r.monitor {
                monitor.portal.close().await;
            }
            drop(r.child);
        }
        drop(guard);
        self.update_status(|s| {
            s.streaming = false;
            s.viewer_url.clear();
            s.control_available = false;
            s.control_error.clear();
            s.screens.clear();
            s.error = "Luồng quay màn hình đã dừng bất ngờ".into();
        });
        self.schedule_reconnect_on_drop();
    }
}

fn decide_wake_display_outcome(
    power: Result<(), String>,
    nudge: Result<(), String>,
) -> Result<(), String> {
    match (power, nudge) {
        (Err(power), Err(nudge)) => Err(format!(
            "Không thể đánh thức màn hình. Mutter PowerSaveMode: {power}. Dịch chuột: {nudge}"
        )),
        _ => Ok(()),
    }
}

/// macOS: chạy `caffeinate -u -t 5` (dò đường dẫn bằng `infra::tools`, không hardcode).
async fn wake_display_mac() -> Result<(), String> {
    let bin = tokio::task::spawn_blocking(|| crate::infra::tools::require("caffeinate"))
        .await
        .map_err(|e| format!("Lỗi dò công cụ caffeinate: {e}"))??;
    let mut child = tokio::process::Command::new(&bin)
        .args(["-u", "-t", "5"])
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
        .map_err(|e| format!("Không chạy được caffeinate: {e}"))?;
    tokio::time::sleep(Duration::from_millis(100)).await;
    match child.try_wait() {
        Ok(Some(status)) if !status.success() => {
            Err(format!("caffeinate thoát với mã lỗi {status}"))
        }
        Ok(Some(_)) => Ok(()),
        Ok(None) => {
            tokio::spawn(async move {
                let _ = child.wait().await;
            });
            Ok(())
        }
        Err(e) => Err(format!("Không kiểm tra được trạng thái caffeinate: {e}")),
    }
}

/// Linux: lắng nghe `org.freedesktop.login1.Manager.PrepareForSleep` trên system bus bằng `zbus`.
async fn watch_linux_prepare_for_sleep(manager: Arc<ScreenManager>) {
    let conn = match zbus::Connection::system().await {
        Ok(c) => c,
        Err(e) => {
            tracing::warn!("📺 Không kết nối được system D-Bus để theo dõi PrepareForSleep: {e}");
            return;
        }
    };
    let proxy = match zbus::proxy::Builder::<zbus::Proxy<'static>>::new(&conn)
        .destination(LOGIN1_DEST)
        .and_then(|b| b.path(LOGIN1_PATH))
        .and_then(|b| b.interface(LOGIN1_MANAGER_IFACE))
        .map(|b| b.cache_properties(zbus::proxy::CacheProperties::No))
    {
        Ok(builder) => match builder.build().await {
            Ok(p) => p,
            Err(e) => {
                tracing::warn!("📺 Không tạo được proxy login1.Manager: {e}");
                return;
            }
        },
        Err(e) => {
            tracing::warn!("📺 Cấu hình proxy login1.Manager không hợp lệ: {e}");
            return;
        }
    };
    let mut signals = match proxy.receive_signal("PrepareForSleep").await {
        Ok(s) => s,
        Err(e) => {
            tracing::warn!("📺 Không đăng ký được tín hiệu PrepareForSleep: {e}");
            return;
        }
    };
    tracing::info!("📺 Đang lắng nghe tín hiệu PrepareForSleep trên system D-Bus");
    while let Some(msg) = signals.next().await {
        match msg.body().deserialize::<bool>() {
            Ok(going_to_sleep) => {
                if !should_trigger_resume_on_sleep_signal(going_to_sleep) {
                    tracing::info!("📺 Hệ thống chuẩn bị ngủ (PrepareForSleep=true)");
                    continue;
                }
                tracing::info!(
                    "📺 Hệ thống vừa dậy sau suspend (PrepareForSleep=false), kiểm tra khôi phục stream"
                );
                let mgr = manager.clone();
                tokio::spawn(async move {
                    tokio::time::sleep(RESUME_SETTLE_DELAY).await;
                    mgr.refresh_lock_state().await;
                    let outcome = mgr.resume_after_wake().await;
                    tracing::info!("📺 Kết quả khôi phục stream sau suspend: {outcome:?}");
                });
            }
            Err(e) => {
                tracing::debug!("📺 Bỏ qua tín hiệu PrepareForSleep không đọc được: {e}");
            }
        }
    }
    tracing::warn!("📺 Luồng tín hiệu PrepareForSleep trên system D-Bus đã kết thúc");
}

/// Linux: lắng nghe sự kiện `org.gnome.ScreenSaver.ActiveChanged(bool)` trên session D-Bus
/// để phát `screen:status` ngay khi màn hình khóa hoặc mở khóa (không polling từ client).
#[cfg(target_os = "linux")]
async fn watch_linux_lock_state(manager: Arc<ScreenManager>) {
    manager.refresh_lock_state().await;
    loop {
        let proxy = match portal::screensaver().await {
            Ok(p) => p,
            Err(e) => {
                tracing::debug!("🔒 Chưa kết nối được org.gnome.ScreenSaver: {e}");
                tokio::time::sleep(Duration::from_secs(5)).await;
                continue;
            }
        };
        manager.refresh_lock_state().await;
        let mut signals = match proxy.receive_signal("ActiveChanged").await {
            Ok(s) => s,
            Err(e) => {
                tracing::debug!("🔒 Không đăng ký được ActiveChanged: {e}");
                tokio::time::sleep(Duration::from_secs(5)).await;
                continue;
            }
        };
        tracing::info!(
            "🔒 Đang lắng nghe trạng thái khóa màn hình GNOME (ScreenSaver.ActiveChanged)"
        );
        while let Some(msg) = signals.next().await {
            if let Ok(active) = msg.body().deserialize::<bool>() {
                manager.set_screen_locked(active);
                let mgr = manager.clone();
                tokio::spawn(async move {
                    tokio::time::sleep(Duration::from_millis(300)).await;
                    mgr.refresh_lock_state().await;
                });
            }
        }
        tokio::time::sleep(Duration::from_secs(5)).await;
    }
}

/// macOS: theo dõi `CGSSessionScreenIsLocked` trong tiến trình (không spawn subprocess)
/// và chỉ phát `screen:status` khi trạng thái khóa thay đổi.
#[cfg(target_os = "macos")]
async fn watch_mac_lock_state(manager: Arc<ScreenManager>) {
    manager.refresh_lock_state().await;
    let mut ticker = tokio::time::interval(Duration::from_secs(2));
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    loop {
        ticker.tick().await;
        manager.refresh_lock_state().await;
    }
}

/// Linux: lắng nghe `org.gnome.Mutter.DisplayConfig` (`MonitorsChanged` và `PowerSaveMode -> 0`)
/// để chủ động kiểm tra các PipeWire node sau khi màn hình tắt/bật lại hoặc đổi bố cục hiển thị.
#[cfg(target_os = "linux")]
async fn watch_linux_display_changes(manager: Arc<ScreenManager>) {
    let debounce_seq = Arc::new(AtomicU64::new(0));
    loop {
        let proxy = match portal::display_config().await {
            Ok(p) => p,
            Err(e) => {
                tracing::debug!("📺 Chưa kết nối được Mutter.DisplayConfig: {e}");
                tokio::time::sleep(Duration::from_secs(5)).await;
                continue;
            }
        };
        let mut monitors_changed = match proxy.receive_signal("MonitorsChanged").await {
            Ok(s) => s,
            Err(e) => {
                tracing::debug!("📺 Không đăng ký được MonitorsChanged: {e}");
                tokio::time::sleep(Duration::from_secs(5)).await;
                continue;
            }
        };
        let mut props_changed = match proxy.receive_property_changed::<i32>("PowerSaveMode").await {
            s => s,
        };
        tracing::info!("📺 Đang lắng nghe Mutter.DisplayConfig (MonitorsChanged / PowerSaveMode)");
        let trigger_check = |reason: &'static str| {
            let seq = debounce_seq.fetch_add(1, Ordering::SeqCst) + 1;
            let seq_ref = debounce_seq.clone();
            let mgr = manager.clone();
            tokio::spawn(async move {
                tokio::time::sleep(DISPLAY_CHANGE_SETTLE_DELAY).await;
                if seq_ref.load(Ordering::SeqCst) != seq {
                    return;
                }
                mgr.verify_monitor_health(reason).await;
            });
        };
        loop {
            tokio::select! {
                ev = monitors_changed.next() => {
                    if ev.is_none() {
                        break;
                    }
                    tracing::debug!("📺 Nhận tín hiệu Mutter MonitorsChanged, lên lịch kiểm tra luồng");
                    trigger_check("Mutter MonitorsChanged");
                }
                prop = props_changed.next() => {
                    let Some(change) = prop else {
                        break;
                    };
                    if let Ok(0) = change.get().await {
                        tracing::debug!("📺 Mutter PowerSaveMode về 0, lên lịch kiểm tra luồng");
                        trigger_check("Mutter PowerSaveMode=0");
                    }
                }
            }
        }
        tokio::time::sleep(Duration::from_secs(5)).await;
    }
}

/// Kiểm tra định kỳ (30 giây) sức khỏe luồng quay đang chạy trên Linux (PipeWire nodes) và macOS (CGDisplay).
async fn watch_stream_health(manager: Arc<ScreenManager>) {
    let mut ticker = tokio::time::interval(HEALTH_CHECK_INTERVAL);
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    // Bỏ qua tick đầu tiên ngay lúc khởi động
    ticker.tick().await;
    loop {
        ticker.tick().await;
        manager.verify_monitor_health("kiểm tra định kỳ").await;
    }
}

fn portal_screen_infos(streams: &[portal::PortalStreamInfo], active: usize) -> Vec<ScreenInfo> {
    streams
        .iter()
        .enumerate()
        .map(|(i, s)| {
            let (w, h) = s.size.unwrap_or((1920, 1080));
            let name = if s.id.trim().is_empty() {
                format!("Màn hình {} ({w}×{h})", i + 1)
            } else {
                format!("{} ({w}×{h})", s.id.trim())
            };
            ScreenInfo {
                index: i,
                name,
                width: w,
                height: h,
                active: i == active,
            }
        })
        .collect()
}

/// Danh sách màn hình gửi cho client: chỉ những màn được cấp trong tray (giữ nguyên chỉ số thật)
fn mac_screen_infos(
    screens: &[mac::MacScreenDevice],
    active: usize,
    granted: Option<&[usize]>,
) -> Vec<ScreenInfo> {
    screens
        .iter()
        .enumerate()
        .filter(|(i, _)| granted.map_or(true, |g| g.contains(i)))
        .map(|(i, s)| ScreenInfo {
            index: i,
            name: format!("{} ({}×{})", s.name, s.width, s.height),
            width: s.width,
            height: s.height,
            active: i == active,
        })
        .collect()
}

/// Chờ khung đầu tiên sau khi bật. Lỗi nếu ffmpeg thoát hoặc quá `mac::FIRST_FRAME_TIMEOUT`.
async fn wait_first_frame(child: &mut Child, frames: &frames::FrameHub) -> Result<(), String> {
    let deadline = tokio::time::Instant::now() + mac::FIRST_FRAME_TIMEOUT;
    loop {
        if frames
            .wait_newer(0, Duration::from_millis(200))
            .await
            .is_some()
        {
            return Ok(());
        }
        if let Ok(Some(_)) = child.try_wait() {
            return Err("Tiến trình quay dừng ngay sau khi bật".into());
        }
        if tokio::time::Instant::now() >= deadline {
            return Err(format!(
                "Không nhận được khung hình đầu tiên sau {} giây",
                mac::FIRST_FRAME_TIMEOUT.as_secs()
            ));
        }
    }
}

async fn stop_pipeline(r: &mut Running) {
    let _ = r.child.start_kill();
    let _ = r.child.wait().await;
    r.reader.abort();
}

async fn end_running(mut r: Running) {
    stop_pipeline(&mut r).await;
    if let Some(monitor) = r.monitor {
        monitor.portal.close().await;
    }
    if let Some(window) = r.window.take() {
        window.close().await;
    }
}

/// Địa chỉ trang xem màn hình cho client trong LAN: web app ở cổng web (mặc định 8788).
/// Ưu tiên IP 192.168.x.x, rồi 10.x, rồi IP đầu tiên.
fn viewer_url() -> String {
    let ips = crate::scanner::detect_lan_ips();
    let host = ips
        .iter()
        .find(|ip| ip.starts_with("192.168."))
        .or_else(|| ips.iter().find(|ip| ip.starts_with("10.")))
        .or_else(|| ips.first())
        .cloned()
        .unwrap_or_else(|| "127.0.0.1".to_string());
    format!("http://{host}:{}/", crate::web::web_port())
}

/// File lưu restore token của portal ScreenCast thuần (quyền 0600)
fn restore_token_path() -> PathBuf {
    crate::infra::paths::app_data_dir().join("screen-restore-token")
}

/// File lưu restore token của phiên RemoteDesktop + ScreenCast (quyền 0600)
fn remote_restore_token_path() -> PathBuf {
    crate::infra::paths::app_data_dir().join("screen-remote-restore-token")
}

fn read_token_file(path: PathBuf) -> Option<String> {
    std::fs::read_to_string(path)
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

fn write_token_file(path: PathBuf, token: &str) {
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    if std::fs::write(&path, token).is_ok() {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600));
    }
}

fn load_restore_token() -> Option<String> {
    read_token_file(restore_token_path())
}

fn save_restore_token(token: &str) {
    write_token_file(restore_token_path(), token);
}

fn load_remote_restore_token() -> Option<String> {
    read_token_file(remote_restore_token_path())
}

fn save_remote_restore_token(token: &str) {
    write_token_file(remote_restore_token_path(), token);
}

#[cfg(test)]
mod tests {
    #[test]
    fn mac_single_click_only_matches_one_left_click_at_one_point() {
        use input::{MouseButton, RemoteInputEvent as E};
        let ev = |event| TimedInputEvent { event, delay_ms: 0 };
        let click = |x: f64, y: f64| {
            vec![
                ev(E::Move { x, y }),
                ev(E::MouseDown {
                    button: MouseButton::Left,
                    x: Some(x),
                    y: Some(y),
                }),
                ev(E::MouseUp {
                    button: MouseButton::Left,
                    x: Some(x),
                    y: Some(y),
                }),
            ]
        };
        assert_eq!(
            ScreenManager::mac_single_click(&click(0.25, 0.5)),
            Some((0.25, 0.5))
        );
        // Kéo thả: toạ độ thả khác toạ độ nhấn
        let mut drag = click(0.25, 0.5);
        drag[2] = ev(E::MouseUp {
            button: MouseButton::Left,
            x: Some(0.9),
            y: Some(0.5),
        });
        assert_eq!(ScreenManager::mac_single_click(&drag), None);
        // Nút phải không dùng đường AX
        let mut right = click(0.25, 0.5);
        right[1] = ev(E::MouseDown {
            button: MouseButton::Right,
            x: Some(0.25),
            y: Some(0.5),
        });
        assert_eq!(ScreenManager::mac_single_click(&right), None);
        // Click đôi (6 bước) và lô không phải click
        let mut double = click(0.1, 0.1);
        double.extend(click(0.1, 0.1));
        assert_eq!(ScreenManager::mac_single_click(&double), None);
        assert_eq!(
            ScreenManager::mac_single_click(&[ev(E::Scroll { dx: 0.0, dy: 1.0 })]),
            None
        );
    }

    use super::*;
    use socketioxide::SocketIo;

    #[tokio::test]
    async fn select_screen_when_off_never_starts_portal() {
        let (_svc, io) = SocketIo::new_svc();
        let manager = ScreenManager::new(io);
        let before = *manager.cancel_tx.borrow();
        manager.remember_screen(1);
        assert_eq!(manager.select_screen(2).await.unwrap_err(), STREAM_OFF);
        // Mở portal luôn tăng start_gen trước khi gọi D-Bus.
        assert_eq!(manager.start_gen.load(Ordering::SeqCst), before);
        assert_eq!(manager.requested_screen(None), 1);
        assert!(!manager.is_active());
    }

    #[test]
    fn invalid_index_preserves_preference_and_window_round_trip_reuses_portal_fd() {
        use std::io::{Read, Write};
        use std::os::unix::net::UnixStream;

        let (_svc, io) = SocketIo::new_svc();
        let manager = ScreenManager::new(io);
        let (remote, mut peer) = UnixStream::pair().unwrap();
        let mut current = Some(MonitorSession {
            portal: "phiên đã duyệt",
            portal_fd: remote.into(),
            portal_streams: vec![portal::PortalStreamInfo {
                node_id: 42,
                size: Some((1, 1)),
                id: "A".into(),
            }],
            cached_screens: vec![Some((1, 1, Arc::new(vec![1, 2, 3])))],
            input: None,
            control_error: "Chỉ xem".into(),
        });
        let mut parked = None;
        assert!(manager
            .prepare_linux_switch(&mut current, &mut parked, Some(0), 1)
            .is_err());
        assert_eq!(manager.requested_screen(None), 0);

        // Sang cửa sổ rồi chọn sai: phiên vẫn nằm nguyên ở chỗ lưu.
        MonitorSession::park(&mut current, &mut parked);
        MonitorSession::park(&mut current, &mut parked);
        assert!(manager
            .prepare_linux_switch(&mut current, &mut parked, None, 2)
            .is_err());
        assert_eq!(manager.requested_screen(None), 0);
        assert!(current.is_none() && parked.is_some());

        let fd = manager
            .prepare_linux_switch(&mut current, &mut parked, None, 0)
            .unwrap()
            .unwrap();
        assert!(parked.is_none());
        let restored = current.unwrap();
        assert_eq!(restored.portal, "phiên đã duyệt");
        assert_eq!(restored.portal_streams[0].node_id, 42);
        assert!(restored.cached_screens[0].is_some());
        assert_eq!(restored.control_error, "Chỉ xem");
        peer.write_all(b"A").unwrap();
        let mut byte = [0];
        UnixStream::from(fd).read_exact(&mut byte).unwrap();
        assert_eq!(&byte, b"A");
    }

    #[test]
    fn window_without_parked_monitor_requires_explicit_start() {
        let (_svc, io) = SocketIo::new_svc();
        let manager = ScreenManager::new(io);
        let err = manager
            .prepare_linux_switch::<()>(&mut None, &mut None, None, 1)
            .unwrap_err();
        assert_eq!(err, NEED_RESTART);
        assert_eq!(manager.requested_screen(None), 0);
    }

    #[tokio::test]
    async fn pointer_decision_matrix() {
        let (_, io) = SocketIo::new_svc();
        let manager = ScreenManager::new(io);
        assert_eq!(manager.check_pointer_policy(PointerPolicy::Allow), Ok(()));
        assert_eq!(
            manager.check_pointer_policy(PointerPolicy::Deny),
            Err(POINTER_DENIED)
        );
        assert!(manager.authorize_mcp_input(false, "", 1).await.is_ok());
    }

    #[tokio::test]
    #[ignore = "Cần HOME và DB thử nghiệm riêng với MUOP_ISOLATED=1"]
    async fn isolated_pointer_authorization() {
        use crate::{chat::AppState, infra::isolation};
        use axum::{
            body::{to_bytes, Body},
            http::Request,
        };
        use serde_json::{json, Value};
        use tower::Service;
        assert!(isolation::is_isolated());
        isolation::validate().unwrap();
        assert!(crate::desktop::supported());
        let (_, io) = SocketIo::new_layer();
        let state = AppState::new(io);
        let screen = &state.screen;
        let app = crate::api::router().with_state::<()>(state.clone());
        let post = |path: &'static str, data: Option<Value>| {
            let mut app = app.clone();
            async move {
                let req = Request::post(path);
                let req = match data {
                    Some(value) => req
                        .header("content-type", "application/json")
                        .body(Body::from(value.to_string())),
                    None => req.body(Body::empty()),
                }
                .unwrap();
                let response = app.call(req).await.unwrap();
                assert_eq!(response.status(), 200);
                let bytes = to_bytes(response.into_body(), 4096).await.unwrap();
                serde_json::from_slice::<Value>(&bytes).unwrap()
            }
        };
        let authorize = "/api/screen/authorize-pointer";
        let settings = "/api/desktop/policy";
        let window = Duration::from_secs(600);
        for policy in ["allow", "deny"] {
            let saved = post(settings, Some(json!({"policy":policy}))).await;
            assert_eq!(saved, json!({"ok":true,"policy":policy}));
            let before = ledger::recent_count(window);
            let response = post(authorize, None).await;
            let allowed = policy == "allow";
            assert_eq!(response["ok"], allowed);
            assert_eq!(response["policy"], policy);
            assert_eq!(screen.check_pointer_allowed_now().await.is_ok(), allowed);
            if allowed {
                assert_eq!(ledger::recent_entries(1)[0].source, "remote");
            } else {
                assert!(response["error"].is_string());
            }
            assert_eq!(
                screen.authorize_mcp_input(true, "test", 1).await.is_ok(),
                allowed
            );
            assert_eq!(
                ledger::recent_count(window),
                before + if allowed { 2 } else { 0 }
            );
        }
    }

    #[tokio::test]
    async fn portal_failure_preserves_view_and_ignores_late_errors_after_stop() {
        let (_svc, io) = SocketIo::new_svc();
        let manager = ScreenManager::new(io);
        manager.update_status(|s| {
            s.streaming = true;
            s.starting = true;
            s.active_screen = 1;
            s.viewer_url = "viewer".into();
        });
        manager.frames.publish(vec![1, 2, 3]);
        let generation = manager.bump_start_gen();
        manager.portal_failed(generation, portal::LOCKED.into());
        let status = manager.status();
        assert!(status.streaming && !status.starting && !status.control_available);
        assert!(status.error.is_empty());
        assert_eq!(status.control_error, portal::LOCKED);
        assert_eq!(status.active_screen, 1);
        assert_eq!(status.viewer_url, "viewer");
        assert_eq!(manager.frames.latest().unwrap().jpeg, [1, 2, 3]);
        manager.stop().await;
        manager.portal_failed(generation, "lỗi cũ".into());
        assert!(manager.status().error.is_empty());
        assert!(!manager.status().streaming);
        manager.portal_failed(manager.bump_start_gen(), portal::LOCKED.into());
        assert_eq!(manager.status().error, portal::LOCKED);
    }

    #[cfg(target_os = "linux")]
    #[tokio::test]
    #[ignore = "Chạy riêng với MUOP_ISOLATED=1 và D-Bus thử nghiệm không có portal"]
    async fn rejected_control_upgrade_keeps_running_capture() {
        crate::infra::isolation::validate().unwrap();
        assert!(crate::infra::isolation::is_isolated());
        let (_svc, io) = SocketIo::new_svc();
        let manager = ScreenManager::new(io);
        let child = tokio::process::Command::new("cat")
            .stdin(std::process::Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .unwrap();
        let pid = child.id();
        *manager.running.lock().await = Some(Running {
            generation: 7,
            child,
            reader: tokio::spawn(std::future::pending()),
            monitor: None,
            mac_screens: vec![],
            active_screen: 0,
            window: None,
        });
        manager.update_status(|s| s.streaming = true);
        manager.frames.publish(vec![42]);
        let status = manager.enable_control().await;
        assert!(status.streaming && !status.starting && !status.control_available);
        assert!(!status.control_error.is_empty());
        assert_eq!(manager.frames.latest().unwrap().jpeg, [42]);
        let mut running = manager.running.lock().await;
        let capture = running.as_mut().unwrap();
        assert_eq!(capture.child.id(), pid);
        assert!(capture.child.try_wait().unwrap().is_none());
        drop(running);
        manager.stop().await;
    }

    #[tokio::test]
    async fn stop_immediately_clears_starting_and_unblocks_waiters() {
        let (_svc, io) = SocketIo::new_svc();
        let manager = ScreenManager::new(io);
        let gen = manager.bump_start_gen();
        let mut rx = manager.cancel_tx.subscribe();
        manager.update_status(|s| {
            s.starting = true;
            s.error.clear();
        });
        assert!(manager.status().starting);

        manager.stop().await;

        assert!(!manager.status().starting);
        assert!(!manager.status().streaming);
        assert_ne!(*rx.borrow_and_update(), gen);
    }

    #[tokio::test]
    async fn failed_window_select_returns_to_monitor_source_with_error() {
        let (_svc, io) = SocketIo::new_svc();
        let manager = ScreenManager::new(io);
        // Id không tồn tại: dù chưa có extension/helper hay không thấy cửa sổ đều phải lỗi
        let err = manager.select_window(u64::MAX).await.unwrap_err();
        let st = manager.status();
        assert!(!err.is_empty());
        assert_eq!(st.source, "monitor");
        assert!(st.active_window.is_none());
        assert!(!st.starting && !st.streaming);
        assert_eq!(st.error, err);
    }

    #[tokio::test]
    async fn stop_resets_window_source() {
        let (_svc, io) = SocketIo::new_svc();
        let manager = ScreenManager::new(io);
        manager.update_status(|s| {
            s.source = "window".into();
            s.active_window = Some(window::ActiveWindow {
                id: 1,
                title: "t".into(),
                app: "a".into(),
            });
        });
        manager.stop().await;
        let st = manager.status();
        assert_eq!(st.source, "monitor");
        assert!(st.active_window.is_none());
    }

    #[test]
    fn bump_start_gen_updates_watch_value_without_external_subscribers() {
        let (_svc, io) = SocketIo::new_svc();
        let manager = ScreenManager::new(io);
        let gen1 = manager.bump_start_gen();
        assert_eq!(*manager.cancel_tx.borrow(), gen1);
        let rx = manager.cancel_tx.subscribe();
        assert_eq!(*rx.borrow(), gen1);
        let gen2 = manager.bump_start_gen();
        assert_eq!(*rx.borrow(), gen2);
    }

    #[test]
    fn resume_state_machine_never_opens_portal_when_token_missing_or_invalidated() {
        // Không bật stream -> luôn bỏ qua kể cả khi có token
        assert_eq!(
            decide_resume(false, false, false, false, Some("tok"), Some("sc")),
            ResumeDecision::SkipNotWanted
        );
        // Đang chạy -> idempotent
        assert_eq!(
            decide_resume(true, true, false, false, Some("tok"), None),
            ResumeDecision::AlreadyActive
        );
        // macOS không cần token portal Linux
        assert_eq!(
            decide_resume(true, false, true, false, None, None),
            ResumeDecision::StartMac
        );
        // Linux: thiếu token hoặc token rỗng -> tuyệt đối không mở portal
        assert_eq!(
            decide_resume(true, false, false, false, None, None),
            ResumeDecision::NeedReapproval
        );
        assert_eq!(
            decide_resume(true, false, false, false, Some("   "), Some("")),
            ResumeDecision::NeedReapproval
        );
        // Linux: đã từng bị từ chối / timeout (token sai) -> không mở lại portal, không lặp vô hạn
        assert_eq!(
            decide_resume(true, false, false, true, Some("bad-tok"), Some("sc-tok")),
            ResumeDecision::NeedReapproval
        );
        // Linux: ưu tiên token RemoteDesktop, lùi về ScreenCast nếu chỉ có token ScreenCast
        assert_eq!(
            decide_resume(true, false, false, false, Some(" rd-tok "), Some("sc-tok")),
            ResumeDecision::RestorePortal {
                with_control: true,
                token: "rd-tok".into(),
            }
        );
        assert_eq!(
            decide_resume(true, false, false, false, None, Some(" sc-tok ")),
            ResumeDecision::RestorePortal {
                with_control: false,
                token: "sc-tok".into(),
            }
        );
    }

    #[test]
    fn sleep_signal_and_silent_portal_error_classification() {
        assert!(!should_trigger_resume_on_sleep_signal(true));
        assert!(should_trigger_resume_on_sleep_signal(false));

        assert_eq!(
            classify_silent_portal_error(true, false, "Đã hủy chia sẻ màn hình"),
            SilentPortalFailure::NeedReapproval
        );
        assert_eq!(
            classify_silent_portal_error(false, false, "Portal từ chối yêu cầu"),
            SilentPortalFailure::NeedReapproval
        );
        assert_eq!(
            classify_silent_portal_error(false, true, "Đã hủy chia sẻ màn hình"),
            SilentPortalFailure::ExternalCancel
        );
    }

    #[tokio::test]
    async fn resume_without_token_sets_reapproval_error_and_never_opens_portal() {
        let (_svc, io) = SocketIo::new_svc();
        let manager = ScreenManager::new(io);

        // Chưa bật stream: resume là no-op, không động vào portal hay status.error
        assert!(!manager.want_stream());
        assert_eq!(
            manager.resume_with_tokens(Some("tok".into()), None).await,
            ResumeOutcome::SkippedNotWanted
        );
        assert_eq!(manager.start_gen.load(Ordering::SeqCst), 0);
        assert!(manager.status().error.is_empty());

        // Đặt want_stream = true nhưng thiếu token: không gọi portal, đặt đúng lỗi tiếng Việt
        manager.set_want_stream(true);
        let outcome = manager.resume_with_tokens(None, None).await;
        if crate::infra::platform::IS_LINUX {
            assert_eq!(
                outcome,
                ResumeOutcome::Failed(REAPPROVAL_REQUIRED_MSG.into())
            );
            assert_eq!(manager.start_gen.load(Ordering::SeqCst), 0);
            assert_eq!(manager.status().error, REAPPROVAL_REQUIRED_MSG);
            assert!(manager.reapproval_required.load(Ordering::SeqCst));

            // Lần gọi lại kể cả khi có token cũ vẫn bị chặn (không lặp mở hộp thoại)
            let again = manager
                .resume_with_tokens(Some("stale-token".into()), None)
                .await;
            assert_eq!(again, ResumeOutcome::Failed(REAPPROVAL_REQUIRED_MSG.into()));
            assert_eq!(manager.start_gen.load(Ordering::SeqCst), 0);
        }

        // Chủ động stop() xóa want_stream và xóa cờ reapproval_required
        manager.stop().await;
        assert!(!manager.want_stream());
        assert!(!manager.reapproval_required.load(Ordering::SeqCst));
    }

    #[tokio::test]
    async fn resume_when_already_streaming_is_idempotent() {
        let (_svc, io) = SocketIo::new_svc();
        let manager = ScreenManager::new(io);
        manager.update_status(|s| s.streaming = true);
        assert!(manager.want_stream());
        let before = manager.start_gen.load(Ordering::SeqCst);
        assert_eq!(
            manager.resume_with_tokens(None, None).await,
            ResumeOutcome::AlreadyActive
        );
        assert_eq!(manager.start_gen.load(Ordering::SeqCst), before);
    }

    #[test]
    fn wake_display_succeeds_if_either_path_works_and_reports_both_failures() {
        let power_err = Err("Không có Mutter".to_string());
        let input_err = Err(INPUT_SESSION_EXPIRED.to_string());
        assert_eq!(decide_wake_display_outcome(Ok(()), Ok(())), Ok(()));
        assert_eq!(
            decide_wake_display_outcome(Ok(()), input_err.clone()),
            Ok(())
        );
        assert_eq!(
            decide_wake_display_outcome(power_err.clone(), Ok(())),
            Ok(())
        );
        let err = decide_wake_display_outcome(power_err, input_err).unwrap_err();
        assert!(err.contains("Không có Mutter") && err.contains(INPUT_SESSION_EXPIRED));
    }

    #[test]
    fn stream_enabled_pref_parsing_and_autostart_decision_follow_db_config() {
        assert_eq!(parse_stream_enabled_pref(None), None);
        assert_eq!(parse_stream_enabled_pref(Some("")), None);
        assert_eq!(parse_stream_enabled_pref(Some("1")), Some(true));
        assert_eq!(parse_stream_enabled_pref(Some("true")), Some(true));
        assert_eq!(parse_stream_enabled_pref(Some("0")), Some(false));
        assert_eq!(parse_stream_enabled_pref(Some("false")), Some(false));

        // Chưa từng cấp quyền lần đầu: không tự bật
        assert!(!decide_autostart_enabled(None, false));
        // Máy Linux bản cũ đã có restore token nhưng chưa có khóa DB: tự bật để tương thích ngược
        assert!(decide_autostart_enabled(None, true));
        // Đã lưu bật trong DB: luôn bật
        assert!(decide_autostart_enabled(Some(true), true));
        assert!(decide_autostart_enabled(Some(true), false));
        // Đã lưu tắt trong DB: luôn tắt kể cả khi vẫn còn restore token
        assert!(!decide_autostart_enabled(Some(false), true));
        assert!(!decide_autostart_enabled(Some(false), false));
    }

    #[test]
    fn parse_live_pipewire_nodes_ignores_non_nodes_and_error_state() {
        let sample = r#"[
            {"id": 10, "type": "PipeWire:Interface:Core", "info": {}},
            {"id": 74, "type": "PipeWire:Interface:Node", "info": {"state": "running"}},
            {"id": 86, "type": "PipeWire:Interface:Node", "info": {"state": "idle"}},
            {"id": 91, "type": "PipeWire:Interface:Node", "info": {"state": "error"}}
        ]"#;
        let live = parse_live_pipewire_node_ids(sample).expect("parse JSON pw-dump");
        assert!(live.contains(&74));
        assert!(live.contains(&86));
        assert!(!live.contains(&10));
        assert!(!live.contains(&91));

        assert_eq!(missing_pipewire_nodes(&[74, 86], &live), Vec::<u32>::new());
        assert_eq!(
            missing_pipewire_nodes(&[74, 86, 91, 99], &live),
            vec![91, 99]
        );
        assert!(parse_live_pipewire_node_ids("{bad-json").is_none());
    }

    #[test]
    fn auto_reconnect_decision_requires_approval_enabled_unlocked_and_no_reapproval_block() {
        // Linux: đủ điều kiện (đã bật + có token + không khóa + không chặn duyệt lại)
        assert!(decide_auto_reconnect(
            true, false, false, false, true, false, false
        ));
        assert!(decide_auto_reconnect(
            true, false, false, false, false, true, false
        ));
        // Linux: thiếu token (chưa approve) -> không tự bật lại
        assert!(!decide_auto_reconnect(
            true, false, false, false, false, false, false
        ));
        // Người dùng đã tắt -> không tự bật lại
        assert!(!decide_auto_reconnect(
            false, false, false, false, true, true, true
        ));
        // Màn hình đang khóa -> không tự bật lại (đợi mở khóa)
        assert!(!decide_auto_reconnect(
            true, true, false, false, true, false, true
        ));
        // Đang cần duyệt lại -> không lặp vô hạn
        assert!(!decide_auto_reconnect(
            true, false, true, false, true, false, true
        ));
        // macOS: chỉ tự bật lại khi đã có quyền Ghi màn hình
        assert!(decide_auto_reconnect(
            true, false, false, true, false, false, true
        ));
        assert!(!decide_auto_reconnect(
            true, false, false, true, false, false, false
        ));
    }

    #[tokio::test]
    async fn set_screen_locked_updates_status_flag_accurately() {
        let (_svc, io) = SocketIo::new_svc();
        let manager = ScreenManager::new(io);
        assert!(!manager.status().screen_locked);
        manager.set_screen_locked(true);
        assert!(manager.status().screen_locked);
        manager.set_screen_locked(false);
        assert!(!manager.status().screen_locked);
    }

    #[tokio::test]
    async fn wake_display_without_input_channel_returns_vietnamese_error_on_linux() {
        if !crate::infra::platform::IS_LINUX {
            return;
        }
        let (_svc, io) = SocketIo::new_svc();
        let manager = ScreenManager::new(io);
        let err = manager.wake_display().await.unwrap_err();
        assert!(
            err.contains("D-Bus")
                && err.contains("điều khiển")
                && err.contains("đánh thức màn hình"),
            "Lỗi nhận được: {err}"
        );
    }

    #[tokio::test]
    async fn wake_display_without_session_bus_uses_input_and_detects_expiry() {
        if !crate::infra::platform::IS_LINUX {
            return;
        }
        let (_svc, io) = SocketIo::new_svc();
        let manager = ScreenManager::new(io);
        manager.set_input(Some(InputBackend::Fake(Arc::new(Ok(())))));
        manager.update_status(|s| {
            s.streaming = true;
            s.control_available = true;
        });
        manager.wake_display().await.unwrap();
        manager.set_input(Some(InputBackend::Fake(Arc::new(Err(
            "NotifyPointerMotionAbsolute: org.freedesktop.DBus.Error.AccessDenied: Invalid session"
                .into(),
        )))));
        let err = manager.wake_display().await.unwrap_err();
        assert!(err.contains(INPUT_SESSION_EXPIRED));
        let st = manager.status();
        assert!(st.streaming && !st.control_available);
        assert_eq!(st.control_error, INPUT_SESSION_EXPIRED);
    }

    #[tokio::test]
    async fn execute_input_batch_expires_control_without_stopping_stream_or_reopening_portal() {
        let (_svc, io) = SocketIo::new_svc();
        let manager = ScreenManager::new(io);
        let before = manager.start_gen.load(Ordering::SeqCst);
        manager.set_input(Some(InputBackend::Fake(Arc::new(Err(
            "NotifyKeyboardKeysym: Invalid session (secret-key)".into(),
        )))));
        manager.controllers.lock().unwrap().insert("other".into());
        manager.update_status(|s| {
            s.streaming = true;
            s.control_available = true;
        });
        let event = TimedInputEvent {
            event: input::RemoteInputEvent::Text {
                text: "secret-key".into(),
            },
            delay_ms: 0,
        };
        for _ in 0..2 {
            let err = manager
                .execute_input_batch("client", true, vec![event.clone()], false)
                .await
                .unwrap_err();
            assert_eq!(err, INPUT_SESSION_EXPIRED);
        }
        let st = manager.status();
        assert!(st.streaming && !st.control_available);
        assert_eq!(st.control_error, INPUT_SESSION_EXPIRED);
        assert!(manager.input.read().unwrap().is_none());
        assert!(manager.controllers.lock().unwrap().is_empty());
        assert_eq!(manager.start_gen.load(Ordering::SeqCst), before);
    }

    #[tokio::test]
    async fn stale_and_transient_errors_do_not_disable_current_control() {
        let (_svc, io) = SocketIo::new_svc();
        let manager = ScreenManager::new(io);
        let old = InputBackend::Fake(Arc::new(Err("Invalid session".into())));
        manager.set_input(Some(InputBackend::Fake(Arc::new(Err(
            "NotifyKeyboardKeycode: Timeout (secret-key)".into(),
        )))));
        manager.update_status(|s| s.control_available = true);
        manager.expire_input_session(&old).await;
        let err = manager
            .send_input(
                "client",
                input::RemoteInputEvent::KeyUp {
                    key: "secret-key".into(),
                },
            )
            .await
            .unwrap_err();
        assert!(!err.contains("secret-key"));
        assert!(manager.status().control_available);
        assert!(manager.status().control_error.is_empty());
        assert!(manager.input.read().unwrap().is_some());
    }

    #[derive(Debug)]
    struct FakePortal {
        id: &'static str,
        dropped: Arc<AtomicBool>,
    }

    impl Drop for FakePortal {
        fn drop(&mut self) {
            self.dropped.store(true, Ordering::SeqCst);
        }
    }

    fn make_fake_monitor(
        id: &'static str,
        stream_nodes: &[u32],
    ) -> (
        MonitorSession<FakePortal>,
        std::os::unix::net::UnixStream,
        Arc<AtomicBool>,
    ) {
        use std::os::unix::net::UnixStream;
        let (remote, peer) = UnixStream::pair().unwrap();
        let dropped = Arc::new(AtomicBool::new(false));
        let portal_streams = stream_nodes
            .iter()
            .enumerate()
            .map(|(i, &node_id)| portal::PortalStreamInfo {
                node_id,
                size: Some((1920, 1080)),
                id: format!("DP-{i}"),
            })
            .collect();
        let session = MonitorSession {
            portal: FakePortal {
                id,
                dropped: dropped.clone(),
            },
            portal_fd: remote.into(),
            portal_streams,
            cached_screens: vec![None; stream_nodes.len()],
            input: None,
            control_error: String::new(),
        };
        (session, peer, dropped)
    }

    #[test]
    fn choose_restore_screen_prefers_previous_then_preferred_then_zero() {
        assert_eq!(choose_restore_screen(Some(0), 0, 0), None);
        assert_eq!(choose_restore_screen(Some(1), 0, 2), Some(1));
        assert_eq!(choose_restore_screen(None, 1, 2), Some(1));
        assert_eq!(choose_restore_screen(Some(4), 1, 2), Some(1));
        assert_eq!(choose_restore_screen(Some(4), 9, 2), Some(0));
        assert_eq!(choose_restore_screen(None, 9, 2), Some(0));
    }

    #[tokio::test]
    async fn failed_window_select_restores_parked_monitor_without_reapproval() {
        use std::io::{Read, Write};
        use std::os::unix::net::UnixStream;

        let (_svc, io) = SocketIo::new_svc();
        let manager = ScreenManager::new(io);
        let (session, mut peer, dropped) = make_fake_monitor("approved-1", &[42, 99]);
        let parked_slot = Mutex::new(Some(session));
        let before_gen = manager.start_gen.load(Ordering::SeqCst);

        // Mô phỏng chọn cửa sổ lỗi sau khi đã park màn #1: tự dựng lại đúng màn #1 từ phiên đã duyệt.
        let outcome = manager
            .try_restore_parked_monitor(&parked_slot, Some(1), |monitor, idx, fd| async move {
                assert_eq!(idx, 1);
                assert_eq!(monitor.portal.id, "approved-1");
                assert_eq!(monitor.portal_streams[idx].node_id, 99);
                Ok((monitor, fd))
            })
            .await;

        let WindowFailRecovery::Restored {
            index,
            run: (restored_monitor, restored_fd),
        } = outcome
        else {
            panic!("Kỳ vọng dựng lại được phiên màn hình từ parked_monitor");
        };
        assert_eq!(index, 1);
        assert!(!dropped.load(Ordering::SeqCst));
        assert_eq!(manager.start_gen.load(Ordering::SeqCst), before_gen);
        assert!(parked_slot.lock().unwrap().is_none());

        // PipeWire fd nhân bản vẫn sống
        peer.write_all(b"R").unwrap();
        let mut buf = [0u8; 1];
        UnixStream::from(restored_fd).read_exact(&mut buf).unwrap();
        assert_eq!(&buf, b"R");

        // Sau đó đổi sang màn #0 không phải duyệt lại portal
        let mut current = Some(restored_monitor);
        let mut parked = None;
        let next_fd = manager
            .prepare_linux_switch(&mut current, &mut parked, Some(1), 0)
            .unwrap()
            .unwrap();
        assert_eq!(manager.start_gen.load(Ordering::SeqCst), before_gen);
        assert!(!dropped.load(Ordering::SeqCst));
        peer.write_all(b"S").unwrap();
        UnixStream::from(next_fd).read_exact(&mut buf).unwrap();
        assert_eq!(&buf, b"S");
    }

    #[tokio::test]
    async fn failed_window_select_and_failed_restore_keeps_parked_monitor_for_later_switch() {
        use std::io::{Read, Write};
        use std::os::unix::net::UnixStream;

        let (_svc, io) = SocketIo::new_svc();
        let manager = ScreenManager::new(io);
        let (session, mut peer, dropped) = make_fake_monitor("approved-2", &[10, 20]);
        let parked_slot = Mutex::new(Some(session));
        let before_gen = manager.start_gen.load(Ordering::SeqCst);

        // Cả chọn cửa sổ và dựng lại màn hình đều lỗi: VẪN giữ nguyên parked_monitor (không đóng portal).
        let outcome = manager
            .try_restore_parked_monitor::<_, (), _, _>(
                &parked_slot,
                Some(1),
                |monitor, idx, _fd| async move {
                    assert_eq!(idx, 1);
                    Err((monitor, "Pipeline tạm thời không dựng được".into()))
                },
            )
            .await;

        assert!(matches!(
            outcome,
            WindowFailRecovery::RestoreFailedKeptParked(ref msg)
                if msg == "Pipeline tạm thời không dựng được"
        ));
        assert!(
            !dropped.load(Ordering::SeqCst),
            "Không được đóng/huỷ phiên portal đã duyệt khi dựng lại thất bại"
        );
        assert!(
            parked_slot.lock().unwrap().is_some(),
            "Phiên đã duyệt phải vẫn nằm trong parked_monitor"
        );
        assert_eq!(manager.start_gen.load(Ordering::SeqCst), before_gen);

        // Chọn sai chỉ số màn hình khi đang giữ parked cũng không làm mất phiên
        let mut current = None;
        {
            let mut parked = parked_slot.lock().unwrap();
            assert!(manager
                .prepare_linux_switch(&mut current, &mut parked, None, 5)
                .is_err());
            assert!(parked.is_some());
        }
        assert!(!dropped.load(Ordering::SeqCst));

        // Sau đó người dùng bấm "Toàn màn hình" (chọn màn #0): dùng lại đúng phiên đã duyệt, không mở portal
        let fd = {
            let mut parked = parked_slot.lock().unwrap();
            manager
                .prepare_linux_switch(&mut current, &mut parked, None, 0)
                .unwrap()
                .unwrap()
        };
        assert!(parked_slot.lock().unwrap().is_none());
        assert_eq!(current.as_ref().unwrap().portal.id, "approved-2");
        assert!(!dropped.load(Ordering::SeqCst));
        assert_eq!(manager.start_gen.load(Ordering::SeqCst), before_gen);
        peer.write_all(b"K").unwrap();
        let mut buf = [0u8; 1];
        UnixStream::from(fd).read_exact(&mut buf).unwrap();
        assert_eq!(&buf, b"K");
    }

    #[tokio::test]
    async fn failed_window_select_from_window_mode_uses_valid_preferred_screen() {
        let (_svc, io) = SocketIo::new_svc();
        let manager = ScreenManager::new(io);
        manager.remember_screen(1);

        let (session, _peer, dropped) = make_fake_monitor("approved-3", &[7, 8]);
        let parked_slot = Mutex::new(Some(session));

        // Đang ở cửa sổ A chuyển sang cửa sổ B lỗi -> prev_screen = None -> dùng preferred_screen (1)
        let outcome = manager
            .try_restore_parked_monitor(&parked_slot, None, |monitor, idx, _fd| async move {
                Ok((monitor, idx))
            })
            .await;
        match outcome {
            WindowFailRecovery::Restored {
                index,
                run: (monitor, launched_idx),
            } => {
                assert_eq!(index, 1);
                assert_eq!(launched_idx, 1);
                assert_eq!(monitor.portal.id, "approved-3");
                assert!(!dropped.load(Ordering::SeqCst));
            }
            WindowFailRecovery::NoParkedSession => panic!("Kỳ vọng dựng lại từ parked_monitor"),
            WindowFailRecovery::RestoreFailedKeptParked(err) => {
                panic!("Dựng lại thất bại bất ngờ: {err}")
            }
        }

        // Không có parked_monitor -> NoParkedSession
        let empty_slot: Mutex<Option<MonitorSession<FakePortal>>> = Mutex::new(None);
        let empty = manager
            .try_restore_parked_monitor(&empty_slot, Some(0), |monitor, _idx, _fd| async move {
                Ok((monitor, ()))
            })
            .await;
        assert!(matches!(empty, WindowFailRecovery::NoParkedSession));
    }
}
