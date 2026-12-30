//! Tiến trình GStreamer: đọc màn hình (PipeWire), scale xuống tối đa 1080p, xuất khung RGB24 thô
//! ra stdout để `tiles::TileDiffer` so sánh từng ô 128×128 và chỉ nén JPEG các ô thực sự thay đổi.

use std::os::fd::{AsRawFd, OwnedFd};
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::Duration;
use tokio::io::AsyncReadExt;
use tokio::process::{Child, ChildStdout, Command};

use super::frames::FrameHub;
use super::tiles::{DiffOutput, TileDiffer, TileHub};

/// Chiều cao khung hình tối đa (1080p sắc nét). Chiều rộng giữ nguyên tỉ lệ, chặn trần 2560px.
pub const TARGET_HEIGHT: u32 = 1080;
pub const MAX_WIDTH: u32 = 2560;
/// Số khung hình tối đa mỗi giây. 30 FPS khớp nhịp màn hình 60Hz (tránh bị rớt xuống 20fps trên Linux
/// và bỏ bộ lọc `fps=` gây khựng 3:2 pulldown trên macOS), giữ mượt 24–30 FPS thực tế khi di chuột.
pub const MAX_FPS: u32 = 30;
/// Thời gian đứng yên (ms) trước khi tự nâng cấp khung chuyển động nhanh lên khung 1080p sắc nét
const REFINE_IDLE_DELAY: Duration = Duration::from_millis(280);

/// Kích thước khung đầu ra: giữ nguyên nếu đã nhỏ hơn hoặc bằng 1080p (và rộng ≤ 2560),
/// ngược lại thu nhỏ giữ nguyên tỉ lệ và làm tròn xuống bội số 8 (khớp chuẩn khối 8×8 của JPEG, giữ đúng 1920×1080).
pub fn output_size(src_w: u32, src_h: u32) -> (u32, u32) {
    if src_w == 0 || src_h == 0 {
        return (1920, TARGET_HEIGHT);
    }
    let mut w = src_w as u64;
    let mut h = src_h as u64;
    if h > TARGET_HEIGHT as u64 {
        w = w * TARGET_HEIGHT as u64 / h;
        h = TARGET_HEIGHT as u64;
    }
    if w > MAX_WIDTH as u64 {
        h = h * MAX_WIDTH as u64 / w;
        w = MAX_WIDTH as u64;
    }
    (align8(w as u32), align8(h as u32))
}

/// Làm tròn xuống bội số của 8, tối thiểu 8
fn align8(v: u32) -> u32 {
    (v & !7).max(8)
}

/// Nguồn PipeWire qua fd đã mở bởi portal
pub fn pipewire_source(fd: i32, node_id: u32) -> Vec<String> {
    vec![
        "pipewiresrc".to_string(),
        format!("fd={fd}"),
        format!("path={node_id}"),
        "do-timestamp=true".to_string(),
    ]
}

/// Dựng dòng lệnh GStreamer tối ưu độ trễ thấp: nguồn → drop-only cap FPS → leaky queue →
/// scale đa luồng → RGB24 thô ra stdout (không nén cả khung trên CPU khi chỉ đổi vài ô).
pub fn pipeline_args(source: &[String], out_w: u32, out_h: u32) -> Vec<String> {
    let mut args = vec!["-q".to_string()];
    args.extend(source.iter().cloned());
    let tail = [
        "!".to_string(),
        // drop-only + max-rate: KHÔNG nhân bản khung khi màn hình tĩnh (0% CPU khi đứng yên)
        "videorate".to_string(),
        "drop-only=true".to_string(),
        format!("max-rate={MAX_FPS}"),
        "!".to_string(),
        // Bỏ khung cũ ngay nếu khâu scale tạm bận: luôn ưu tiên khung mới nhất
        "queue".to_string(),
        "leaky=downstream".to_string(),
        "max-size-buffers=1".to_string(),
        "max-size-bytes=0".to_string(),
        "max-size-time=0".to_string(),
        "!".to_string(),
        "videoconvert".to_string(),
        "n-threads=2".to_string(),
        "!".to_string(),
        "videoscale".to_string(),
        "n-threads=2".to_string(),
        "method=1".to_string(),
        "!".to_string(),
        format!("video/x-raw,format=RGB,width={out_w},height={out_h}"),
        "!".to_string(),
        "fdsink".to_string(),
        "fd=1".to_string(),
        "sync=false".to_string(),
    ];
    args.extend(tail);
    args
}

/// Dòng `ps -eo pid=,ppid=,args=` là `gst-launch-1.0` quay màn hình còn sót từ lần chạy trước
/// (PPID khác PID máy chủ hiện tại). Trả về pid cần dừng. Hàm thuần để kiểm thử.
pub fn orphan_gst_pid(line: &str, my_pid: u32) -> Option<String> {
    let mut parts = line.split_whitespace();
    let pid = parts.next()?;
    let ppid = parts.next()?;
    let cmd = parts.collect::<Vec<_>>().join(" ");
    let is_capture = cmd.contains("gst-launch-1.0")
        && cmd.contains("pipewiresrc")
        && cmd.contains("fdsink")
        && cmd.contains("fd=1");
    let mine = ppid.parse::<u32>().ok() == Some(my_pid);
    (!mine && is_capture).then(|| pid.to_string())
}

/// Dừng các tiến trình `gst-launch-1.0` mồ côi còn sót từ lần restart trước (tránh chiếm CPU và nghẽn PipeWire).
pub fn kill_orphan_captures() {
    if !crate::infra::platform::IS_LINUX {
        return;
    }
    let Ok(out) = std::process::Command::new("ps")
        .args(["-eo", "pid=,ppid=,args="])
        .output()
    else {
        return;
    };
    let my_pid = std::process::id();
    for line in String::from_utf8_lossy(&out.stdout).lines() {
        if let Some(pid) = orphan_gst_pid(line, my_pid) {
            tracing::warn!("📺 Dừng gst-launch-1.0 còn sót từ lần chạy trước (pid {pid})");
            let _ = std::process::Command::new("kill")
                .args(["-9", &pid])
                .status();
        }
    }
}

/// Chạy pipeline. Nếu có `fd` (nguồn PipeWire) thì fd được để mở trong tiến trình con.
pub fn spawn(args: Vec<String>, fd: Option<OwnedFd>) -> Result<(Child, ChildStdout), String> {
    let raw = fd.as_ref().map(|f| f.as_raw_fd());
    let mut cmd = Command::new("gst-launch-1.0");
    cmd.args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    // SAFETY: closure chỉ gọi prctl/fcntl (an toàn sau fork), không cấp phát bộ nhớ
    unsafe {
        cmd.pre_exec(move || {
            // Trên Linux: tự động SIGKILL gst-launch ngay khi máy chủ thoát/restart, tránh tiến trình mồ côi
            #[cfg(target_os = "linux")]
            {
                libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL);
            }
            if let Some(raw) = raw {
                let flags = libc::fcntl(raw, libc::F_GETFD);
                if flags < 0 || libc::fcntl(raw, libc::F_SETFD, flags & !libc::FD_CLOEXEC) < 0 {
                    return Err(std::io::Error::last_os_error());
                }
            }
            Ok(())
        });
    }
    let mut child = cmd
        .spawn()
        .map_err(|e| format!("Không chạy được gst-launch-1.0: {e}"))?;
    // Tiến trình con đã có bản sao của fd; bản của tiến trình này có thể đóng
    drop(fd);
    if let Some(stderr) = child.stderr.take() {
        tokio::spawn(async move {
            use tokio::io::{AsyncBufReadExt, BufReader};
            let mut lines = BufReader::new(stderr).lines();
            while let Ok(Some(line)) = lines.next_line().await {
                tracing::warn!("gst-launch: {line}");
            }
        });
    }
    let stdout = child
        .stdout
        .take()
        .ok_or("Không lấy được stdout của GStreamer")?;
    Ok((child, stdout))
}

/// Kho tái sử dụng tối đa 3 buffer RGB24 (mỗi buffer 6.2 MB ở 1080p) để KHÔNG cấp phát / zero-fill
/// `mmap`/`munmap` 30 lần mỗi giây.
struct BufferPool {
    frame_bytes: usize,
    free: Mutex<Vec<Vec<u8>>>,
}

impl BufferPool {
    fn new(frame_bytes: usize) -> Arc<Self> {
        Arc::new(Self {
            frame_bytes,
            free: Mutex::new(Vec::with_capacity(3)),
        })
    }

    fn take(&self) -> Vec<u8> {
        if let Ok(mut list) = self.free.lock() {
            if let Some(mut buf) = list.pop() {
                if buf.len() == self.frame_bytes {
                    return buf;
                }
                buf.resize(self.frame_bytes, 0);
                return buf;
            }
        }
        vec![0u8; self.frame_bytes]
    }

    fn put_vec(&self, buf: Vec<u8>) {
        if buf.len() != self.frame_bytes {
            return;
        }
        if let Ok(mut list) = self.free.lock() {
            if list.len() < 3 {
                list.push(buf);
            }
        }
    }

    fn recycle_arc(&self, arc: Option<Arc<Vec<u8>>>) {
        if let Some(a) = arc {
            if let Ok(buf) = Arc::try_unwrap(a) {
                self.put_vec(buf);
            }
        }
    }
}

/// Khe giữ khung RGB24 mới nhất giữa luồng đọc pipe async và luồng so sánh/nén ô blocking.
/// Luồng đọc pipe không bao giờ bị nghẽn: nếu bộ nén đang bận thì khung cũ tự trả về pool.
struct LatestRawSlot {
    pending: Mutex<Option<Vec<u8>>>,
    cvar: Condvar,
    closed: AtomicBool,
    pool: Arc<BufferPool>,
}

impl LatestRawSlot {
    fn new(pool: Arc<BufferPool>) -> Arc<Self> {
        Arc::new(Self {
            pending: Mutex::new(None),
            cvar: Condvar::new(),
            closed: AtomicBool::new(false),
            pool,
        })
    }

    fn push(&self, frame: Vec<u8>) {
        let dropped = if let Ok(mut g) = self.pending.lock() {
            let old = g.replace(frame);
            self.cvar.notify_one();
            old
        } else {
            None
        };
        if let Some(old) = dropped {
            self.pool.put_vec(old);
        }
    }

    fn close(&self) {
        self.closed.store(true, Ordering::SeqCst);
        self.cvar.notify_all();
    }

    /// Đợi khung mới; nếu `timeout` có giá trị và hết giờ mà chưa có khung thì trả `Ok(None)` (để làm nét).
    /// Trả `Err(())` khi luồng đọc đã đóng.
    fn take(&self, timeout: Option<Duration>) -> Result<Option<Vec<u8>>, ()> {
        let mut g = self.pending.lock().map_err(|_| ())?;
        loop {
            if let Some(frame) = g.take() {
                return Ok(Some(frame));
            }
            if self.closed.load(Ordering::SeqCst) {
                return Err(());
            }
            match timeout {
                Some(dur) => {
                    let (next, res) = self.cvar.wait_timeout(g, dur).map_err(|_| ())?;
                    g = next;
                    if let Some(frame) = g.take() {
                        return Ok(Some(frame));
                    }
                    if self.closed.load(Ordering::SeqCst) {
                        return Err(());
                    }
                    if res.timed_out() {
                        return Ok(None);
                    }
                }
                None => {
                    g = self.cvar.wait(g).map_err(|_| ())?;
                }
            }
        }
    }
}

/// Đọc nhanh đúng 1 khung RGB24 từ nguồn PipeWire rồi đóng tiến trình con sạch sẽ (chỉ dùng để
/// lấy ảnh xem trước cho màn hình phụ lúc mở phiên portal, tránh 2 `gst-launch` giữ chung fd).
pub async fn grab_single_frame(
    fd: OwnedFd,
    node_id: u32,
    width: u32,
    height: u32,
    timeout: Duration,
) -> Option<Arc<Vec<u8>>> {
    let frame_bytes = (width as usize) * (height as usize) * 3;
    if frame_bytes == 0 {
        return None;
    }
    let source = pipewire_source(fd.as_raw_fd(), node_id);
    let args = pipeline_args(&source, width, height);
    let (mut child, mut stdout) = spawn(args, Some(fd)).ok()?;
    let mut buf = vec![0u8; frame_bytes];
    let ok = tokio::time::timeout(timeout, stdout.read_exact(&mut buf))
        .await
        .ok()
        .and_then(|res| res.ok())
        .is_some();
    let _ = child.start_kill();
    let _ = child.wait().await;
    ok.then(|| Arc::new(buf))
}

/// Đọc liên tục các khung RGB24 kích thước cố định `width * height * 3` từ stdout của GStreamer/ffmpeg,
/// đưa sang luồng blocking để so sánh ô 128×128 và đăng vào `TileHub` + `FrameHub`.
pub async fn read_raw_frames(
    mut stdout: impl tokio::io::AsyncRead + Unpin,
    width: u32,
    height: u32,
    tiles: Arc<TileHub>,
    frames: Arc<FrameHub>,
) {
    let frame_bytes = (width as usize) * (height as usize) * 3;
    if frame_bytes == 0 {
        return;
    }
    let pool = BufferPool::new(frame_bytes);
    let slot = LatestRawSlot::new(pool.clone());
    let worker_slot = slot.clone();
    let worker_pool = pool.clone();
    let worker_tiles = tiles.clone();
    let worker_frames = frames.clone();
    let w16 = width as u16;
    let h16 = height as u16;

    let worker = tokio::task::spawn_blocking(move || {
        let mut differ = TileDiffer::new(width, height);
        let mut sent_first_frame = false;
        loop {
            let timeout = differ.needs_refine().then_some(REFINE_IDLE_DELAY);
            match worker_slot.take(timeout) {
                Err(()) => break,
                Ok(None) => {
                    // Màn hình vừa dừng chuyển động sau khung motion: nâng cấp lên khung 1080p nét
                    let epoch = worker_tiles.current_epoch();
                    if let Some(full_tiles) = differ.refine_current() {
                        if let Some(rgb_arc) = differ.current_rgb() {
                            let (seq, old_hub) = worker_tiles
                                .publish_full_tiles_for_epoch(epoch, w16, h16, rgb_arc, full_tiles);
                            worker_pool.recycle_arc(old_hub);
                            if seq > 0 && worker_frames.has_subscribers() {
                                if let Some((_, jpeg)) = worker_tiles.latest_full_jpeg() {
                                    worker_frames.publish((*jpeg).clone());
                                }
                            }
                        }
                    }
                }
                Ok(Some(raw)) => {
                    let epoch = worker_tiles.current_epoch();
                    let (output, old_prev) = differ.process(Arc::new(raw));
                    match output {
                        DiffOutput::Unchanged => {
                            worker_pool.recycle_arc(old_prev);
                        }
                        DiffOutput::Full { tiles: full_tiles } => {
                            if let Some(rgb_arc) = differ.current_rgb() {
                                let (seq, old_hub) = worker_tiles.publish_full_tiles_for_epoch(
                                    epoch, w16, h16, rgb_arc, full_tiles,
                                );
                                worker_pool.recycle_arc(old_hub);
                                worker_pool.recycle_arc(old_prev);
                                // Đánh thức `wait_first_frame` ở khung đầu tiên hoặc khi có client MJPEG cũ
                                if seq > 0 && (!sent_first_frame || worker_frames.has_subscribers())
                                {
                                    sent_first_frame = true;
                                    if let Some((_, jpeg)) = worker_tiles.latest_full_jpeg() {
                                        worker_frames.publish((*jpeg).clone());
                                    }
                                }
                            } else {
                                worker_pool.recycle_arc(old_prev);
                            }
                        }
                        DiffOutput::Tiles(dirty_tiles) => {
                            if let Some(rgb_arc) = differ.current_rgb() {
                                let (seq, old_hub) = worker_tiles.publish_tiles_for_epoch(
                                    epoch,
                                    w16,
                                    h16,
                                    rgb_arc,
                                    dirty_tiles,
                                );
                                worker_pool.recycle_arc(old_hub);
                                worker_pool.recycle_arc(old_prev);
                                if seq > 0 && worker_frames.has_subscribers() {
                                    if let Some((_, jpeg)) = worker_tiles.latest_full_jpeg() {
                                        worker_frames.publish((*jpeg).clone());
                                    }
                                }
                            } else {
                                worker_pool.recycle_arc(old_prev);
                            }
                        }
                    }
                }
            }
        }
    });

    loop {
        let mut buf = pool.take();
        if stdout.read_exact(&mut buf).await.is_err() {
            break;
        }
        slot.push(buf);
    }
    slot.close();
    let _ = worker.await;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn output_size_keeps_aspect_and_caps_at_1080p() {
        assert_eq!(output_size(1920, 1080), (1920, 1080));
        assert_eq!(output_size(2560, 1600), (1728, 1080));
        assert_eq!(output_size(3840, 2160), (1920, 1080));
        assert_eq!(output_size(2560, 1080), (2560, 1080));
        assert_eq!(output_size(3440, 1440), (2560, 1064));
        assert_eq!(output_size(1280, 720), (1280, 720));
        assert_eq!(output_size(0, 0), (1920, 1080));
        for (w, h) in [(2560, 1080), (3440, 1440), (1366, 768), (1921, 1081)] {
            let (ow, oh) = output_size(w, h);
            assert!(ow % 8 == 0 && oh % 8 == 0, "{w}x{h} -> {ow}x{oh}");
        }
    }

    #[test]
    fn pipeline_outputs_raw_rgb_at_requested_size() {
        let args = pipeline_args(&pipewire_source(17, 252), 1920, 1080);
        assert!(args.contains(&"video/x-raw,format=RGB,width=1920,height=1080".to_string()));
        assert!(args.contains(&"drop-only=true".to_string()));
        assert!(args.contains(&format!("max-rate={MAX_FPS}")));
        assert!(args.contains(&"leaky=downstream".to_string()));
        assert!(args.contains(&"sync=false".to_string()));
        assert!(!args
            .iter()
            .any(|a| a.contains("jpegenc") || a.contains("rtp")));
    }

    #[test]
    fn orphan_gst_detects_only_other_parents() {
        let stale = "  87584   8973 gst-launch-1.0 -q pipewiresrc fd=19 path=69 ! fdsink fd=1";
        assert_eq!(orphan_gst_pid(stale, 795894).as_deref(), Some("87584"));
        let mine = "  831727 795894 gst-launch-1.0 -q pipewiresrc fd=23 path=170 ! fdsink fd=1";
        assert_eq!(orphan_gst_pid(mine, 795894), None);
        let unrelated = "  9999   1 gst-launch-1.0 videotestsrc ! autovideosink";
        assert_eq!(orphan_gst_pid(unrelated, 795894), None);
    }
}
