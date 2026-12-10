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
pub mod portal;
pub mod tiles;

use serde::Serialize;
use socketioxide::SocketIo;
use std::collections::HashSet;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::Duration;
use tokio::process::Child;
use tokio::runtime::Handle;
use tokio::sync::Mutex as AsyncMutex;
use tokio::task::JoinHandle;

/// Chờ portal/desktop sẵn sàng sau khi tray đăng ký (lúc boot, phiên đồ hoạ có thể chưa xong)
const AUTOSTART_DELAY: Duration = Duration::from_secs(5);
/// Số lần thử tự bật; lỗi do người dùng huỷ hộp thoại thì không thử lại
const AUTOSTART_ATTEMPTS: u32 = 3;
const AUTOSTART_RETRY_EVERY: Duration = Duration::from_secs(15);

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
}

#[derive(Clone)]
enum InputBackend {
    Linux(Arc<portal::PortalSession>),
    Mac(Arc<mac_input::MacInputController>),
}

/// Một phiên đang chạy: tiến trình chụp, task đọc khung và phiên portal
struct Running {
    generation: u64,
    child: Child,
    reader: JoinHandle<()>,
    /// Phiên portal (Linux). macOS không dùng portal nên là `None`.
    portal: Option<Arc<portal::PortalSession>>,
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
    generation: AtomicU64,
    /// Khung JPEG mới nhất (tương thích ngược cho client cũ / web)
    frames: Arc<frames::FrameHub>,
    /// Hub cập nhật ô bẩn 1080p (`/api/screen/tiles`)
    tiles: Arc<tiles::TileHub>,
}

impl ScreenManager {
    pub fn new(io: SocketIo) -> Arc<Self> {
        Arc::new(Self {
            io,
            rt: Handle::try_current().ok(),
            status: Mutex::new(ScreenStatus {
                width: 1920,
                height: capture::TARGET_HEIGHT,
                fps: capture::MAX_FPS,
                ..Default::default()
            }),
            running: AsyncMutex::new(None),
            input: RwLock::new(None),
            controllers: Mutex::new(HashSet::new()),
            generation: AtomicU64::new(0),
            frames: frames::FrameHub::new(),
            tiles: tiles::TileHub::new(),
        })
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
            mac::prompt_screen_access_at_startup();
            if !mac::screen_access_granted() {
                self.watch_screen_access();
            }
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

    /// Khi chưa có quyền Ghi màn hình: theo dõi tới khi người dùng cấp quyền rồi tự khởi động lại máy chủ
    /// (macOS hay không cho máy chủ chạy nền nhận quyền mới ngay; "Quit & Reopen" của hệ thống chỉ nhắm
    /// tới helper menu bar, không khởi động lại máy chủ). Chỉ chạy một watcher, tối đa 20 phút.
    fn watch_screen_access(self: &Arc<Self>) {
        static WATCHING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
        if WATCHING.swap(true, Ordering::SeqCst) {
            return;
        }
        let Some(rt) = self.rt.clone() else {
            WATCHING.store(false, Ordering::SeqCst);
            return;
        };
        rt.spawn(async {
            let deadline = tokio::time::Instant::now() + Duration::from_secs(20 * 60);
            while tokio::time::Instant::now() < deadline {
                tokio::time::sleep(Duration::from_secs(5)).await;
                if mac::probe_access_in_child().await {
                    tracing::info!("📺 Đã cấp quyền Ghi màn hình: tự khởi động lại máy chủ");
                    mac::heal_via_launchd("đã cấp quyền Ghi màn hình", true);
                    return;
                }
            }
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
        if crate::infra::platform::IS_MACOS {
            self.start_mac().await;
        } else {
            self.start_portal(true).await;
        }
    }

    /// Yêu cầu bật quyền điều khiển từ xa (khi luồng đang chạy nhưng chưa có quyền, hoặc mở lại cài đặt macOS).
    pub async fn enable_control(self: &Arc<Self>) -> ScreenStatus {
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
        if current.streaming || current.starting {
            self.stop().await;
        }
        self.start_portal(true).await;
        self.status()
    }

    /// Gửi một sự kiện chuột / bàn phím tới màn hình máy chủ.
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
        let (mut child, stdout, frame_w, frame_h) = match mac::start().await {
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
            self.set_input(Some(InputBackend::Mac(Arc::new(
                mac_input::MacInputController::new(),
            ))));
        } else {
            self.set_input(None);
        }

        let url = viewer_url();
        *guard = Some(Running {
            generation,
            child,
            reader,
            portal: None,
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
        });
        tracing::info!(
            "📺 Bắt đầu quay màn hình (macOS) {frame_w}x{frame_h} (điều khiển: {control_ok}) — xem tại: {url}"
        );
    }

    /// Linux: mở phiên portal (`RemoteDesktop` + `ScreenCast` nếu `with_control`) và chạy GStreamer.
    async fn start_portal(self: &Arc<Self>, with_control: bool) {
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

        capture::kill_orphan_captures();
        let restore = if with_control {
            load_remote_restore_token()
        } else {
            load_restore_token()
        };
        let opened = match portal::open(restore, with_control).await {
            Ok(o) => o,
            Err(e) => {
                tracing::warn!("Không mở được quay màn hình: {e}");
                self.update_status(|s| {
                    s.starting = false;
                    s.error = e;
                });
                return;
            }
        };
        if let Some(tok) = opened.restore_token.as_deref() {
            if opened.control_enabled {
                save_remote_restore_token(tok);
            } else {
                save_restore_token(tok);
            }
        }

        let (out_w, out_h) = match opened.source_size {
            Some((w, h)) => capture::output_size(w, h),
            None => capture::output_size(0, 0),
        };
        let source =
            capture::pipewire_source(std::os::fd::AsRawFd::as_raw_fd(&opened.fd), opened.node_id);
        let args = capture::pipeline_args(&source, out_w, out_h);
        let (mut child, stdout) = match capture::spawn(args, Some(opened.fd)) {
            Ok(c) => c,
            Err(e) => {
                tracing::warn!("Không chạy được pipeline quay màn hình: {e}");
                opened.session.close().await;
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
            self.update_status(|s| {
                s.starting = false;
                s.error = "Pipeline quay màn hình dừng ngay sau khi bật (xem log server)".into();
            });
            return;
        }

        let control_ok = opened.control_enabled;
        let control_err = opened.control_error;
        if control_ok {
            self.set_input(Some(InputBackend::Linux(opened.session.clone())));
        } else {
            self.set_input(None);
        }

        let url = viewer_url();
        *guard = Some(Running {
            generation,
            child,
            reader,
            portal: Some(opened.session),
        });
        self.update_status(|s| {
            s.starting = false;
            s.streaming = true;
            s.width = out_w;
            s.height = out_h;
            s.viewer_url = url.clone();
            s.control_available = control_ok;
            s.control_error = control_err;
        });
        tracing::info!(
            "📺 Bắt đầu quay màn hình {out_w}x{out_h} (điều khiển: {control_ok}) — xem tại: {url}"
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

    /// Dừng pipeline và đóng phiên portal
    pub async fn stop(&self) {
        self.set_input(None);
        if let Ok(mut set) = self.controllers.lock() {
            set.clear();
        }
        let running = self.running.lock().await.take();
        self.frames.clear();
        self.tiles.clear();
        if let Some(r) = running {
            end_running(r).await;
            tracing::info!("📺 Đã dừng quay màn hình");
        }
        self.update_status(|s| {
            s.streaming = false;
            s.starting = false;
            s.viewer_url.clear();
            s.control_available = false;
            s.control_error.clear();
        });
    }

    /// Pipeline kết thúc do lỗi hoặc nguồn bị đóng (không phải do người dùng tắt)
    async fn capture_ended(&self, generation: u64) {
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
        if let Some(r) = guard.take() {
            if let Some(portal) = r.portal {
                portal.close().await;
            }
            // Tiến trình đã kết thúc, chỉ cần thu dọn
            drop(r.child);
        }
        drop(guard);
        self.update_status(|s| {
            s.streaming = false;
            s.viewer_url.clear();
            s.control_available = false;
            s.control_error.clear();
            s.error = "Luồng quay màn hình đã dừng bất ngờ".into();
        });
    }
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
            return Err("ffmpeg dừng ngay sau khi bật".into());
        }
        if tokio::time::Instant::now() >= deadline {
            return Err(format!(
                "Không nhận được khung hình từ ffmpeg sau {} giây",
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
