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
pub mod window;

use crate::desktop::{ledger, policy, policy::PointerPolicy};
use serde::Serialize;
use socketioxide::SocketIo;
use std::collections::HashSet;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::Duration;
use tokio::process::Child;
use tokio::runtime::Handle;
use tokio::sync::{watch, Mutex as AsyncMutex, Notify};
use tokio::task::JoinHandle;

/// Chờ portal/desktop sẵn sàng sau khi tray đăng ký (lúc boot, phiên đồ hoạ có thể chưa xong)
const AUTOSTART_DELAY: Duration = Duration::from_secs(5);
/// Số lần thử tự bật; lỗi do người dùng huỷ hộp thoại thì không thử lại
const AUTOSTART_ATTEMPTS: u32 = 3;
const AUTOSTART_RETRY_EVERY: Duration = Duration::from_secs(15);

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
}

type CachedScreenRgb = (u16, u16, Arc<Vec<u8>>);

/// Một phiên đang chạy: tiến trình chụp, task đọc khung và bộ đệm khung từng màn hình để đổi nhanh
/// kể cả khi màn hình đích đang đứng yên (0 FPS trên Wayland).
struct Running {
    generation: u64,
    child: Child,
    reader: JoinHandle<()>,
    /// Phiên portal (Linux). macOS không dùng portal nên là `None`.
    portal: Option<Arc<portal::PortalSession>>,
    /// Bản giữ `OwnedFd` của PipeWire remote (Linux) để đổi giữa các màn hình mà không mở lại hộp thoại
    portal_fd: Option<std::os::unix::io::OwnedFd>,
    portal_streams: Vec<portal::PortalStreamInfo>,
    cached_screens: Vec<Option<CachedScreenRgb>>,
    mac_screens: Vec<mac::MacScreenDevice>,
    active_screen: usize,
    /// Có giá trị khi đang quay riêng một cửa sổ
    window: Option<window::manager::WindowRun>,
}

pub struct ScreenManager {
    /// Socket.IO: dùng để phát trạng thái quay màn hình
    io: SocketIo,
    /// Runtime của Tokio, để gọi từ thread của tray (không nằm trong runtime)
    rt: Option<Handle>,
    status: Mutex<ScreenStatus>,
    running: AsyncMutex<Option<Running>>,
    input: RwLock<Option<InputBackend>>,
    controllers: Mutex<HashSet<String>>,
    preferred_screen: Mutex<usize>,
    /// macOS: các màn hình được cấp trong tray (chỉ số trong danh sách avfoundation). `None` = tất cả.
    mac_granted: Mutex<Option<Vec<usize>>>,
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
            input: RwLock::new(None),
            controllers: Mutex::new(HashSet::new()),
            preferred_screen: Mutex::new(0),
            mac_granted: Mutex::new(None),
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

    /// Gọi một lần khi server khởi động: dọn tiến trình quay màn hình còn sót (Linux)
    /// hoặc yêu cầu quyền Ghi màn hình (macOS).
    pub fn init(self: &Arc<Self>) {
        if crate::infra::platform::IS_LINUX {
            capture::kill_orphan_captures();
        }
        if crate::infra::platform::IS_MACOS {
            self.start_mac_permissions();
            // Máy chủ vừa được khởi động lại do luồng quay lỗi (xem `start_mac`): bật lại quay
            if mac::take_resume_request() {
                if let Some(rt) = self.rt.clone() {
                    let this = self.clone();
                    rt.spawn(async move {
                        tokio::time::sleep(Duration::from_secs(3)).await;
                        tracing::info!("📺 Tự bật lại quay màn hình sau khi máy chủ khởi động lại");
                        this.start().await;
                    });
                }
            }
        }
    }

    pub fn status(&self) -> ScreenStatus {
        self.status.lock().map(|s| s.clone()).unwrap_or_default()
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
        if let Ok(mut s) = self.status.lock() {
            f(&mut s);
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
        self.reset_source_to_monitor();
        if crate::infra::platform::IS_MACOS {
            self.start_mac().await;
        } else {
            self.start_portal(true).await;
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
        if current.streaming {
            self.stop().await;
        }
        tracing::info!("📺 Bật quyền điều khiển màn hình qua portal");
        self.start_portal(true).await;
        self.status()
    }

    async fn start_initial(self: &Arc<Self>, with_control: bool) -> ScreenStatus {
        if crate::infra::platform::IS_MACOS {
            if !self.is_active() {
                self.start_mac().await;
            }
            if with_control && !self.status().control_available {
                return self.enable_control().await;
            }
            return self.status();
        }
        if with_control {
            return self.enable_control().await;
        }
        if !self.is_active() {
            self.start_portal(false).await;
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
        if let Some(idx) = screen_index {
            if let Ok(mut pref) = self.preferred_screen.lock() {
                *pref = idx;
            }
        }
        if reselect && !crate::infra::platform::IS_MACOS {
            tracing::info!("📺 Yêu cầu mở lại hộp thoại chọn màn hình (reselect=true, with_control={with_control})");
            if self.is_active() {
                self.stop().await;
            }
            self.start_portal_with_restore(with_control, None).await;
            return self.status();
        }
        let current = self.status();
        if current.source == "window" && screen_index.is_some() {
            // Chọn lại một màn hình: rời chế độ cửa sổ
            if let Some(idx) = screen_index {
                return match self.select_screen(idx).await {
                    Ok(st) => st,
                    Err(e) => {
                        self.update_status(|s| s.error = e.clone());
                        self.status()
                    }
                };
            }
        }
        if current.streaming && (!with_control || current.control_available) {
            if let Some(idx) = screen_index {
                if idx != current.active_screen && idx < current.screens.len() {
                    if let Ok(updated) = self.select_screen(idx).await {
                        return updated;
                    }
                }
            }
            return current;
        }
        self.start_initial(with_control).await
    }

    /// Chuyển sang màn hình có chỉ số `index` (`0`-based). Nếu đang quay thì đổi luồng trực tiếp (trên Linux
    /// dùng lại chính phiên portal đang mở nên không hỏi lại hộp thoại hệ thống).
    pub async fn select_screen(self: &Arc<Self>, index: usize) -> Result<ScreenStatus, String> {
        if let Ok(mut pref) = self.preferred_screen.lock() {
            *pref = index;
        }
        if self.status().source == "window" {
            // Đang quay một cửa sổ: dừng rồi mở lại như lần đầu
            self.stop().await;
            self.reset_source_to_monitor();
        }
        if !self.is_active() {
            let st = self.start_initial(true).await;
            if !st.streaming {
                return Err(if st.error.is_empty() {
                    "Không bật được luồng màn hình".to_string()
                } else {
                    st.error
                });
            }
            if !st.screens.is_empty() && index >= st.screens.len() {
                return Err(format!(
                    "Chỉ số màn hình {index} không hợp lệ (hiện có {} màn hình)",
                    st.screens.len()
                ));
            }
            return Ok(st);
        }

        let mut guard = self.running.lock().await;
        let Some(ref mut r) = *guard else {
            drop(guard);
            return Err("Luồng màn hình chưa sẵn sàng".to_string());
        };
        if crate::infra::platform::IS_MACOS {
            if index >= r.mac_screens.len() {
                return Err(format!(
                    "Chỉ số màn hình {index} không hợp lệ (hiện có {} màn hình)",
                    r.mac_screens.len()
                ));
            }
            let granted = self.mac_granted_snapshot();
            if granted.as_ref().is_some_and(|g| !g.contains(&index)) {
                return Err(format!(
                    "Màn hình {index} chưa được cấp. Chọn màn hình quay trong menu bar (📺 Chọn màn hình quay)."
                ));
            }
            if index == r.active_screen {
                return Ok(self.status());
            }
            let new_gen = self.generation.fetch_add(1, Ordering::Relaxed) + 1;
            r.generation = new_gen;
            let _ = r.child.start_kill();
            let _ = r.child.wait().await;
            r.reader.abort();
            self.frames.clear();
            self.tiles.clear();

            let (mut child, stdout, frame_w, frame_h, chosen, screens) =
                mac::start_screen(index, granted.as_deref()).await?;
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
            let target_display = screens.get(chosen).map(|s| s.display_id).unwrap_or(0);
            if let Ok(g) = self.input.read() {
                if let Some(InputBackend::Mac(ctrl)) = g.as_ref() {
                    ctrl.set_display_id(target_display);
                }
            }
            let screen_infos = mac_screen_infos(&screens, chosen, granted.as_deref());
            r.child = child;
            r.reader = reader;
            r.mac_screens = screens;
            r.active_screen = chosen;
            drop(guard);
            self.update_status(|s| {
                s.width = frame_w;
                s.height = frame_h;
                s.active_screen = chosen;
                s.screens = screen_infos;
            });
            return Ok(self.status());
        }

        if index >= r.portal_streams.len() {
            return Err(format!(
                "Chỉ số màn hình {index} không hợp lệ (hiện có {} màn hình trong phiên portal; gọi screen_start với reselect=true để chọn thêm màn hình)",
                r.portal_streams.len()
            ));
        }
        if index == r.active_screen {
            return Ok(self.status());
        }
        let target = r.portal_streams[index].clone();
        let Some(ref fd_owner) = r.portal_fd else {
            return Err("Phiên portal không còn PipeWire fd để đổi màn hình".to_string());
        };
        let cloned_fd = fd_owner
            .try_clone()
            .map_err(|e| format!("Không nhân bản được PipeWire fd: {e}"))?;

        // Lưu khung hiện tại của màn hình cũ trước khi xóa cache để lần sau quay lại hiển thị ngay
        if let Some(snap) = self.tiles.snapshot_latest() {
            if let Some(slot) = r.cached_screens.get_mut(r.active_screen) {
                *slot = Some(snap);
            }
        }

        // Tăng generation trước khi tắt pipeline cũ để `capture_ended` và worker cũ không ghi đè TileHub mới
        let new_gen = self.generation.fetch_add(1, Ordering::Relaxed) + 1;
        r.generation = new_gen;
        let _ = r.child.start_kill();
        let _ = r.child.wait().await;
        r.reader.abort();
        self.frames.clear();
        self.tiles.clear();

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
            manager.capture_ended(new_gen).await;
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
            if let Some((cw, ch, rgb)) = r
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
            if let Some(slot) = r.cached_screens.get_mut(index) {
                *slot = Some(snap);
            }
        }
        if let Some(ref portal) = r.portal {
            portal.set_active_stream(target.node_id, target.size);
        }
        let screen_infos = portal_screen_infos(&r.portal_streams, index);
        r.child = child;
        r.reader = reader;
        r.active_screen = index;
        drop(guard);
        self.update_status(|s| {
            s.width = out_w;
            s.height = out_h;
            s.active_screen = index;
            s.screens = screen_infos;
        });
        tracing::info!("📺 Đã chuyển sang màn hình #{index} ({out_w}x{out_h})");
        Ok(self.status())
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
                let _ = self
                    .send_input(controller_id, input::RemoteInputEvent::ReleaseAll)
                    .await;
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
        let backend = self
            .input
            .read()
            .ok()
            .and_then(|g| g.clone())
            .ok_or_else(|| "Điều khiển từ xa chưa sẵn sàng trên máy chủ".to_string())?;
        if let Ok(mut set) = self.controllers.lock() {
            if matches!(event, input::RemoteInputEvent::ReleaseAll) {
                set.remove(socket_id);
            } else {
                set.insert(socket_id.to_string());
            }
        }
        match backend {
            InputBackend::Linux(portal) => portal.send_input(event).await,
            InputBackend::Mac(mac_ctrl) => mac_ctrl.send_input(event),
            InputBackend::Window(session) => session.send_input(event).await,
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
            let _ = match backend {
                InputBackend::Linux(portal) => {
                    portal.send_input(input::RemoteInputEvent::ReleaseAll).await
                }
                InputBackend::Mac(mac_ctrl) => {
                    mac_ctrl.send_input(input::RemoteInputEvent::ReleaseAll)
                }
                InputBackend::Window(session) => {
                    session
                        .send_input(input::RemoteInputEvent::ReleaseAll)
                        .await
                }
            };
        }
    }

    /// macOS: ffmpeg chụp màn hình và gửi khung JPEG qua stdout; không cần portal.
    async fn start_mac(self: &Arc<Self>) {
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
        let preferred = self.preferred_screen.lock().map(|g| *g).unwrap_or(0);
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

        let screen_infos = mac_screen_infos(&mac_screens, chosen, granted.as_deref());
        let url = viewer_url();
        *guard = Some(Running {
            generation,
            child,
            reader,
            portal: None,
            portal_fd: None,
            portal_streams: Vec::new(),
            cached_screens: Vec::new(),
            mac_screens,
            active_screen: chosen,
            window: None,
        });
        self.update_status(|s| {
            s.starting = false;
            s.streaming = true;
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
    async fn start_portal(self: &Arc<Self>, with_control: bool) {
        let restore = if with_control {
            load_remote_restore_token()
        } else {
            load_restore_token()
        };
        self.start_portal_with_restore(with_control, restore).await;
    }

    async fn start_portal_with_restore(
        self: &Arc<Self>,
        with_control: bool,
        restore: Option<String>,
    ) {
        if self.running.lock().await.is_some() {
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

        capture::kill_orphan_captures();
        let opened =
            match portal::open_cancellable(restore, with_control, Some(cancel_rx), my_gen).await {
                Ok(o) => o,
                Err(e) => {
                    if *self.cancel_tx.borrow() == my_gen {
                        tracing::warn!("Không mở được quay màn hình: {e}");
                        self.update_status(|s| {
                            s.starting = false;
                            s.error = e;
                        });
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
        if let Some(tok) = opened.restore_token.as_deref() {
            if opened.control_enabled {
                save_remote_restore_token(tok);
            } else {
                save_restore_token(tok);
            }
        }

        let chosen = self
            .preferred_screen
            .lock()
            .map(|g| *g)
            .unwrap_or(0)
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
                    self.update_status(|s| {
                        s.starting = false;
                        s.error = format!("Không nhân bản được PipeWire fd: {e}");
                    });
                }
                return;
            }
        };
        let source =
            capture::pipewire_source(std::os::fd::AsRawFd::as_raw_fd(&spawn_fd), target.node_id);
        let args = capture::pipeline_args(&source, out_w, out_h);
        let (mut child, stdout) = match capture::spawn(args, Some(spawn_fd)) {
            Ok(c) => c,
            Err(e) => {
                tracing::warn!("Không chạy được pipeline quay màn hình: {e}");
                opened.session.close().await;
                if *self.cancel_tx.borrow() == my_gen {
                    self.update_status(|s| {
                        s.starting = false;
                        s.error = e;
                    });
                }
                return;
            }
        };

        let generation = self.generation.fetch_add(1, Ordering::Relaxed) + 1;
        let manager = self.clone();
        let frames = self.frames.clone();
        let tiles = self.tiles.clone();
        let reader = tokio::spawn(async move {
            capture::read_raw_frames(stdout, out_w, out_h, tiles, frames).await;
            manager.capture_ended(generation).await;
        });

        // Kiểm tra nhanh: GStreamer chết ngay sau khi chạy (portal từ chối, node sai...)
        tokio::time::sleep(std::time::Duration::from_millis(300)).await;
        if let Ok(Some(_)) = child.try_wait() {
            reader.abort();
            self.frames.clear();
            self.tiles.clear();
            opened.session.close().await;
            if *self.cancel_tx.borrow() == my_gen {
                self.update_status(|s| {
                    s.starting = false;
                    s.error =
                        "Pipeline quay màn hình dừng ngay sau khi bật (xem log server)".into();
                });
            }
            return;
        }

        let mut guard = self.running.lock().await;
        if *self.cancel_tx.borrow() != my_gen || guard.is_some() {
            drop(guard);
            let _ = child.start_kill();
            let _ = child.wait().await;
            reader.abort();
            self.frames.clear();
            self.tiles.clear();
            opened.session.close().await;
            return;
        }

        let control_ok = opened.control_enabled;
        let control_err = opened.control_error;
        if control_ok {
            self.set_input(Some(InputBackend::Linux(opened.session.clone())));
        } else {
            self.set_input(None);
        }

        let screen_infos = portal_screen_infos(&opened.streams, chosen);
        let url = viewer_url();
        *guard = Some(Running {
            generation,
            child,
            reader,
            portal: Some(opened.session),
            portal_fd: Some(opened.fd),
            portal_streams: opened.streams,
            cached_screens,
            mac_screens: Vec::new(),
            active_screen: chosen,
            window: None,
        });
        drop(guard);
        self.update_status(|s| {
            s.starting = false;
            s.streaming = true;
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

    /// Luôn tự bật stream sau khi tray đăng ký nếu đã có restore token (không hiện hộp thoại lúc khởi động).
    /// Ưu tiên token có quyền RemoteDesktop; nếu chỉ có token ScreenCast cũ thì dùng token cũ để không bật hộp thoại bất ngờ.
    pub async fn autostart(self: &Arc<Self>) {
        let with_control = if load_remote_restore_token().is_some() {
            true
        } else if load_restore_token().is_some() {
            false
        } else {
            tracing::info!("📺 Không tự bật quay màn hình: chưa được cấp quyền chia sẻ màn hình");
            return;
        };
        tokio::time::sleep(AUTOSTART_DELAY).await;
        for attempt in 1..=AUTOSTART_ATTEMPTS {
            if self.is_active() {
                return;
            }
            tracing::info!(
                "📺 Tự bật quay màn hình (lần {attempt}/{AUTOSTART_ATTEMPTS}, điều khiển: {with_control})"
            );
            self.start_portal(with_control).await;
            let status = self.status();
            if status.streaming || status.error.contains("Đã hủy") {
                return;
            }
            tokio::time::sleep(AUTOSTART_RETRY_EVERY).await;
        }
        tracing::warn!("📺 Tự bật quay màn hình thất bại sau {AUTOSTART_ATTEMPTS} lần thử");
    }

    /// Dừng pipeline và đóng phiên portal (cũng hủy ngay nếu đang chờ hộp thoại portal).
    pub async fn stop(&self) {
        self.bump_start_gen();
        self.set_input(None);
        if let Ok(mut set) = self.controllers.lock() {
            set.clear();
        }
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
        let running = self.running.lock().await.take();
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
        self.set_input(None);
        if let Ok(mut set) = self.controllers.lock() {
            set.clear();
        }
        self.frames.clear();
        self.tiles.clear();
        if guard.as_ref().is_some_and(|r| r.window.is_some()) {
            // Quay cửa sổ: phân biệt đổi cỡ / cửa sổ đóng / lỗi
            if let Some(r) = guard.take() {
                drop(guard);
                self.window_capture_ended(r).await;
            }
            return;
        }
        if let Some(r) = guard.take() {
            if let Some(portal) = r.portal {
                portal.close().await;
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

async fn end_running(mut r: Running) {
    let _ = r.child.start_kill();
    let _ = r.child.wait().await;
    r.reader.abort();
    if let Some(portal) = r.portal {
        portal.close().await;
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
}
