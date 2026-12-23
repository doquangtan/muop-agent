//! `ScreenManager` quay một cửa sổ: chọn, dựng lại khi đổi cỡ, dừng khi cửa sổ đóng.

use super::{crop_for, linux, mac, pipeline_args, ActiveWindow, WindowError, WindowInfo};
use crate::screen::{
    capture, end_running, mac as screen_mac, mac_input, viewer_url, wait_first_frame, InputBackend,
    Running, ScreenManager, ScreenStatus,
};
use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::time::Duration;
use tokio::task::JoinHandle;

/// Chờ yên rồi mới dựng lại khi cửa sổ đang được kéo giãn
const RESIZE_DEBOUNCE: Duration = Duration::from_millis(400);

pub(in crate::screen) const WINDOW_CLOSED_MSG: &str = "Cửa sổ đã đóng";

/// Tài nguyên riêng của chế độ quay cửa sổ, nằm trong `Running`
pub(in crate::screen) struct WindowRun {
    pub info: WindowInfo,
    /// Phiên Mutter (Linux)
    pub mutter: Option<Arc<linux::MutterSession>>,
    /// Task theo dõi đóng/đổi cỡ (Linux)
    pub watcher: Option<JoinHandle<()>>,
}

impl WindowRun {
    pub(in crate::screen) async fn close(self) {
        if let Some(w) = self.watcher {
            w.abort();
        }
        if let Some(m) = self.mutter {
            m.close().await;
        }
    }
}

type SelectFuture =
    std::pin::Pin<Box<dyn std::future::Future<Output = Result<ScreenStatus, String>> + Send>>;

impl ScreenManager {
    /// `select_window` đã xoá kiểu future: `window_capture_ended` và watcher gọi lại chính nó
    /// (qua task đọc khung) nên không có bước này thì trình biên dịch báo vòng lặp kiểu.
    fn select_window_boxed(self: Arc<Self>, id: u64) -> SelectFuture {
        Box::pin(async move { self.select_window(id).await })
    }

    /// Danh sách cửa sổ có thể quay
    pub async fn list_windows(&self) -> Result<Vec<WindowInfo>, WindowError> {
        super::list_windows().await
    }

    /// Chuyển sang quay riêng cửa sổ `id`: dừng nguồn đang chạy rồi mở nguồn cửa sổ.
    pub async fn select_window(self: &Arc<Self>, id: u64) -> Result<ScreenStatus, String> {
        if self.is_active() {
            self.stop().await;
        }
        self.update_status(|s| {
            s.starting = true;
            s.error.clear();
            s.control_error.clear();
        });
        let result = if crate::infra::platform::IS_MACOS {
            self.start_window_mac(id).await
        } else if crate::infra::platform::IS_LINUX {
            self.start_window_linux(id).await
        } else {
            Err("Hệ điều hành này chưa hỗ trợ quay riêng một cửa sổ".to_string())
        };
        match result {
            Ok(()) => Ok(self.status()),
            Err(e) => {
                tracing::warn!("📺 Không quay được cửa sổ {id}: {e}");
                self.update_status(|s| {
                    s.starting = false;
                    s.streaming = false;
                    s.error = e.clone();
                    s.source = "monitor".into();
                    s.active_window = None;
                });
                Err(e)
            }
        }
    }

    async fn start_window_linux(self: &Arc<Self>, id: u64) -> Result<(), String> {
        let mut guard = self.running.lock().await;
        if guard.is_some() {
            return Err("Luồng màn hình đang chạy, hãy thử lại".into());
        }
        let windows = linux::list().await.map_err(|e| e.message)?;
        let win = windows
            .into_iter()
            .find(|w| w.id == id)
            .ok_or("Không tìm thấy cửa sổ (có thể đã đóng)")?;
        // Đưa lên trước (và bỏ thu nhỏ) để vừa có khung hình vừa nhận chuột đúng chỗ
        linux::activate(id).await;

        let session = Arc::new(linux::MutterSession::open(&win).await?);
        let prepared = async {
            let (sw, sh) = linux::probe_stream_size(session.node_id).await?;
            let crop = crop_for(&win, sw, sh)?;
            let (out_w, out_h) = capture::output_size(crop.w, crop.h);
            let args = pipeline_args(session.node_id, crop, out_w, out_h);
            let (child, stdout) = capture::spawn(args, None)?;
            Ok::<_, String>((child, stdout, out_w, out_h))
        }
        .await;
        let (mut child, stdout, out_w, out_h) = match prepared {
            Ok(v) => v,
            Err(e) => {
                session.close().await;
                return Err(e);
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
        if let Err(reason) = wait_first_frame(&mut child, &self.frames).await {
            let _ = child.start_kill();
            let _ = child.wait().await;
            reader.abort();
            self.frames.clear();
            self.tiles.clear();
            session.close().await;
            return Err(reason);
        }

        let watcher = match linux::watch(id).await {
            Ok(rx) => Some(self.spawn_window_watcher(id, generation, rx)),
            Err(e) => {
                tracing::warn!("📺 Không theo dõi được đóng/đổi cỡ cửa sổ: {e}");
                None
            }
        };
        let control = session.control_available();
        if control {
            self.set_input(Some(InputBackend::Window(session.clone())));
        } else {
            self.set_input(None);
        }
        let active = ActiveWindow::from(&win);
        *guard = Some(Running {
            generation,
            child,
            reader,
            portal: None,
            portal_fd: None,
            portal_streams: Vec::new(),
            cached_screens: Vec::new(),
            mac_screens: Vec::new(),
            active_screen: 0,
            window: Some(WindowRun {
                info: win,
                mutter: Some(session),
                watcher,
            }),
        });
        drop(guard);
        let url = viewer_url();
        self.update_status(|s| {
            s.starting = false;
            s.streaming = true;
            s.error.clear();
            s.width = out_w;
            s.height = out_h;
            s.fps = capture::MAX_FPS;
            s.viewer_url = url.clone();
            s.control_available = control;
            s.control_error = if control {
                String::new()
            } else {
                "Mutter không cho điều khiển cửa sổ này, chỉ xem được".into()
            };
            s.source = "window".into();
            s.active_window = Some(active.clone());
            s.screens.clear();
        });
        tracing::info!(
            "📺 Bắt đầu quay cửa sổ \"{}\" ({}) {out_w}x{out_h} (điều khiển: {control})",
            active.title,
            active.app
        );
        Ok(())
    }

    async fn start_window_mac(self: &Arc<Self>, id: u64) -> Result<(), String> {
        let mut guard = self.running.lock().await;
        if guard.is_some() {
            return Err("Luồng màn hình đang chạy, hãy thử lại".into());
        }
        if !screen_mac::screen_access_granted() {
            screen_mac::request_screen_access();
            screen_mac::open_screen_recording_settings();
            return Err(screen_mac::PERMISSION_MSG.into());
        }
        let win = mac::list()
            .await
            .map_err(|e| e.message)?
            .into_iter()
            .find(|w| w.id == id)
            .ok_or("Không tìm thấy cửa sổ (có thể đã đóng)")?;

        let ctrl = Arc::new(mac_input::MacInputController::new());
        let bounds_target = ctrl.clone();
        let (mut child, stdout, frame_w, frame_h) = mac::start(
            id,
            capture::MAX_WIDTH,
            capture::TARGET_HEIGHT,
            capture::MAX_FPS,
            move |b| bounds_target.set_window_bounds(Some(b)),
        )
        .await?;
        ctrl.set_window_bounds(Some((
            win.x as f64,
            win.y as f64,
            win.w as f64,
            win.h as f64,
        )));

        let generation = self.generation.fetch_add(1, Ordering::Relaxed) + 1;
        let manager = self.clone();
        let frames = self.frames.clone();
        let tiles = self.tiles.clone();
        let reader = tokio::spawn(async move {
            capture::read_raw_frames(stdout, frame_w, frame_h, tiles, frames).await;
            manager.capture_ended(generation).await;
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
            self.set_input(Some(InputBackend::Mac(ctrl)));
        } else {
            self.set_input(None);
        }
        let active = ActiveWindow::from(&win);
        *guard = Some(Running {
            generation,
            child,
            reader,
            portal: None,
            portal_fd: None,
            portal_streams: Vec::new(),
            cached_screens: Vec::new(),
            mac_screens: Vec::new(),
            active_screen: 0,
            window: Some(WindowRun {
                info: win,
                mutter: None,
                watcher: None,
            }),
        });
        drop(guard);
        let url = viewer_url();
        self.update_status(|s| {
            s.starting = false;
            s.streaming = true;
            s.error.clear();
            s.width = frame_w;
            s.height = frame_h;
            s.fps = capture::MAX_FPS;
            s.viewer_url = url.clone();
            s.control_available = control;
            s.control_error = if control {
                String::new()
            } else {
                mac_input::ACCESSIBILITY_MSG.into()
            };
            s.source = "window".into();
            s.active_window = Some(active.clone());
            s.screens.clear();
        });
        tracing::info!(
            "📺 Bắt đầu quay cửa sổ \"{}\" ({}) {frame_w}x{frame_h} (điều khiển: {control})",
            active.title,
            active.app
        );
        Ok(())
    }

    /// Task theo dõi tín hiệu của extension: cửa sổ đóng thì dừng, đổi cỡ thì dựng lại sau khi yên 400 ms.
    fn spawn_window_watcher(
        self: &Arc<Self>,
        id: u64,
        generation: u64,
        mut rx: tokio::sync::mpsc::Receiver<linux::WindowEvent>,
    ) -> JoinHandle<()> {
        let manager = self.clone();
        tokio::spawn(async move {
            while let Some(ev) = rx.recv().await {
                match ev {
                    linux::WindowEvent::Closed => {
                        manager
                            .end_window_run(generation, WINDOW_CLOSED_MSG.to_string())
                            .await;
                        return;
                    }
                    linux::WindowEvent::Resized(..) => loop {
                        match tokio::time::timeout(RESIZE_DEBOUNCE, rx.recv()).await {
                            Ok(Some(linux::WindowEvent::Resized(..))) => continue,
                            Ok(Some(linux::WindowEvent::Closed)) => {
                                manager
                                    .end_window_run(generation, WINDOW_CLOSED_MSG.to_string())
                                    .await;
                                return;
                            }
                            Ok(None) => return,
                            Err(_) => {
                                // Task riêng: `select_window` dừng run hiện tại (và huỷ watcher này)
                                manager.clone().spawn_reselect(id, generation);
                                return;
                            }
                        }
                    },
                }
            }
        })
    }

    /// Dựng lại luồng cửa sổ (đổi cỡ) nếu run `generation` vẫn là run hiện tại
    pub(in crate::screen) fn spawn_reselect(self: Arc<Self>, id: u64, generation: u64) {
        tokio::spawn(async move {
            let same = self
                .running
                .lock()
                .await
                .as_ref()
                .is_some_and(|r| r.generation == generation);
            if !same {
                return;
            }
            tracing::info!("📺 Cửa sổ {id} đổi kích thước, dựng lại luồng quay");
            let _ = self.select_window_boxed(id).await;
        });
    }

    /// Kết thúc run cửa sổ `generation` kèm thông báo; không làm gì nếu run đã đổi.
    pub(in crate::screen) async fn end_window_run(&self, generation: u64, message: String) {
        let mut guard = self.running.lock().await;
        if !guard.as_ref().is_some_and(|r| r.generation == generation) {
            return;
        }
        let r = guard.take();
        drop(guard);
        self.set_input(None);
        if let Ok(mut set) = self.controllers.lock() {
            set.clear();
        }
        self.frames.clear();
        self.tiles.clear();
        self.update_status(|s| {
            s.streaming = false;
            s.starting = false;
            s.viewer_url.clear();
            s.control_available = false;
            s.control_error.clear();
            s.screens.clear();
            s.error = message.clone();
        });
        if let Some(r) = r {
            // Task riêng: có thể đang chạy trong chính watcher/reader mà `end_running` sẽ huỷ
            tokio::spawn(end_running(r));
        }
    }

    /// Pipeline của run cửa sổ kết thúc (`capture_ended` gọi vào). Quyết định đây là đổi cỡ, đóng hay lỗi.
    pub(in crate::screen) async fn window_capture_ended(self: &Arc<Self>, mut r: Running) {
        let generation = r.generation;
        let id = r.window.as_ref().map(|w| w.info.id).unwrap_or(0);
        let reason = if crate::infra::platform::IS_MACOS {
            let code = tokio::time::timeout(Duration::from_secs(2), r.child.wait())
                .await
                .ok()
                .and_then(|s| s.ok())
                .and_then(|s| s.code());
            mac::end_reason(code)
        } else if linux::list()
            .await
            .map(|l| l.iter().all(|w| w.id != id))
            .unwrap_or(false)
        {
            mac::EndReason::Closed
        } else {
            mac::EndReason::Other
        };
        self.set_input(None);
        if let Ok(mut set) = self.controllers.lock() {
            set.clear();
        }
        match reason {
            mac::EndReason::Resized => {
                // Giữ trạng thái "đang chuyển"; dựng lại bằng task riêng
                self.frames.clear();
                self.tiles.clear();
                tokio::spawn(end_running(r));
                let manager = self.clone();
                tokio::spawn(async move {
                    let _ = manager.select_window_boxed(id).await;
                });
            }
            other => {
                self.frames.clear();
                self.tiles.clear();
                let message = if other == mac::EndReason::Closed {
                    WINDOW_CLOSED_MSG.to_string()
                } else {
                    "Luồng quay cửa sổ đã dừng bất ngờ".to_string()
                };
                self.update_status(|s| {
                    s.streaming = false;
                    s.viewer_url.clear();
                    s.control_available = false;
                    s.control_error.clear();
                    s.screens.clear();
                    s.error = message.clone();
                });
                tokio::spawn(end_running(r));
            }
        }
        tracing::info!("📺 Run cửa sổ {generation} đã kết thúc ({reason:?})");
    }
}
