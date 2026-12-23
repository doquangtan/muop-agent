//! Quay màn hình trên macOS: ffmpeg (avfoundation) chụp màn hình, scale và mã hoá từng khung JPEG
//! ra stdout. Server tách khung (`jpeg.rs`) và đăng vào `FrameHub` như luồng Linux.
//!
//! Quyền "Ghi màn hình" (Screen Recording) gắn với chính binary máy chủ. Máy chủ được đóng gói trong
//! app bundle `Muop Agents Server.app` (bundle id `vn.muop.agent-server`) để macOS hiện đúng mục này trong
//! System Settings; máy chủ chạy nền nên không thể tự thêm vào danh sách, phải yêu cầu quyền khi khởi động.

use std::path::PathBuf;
use std::process::Stdio;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::process::{Child, ChildStdout, Command};

use super::capture::{output_size, MAX_FPS, TARGET_HEIGHT};

/// FPS của thiết bị chụp; khung thừa được lọc xuống `MAX_FPS` trong bộ lọc `fps`
const CAPTURE_INPUT_FPS: u32 = 30;

pub const PERMISSION_MSG: &str =
    "Chưa cấp quyền Ghi màn hình cho \"Mướp Agents Server\": vào Cài đặt hệ thống → \
     Quyền riêng tư & Bảo mật → Ghi màn hình, bật \"Mướp Agents Server\", rồi bấm Quay màn hình lại \
     (nếu vẫn lỗi, khởi động lại máy chủ: launchctl kickstart -k gui/$(id -u)/vn.muop.agent-server)";

/// Một màn hình macOS có thể quay qua avfoundation
#[derive(Debug, Clone)]
pub struct MacScreenDevice {
    pub avfoundation_index: u32,
    pub screen_num: u32,
    pub name: String,
    pub width: u32,
    pub height: u32,
    pub display_id: u32,
}

/// Phân tích toàn bộ màn hình trong đầu ra `ffmpeg -f avfoundation -list_devices true -i ""`:
/// trả về `(avfoundation_index, screen_num, display_name)`.
pub fn parse_screen_devices(listing: &str) -> Vec<(u32, u32, String)> {
    let mut out = Vec::new();
    for line in listing.lines() {
        let Some(pos) = line.find("Capture screen") else {
            continue;
        };
        let before = &line[..pos];
        let Some(open) = before.rfind('[') else {
            continue;
        };
        let Some(rel_close) = before[open..].find(']') else {
            continue;
        };
        let Ok(av_idx) = before[open + 1..open + rel_close].trim().parse::<u32>() else {
            continue;
        };
        let label = line[pos..].trim();
        let screen_num = label
            .strip_prefix("Capture screen")
            .and_then(|s| s.split_whitespace().next())
            .and_then(|s| s.parse::<u32>().ok())
            .unwrap_or(out.len() as u32);
        out.push((av_idx, screen_num, label.to_string()));
    }
    out
}

/// Chỉ số màn hình đầu tiên trong danh sách thiết bị avfoundation (dòng `[N] Capture screen M`).
/// Hàm thuần để kiểm thử; danh sách là đầu ra stderr của `ffmpeg -f avfoundation -list_devices true -i ""`.
pub fn parse_screen_index(listing: &str) -> Option<u32> {
    parse_screen_devices(listing)
        .into_iter()
        .next()
        .map(|(idx, _, _)| idx)
}

/// Tham số ffmpeg tối ưu 1080p độ trễ thấp: chụp màn hình `screen` không đệm (`nobuffer`/`low_delay`),
/// bỏ cả bộ lọc `fps=` lẫn `scale=` khi đầu vào đã khớp `MAX_FPS` và kích thước 1080p gốc.
pub fn ffmpeg_args(screen: u32, src_w: u32, src_h: u32, out_w: u32, out_h: u32) -> Vec<String> {
    let s = |v: &str| v.to_string();
    let mut filters = Vec::new();
    if CAPTURE_INPUT_FPS != MAX_FPS {
        filters.push(format!("fps={MAX_FPS}"));
    }
    if src_w != out_w || src_h != out_h {
        filters.push(format!("scale={out_w}:{out_h}:flags=fast_bilinear"));
    }
    let mut args = vec![
        s("-hide_banner"),
        s("-loglevel"),
        s("warning"),
        s("-fflags"),
        s("nobuffer"),
        s("-flags"),
        s("low_delay"),
        s("-probesize"),
        s("32"),
        s("-analyzeduration"),
        s("0"),
        s("-f"),
        s("avfoundation"),
        // Lấy định dạng RGB gốc từ GPU macOS (tránh uyvy422 nén màu 4:2:2 và tốn CPU đổi hệ màu)
        s("-pixel_format"),
        s("bgr0"),
        s("-framerate"),
        CAPTURE_INPUT_FPS.to_string(),
        s("-capture_cursor"),
        s("1"),
        s("-i"),
        format!("{screen}:none"),
        s("-an"),
    ];
    if !filters.is_empty() {
        args.push(s("-vf"));
        args.push(filters.join(","));
    }
    args.extend([
        // Bắt buộc tắt CFR mặc định của rawvideo: avfoundation dùng timebase 1/1_000_000 (µs)
        // và chỉ phát khung khi có thay đổi; không có passthrough, ffmpeg sẽ nhân bản khung 1
        // hàng trăm nghìn lần để lấp khoảng trống PTS, làm kẹt ở khung 1 và ngốn >100% CPU.
        s("-fps_mode"),
        s("passthrough"),
        s("-pix_fmt"),
        s("rgb24"),
        s("-flush_packets"),
        s("1"),
        s("-f"),
        s("rawvideo"),
        s("pipe:1"),
    ]);
    args
}

#[cfg(target_os = "macos")]
#[link(name = "CoreGraphics", kind = "framework")]
extern "C" {
    fn CGPreflightScreenCaptureAccess() -> bool;
    fn CGRequestScreenCaptureAccess() -> bool;
    fn CGMainDisplayID() -> u32;
    fn CGGetActiveDisplayList(
        max_displays: u32,
        active_displays: *mut u32,
        display_count: *mut u32,
    ) -> i32;
    fn CGDisplayCopyDisplayMode(display: u32) -> *const std::ffi::c_void;
    fn CGDisplayModeGetPixelWidth(mode: *const std::ffi::c_void) -> usize;
    fn CGDisplayModeGetPixelHeight(mode: *const std::ffi::c_void) -> usize;
    fn CGDisplayModeRelease(mode: *const std::ffi::c_void);
}

#[cfg(target_os = "macos")]
fn display_pixel_size(display_id: u32) -> (u32, u32) {
    unsafe {
        let mode = CGDisplayCopyDisplayMode(display_id);
        if mode.is_null() {
            return (1920, TARGET_HEIGHT);
        }
        let w = CGDisplayModeGetPixelWidth(mode) as u32;
        let h = CGDisplayModeGetPixelHeight(mode) as u32;
        CGDisplayModeRelease(mode);
        if w > 0 && h > 0 {
            (w, h)
        } else {
            (1920, TARGET_HEIGHT)
        }
    }
}

/// Kích thước pixel vật lý của màn hình chính trên macOS (để tính đúng tỉ lệ khung 1080p).
#[cfg(target_os = "macos")]
pub fn main_display_size() -> (u32, u32) {
    display_pixel_size(unsafe { CGMainDisplayID() })
}

/// Danh sách `(display_id, pixel_w, pixel_h)` của các màn hình đang bật trên macOS (màn chính đầu tiên).
#[cfg(target_os = "macos")]
pub fn active_display_infos() -> Vec<(u32, u32, u32)> {
    const MAX_DISPLAYS: usize = 16;
    let mut ids = [0u32; MAX_DISPLAYS];
    let mut count = 0u32;
    let rc = unsafe { CGGetActiveDisplayList(MAX_DISPLAYS as u32, ids.as_mut_ptr(), &mut count) };
    if rc != 0 || count == 0 {
        let id = unsafe { CGMainDisplayID() };
        let (w, h) = display_pixel_size(id);
        return vec![(id, w, h)];
    }
    ids.into_iter()
        .take((count as usize).min(MAX_DISPLAYS))
        .map(|id| {
            let (w, h) = display_pixel_size(id);
            (id, w, h)
        })
        .collect()
}

#[cfg(not(target_os = "macos"))]
pub fn main_display_size() -> (u32, u32) {
    (1920, TARGET_HEIGHT)
}

#[cfg(not(target_os = "macos"))]
pub fn active_display_infos() -> Vec<(u32, u32, u32)> {
    vec![(0, 1920, TARGET_HEIGHT)]
}

/// Đã được cấp quyền Ghi màn hình chưa (macOS). Nơi khác không cần quyền.
#[cfg(target_os = "macos")]
pub fn screen_access_granted() -> bool {
    // SAFETY: hàm CoreGraphics không nhận tham số và không có điều kiện đầu vào
    unsafe { CGPreflightScreenCaptureAccess() }
}

#[cfg(not(target_os = "macos"))]
pub fn screen_access_granted() -> bool {
    true
}

/// Yêu cầu quyền: macOS hiện hộp thoại (lần đầu) hoặc chỉ ghi nhận (đã từ chối trước đó)
#[cfg(target_os = "macos")]
pub fn request_screen_access() {
    // SAFETY: như trên
    unsafe {
        CGRequestScreenCaptureAccess();
    }
}

#[cfg(not(target_os = "macos"))]
pub fn request_screen_access() {}

/// Mở trang Ghi màn hình trong System Settings. Máy chủ chạy trong phiên GUI (LaunchAgent gui/<uid>)
/// nên `open` hiện được cửa sổ cài đặt.
#[cfg(target_os = "macos")]
pub fn open_screen_recording_settings() {
    const URL: &str =
        "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture";
    if let Err(e) = std::process::Command::new("/usr/bin/open").arg(URL).spawn() {
        tracing::warn!("Không mở được System Settings (Ghi màn hình): {e}");
    }
}

#[cfg(not(target_os = "macos"))]
pub fn open_screen_recording_settings() {}

/// Nhãn LaunchAgent của máy chủ trên macOS (`packaging/macos`, `vn.muop.agent-server`)
pub const LAUNCH_LABEL: &str = "vn.muop.agent-server";
/// Thời gian chờ khung đầu tiên sau khi bật ffmpeg
pub const FIRST_FRAME_TIMEOUT: Duration = Duration::from_secs(8);
/// Khoảng tối thiểu giữa hai lần tự khởi động lại qua launchctl (tránh vòng lặp khi lỗi không tự hết)
const HEAL_COOLDOWN_SECS: u64 = 600;
/// Sau khi tự khởi động lại, máy chủ mới chỉ tự bật lại quay nếu mốc này còn mới
const RESUME_WINDOW_SECS: u64 = 120;
const HEAL_MARK: &str = "screen-heal-at";
const RESUME_MARK: &str = "screen-resume-at";

/// Dòng `ps -axo pid=,ppid=,command=` là ffmpeg chụp màn hình còn sót từ một máy chủ đã thoát
/// (PPID = 1 sau khi cha chết). Trả về pid cần dừng. Hàm thuần để kiểm thử.
pub fn orphan_capture_pid(line: &str) -> Option<String> {
    let mut parts = line.split_whitespace();
    let pid = parts.next()?;
    let ppid = parts.next()?;
    let cmd = parts.collect::<Vec<_>>().join(" ");
    let is_capture = cmd.contains("ffmpeg")
        && cmd.contains("avfoundation")
        && cmd.contains("-capture_cursor 1 -i");
    (ppid == "1" && is_capture).then(|| pid.to_string())
}

/// Dừng ffmpeg chụp màn hình mồ côi. Máy chủ bị SIGKILL (ví dụ `launchctl kickstart -k`) không dừng được
/// con của mình, và ffmpeg còn sót sẽ chiếm thiết bị chụp: luồng mới chỉ ra khung đen hoặc không có khung.
pub fn kill_orphan_captures() {
    let Ok(out) = std::process::Command::new("ps")
        .args(["-axo", "pid=,ppid=,command="])
        .output()
    else {
        return;
    };
    for line in String::from_utf8_lossy(&out.stdout).lines() {
        if let Some(pid) = orphan_capture_pid(line) {
            tracing::warn!("📺 Dừng ffmpeg chụp màn hình còn sót (pid {pid})");
            let _ = std::process::Command::new("kill")
                .args(["-9", &pid])
                .status();
        }
    }
}

/// Máy chủ đang chạy dưới LaunchAgent (launchd đặt `XPC_SERVICE_NAME`)?
pub fn under_launch_agent() -> bool {
    std::env::var("XPC_SERVICE_NAME").is_ok_and(|v| v == LAUNCH_LABEL)
}

fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn read_mark(path: &PathBuf) -> Option<u64> {
    std::fs::read_to_string(path).ok()?.trim().parse().ok()
}

/// Khi luồng quay lỗi (ffmpeg chết, không có khung): khởi động lại máy chủ qua launchctl để làm mới
/// quyền và thiết bị chụp. Chỉ khi chạy dưới LaunchAgent và chưa thử trong `HEAL_COOLDOWN_SECS`.
/// Ghi mốc để máy chủ mới tự bật lại quay. Trả về true nếu đã gọi launchctl.
pub fn heal_via_launchd(reason: &str, force: bool) -> bool {
    if !crate::infra::platform::IS_MACOS || !under_launch_agent() {
        return false;
    }
    let dir = crate::infra::paths::app_data_dir();
    let _ = std::fs::create_dir_all(&dir);
    let heal = dir.join(HEAL_MARK);
    let now = now_secs();
    if !force && read_mark(&heal).is_some_and(|t| now.saturating_sub(t) < HEAL_COOLDOWN_SECS) {
        tracing::warn!("📺 {reason}; đã tự khởi động lại gần đây, không thử lại");
        return false;
    }
    let _ = std::fs::write(&heal, now.to_string());
    let _ = std::fs::write(dir.join(RESUME_MARK), now.to_string());
    let target = format!("gui/{}/{LAUNCH_LABEL}", unsafe { libc::getuid() });
    tracing::warn!("📺 {reason}; tự khởi động lại máy chủ: launchctl kickstart -k {target}");
    // Không chờ: kickstart -k sẽ dừng chính tiến trình này
    match std::process::Command::new("/bin/launchctl")
        .args(["kickstart", "-k", &target])
        .spawn()
    {
        Ok(_) => true,
        Err(e) => {
            tracing::error!("Không chạy được launchctl: {e}");
            false
        }
    }
}

/// Kiểm tra quyền Ghi màn hình bằng một tiến trình con (cùng binary, cờ `--probe-screen-access`).
/// Tiến trình mới đọc quyền hiện tại, không bị giữ trạng thái cũ sau khi người dùng vừa bật quyền.
pub async fn probe_access_in_child() -> bool {
    let Ok(exe) = std::env::current_exe() else {
        return false;
    };
    matches!(
        Command::new(exe)
            .arg("--probe-screen-access")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .await,
        Ok(s) if s.success()
    )
}

/// Máy chủ vừa được khởi động lại do luồng quay lỗi: có nên tự bật lại quay không. Xóa mốc khi dùng.
pub fn take_resume_request() -> bool {
    let path = crate::infra::paths::app_data_dir().join(RESUME_MARK);
    let fresh = read_mark(&path).is_some_and(|t| now_secs().saturating_sub(t) < RESUME_WINDOW_SECS);
    let _ = std::fs::remove_file(&path);
    fresh
}

/// Đường dẫn bản web đóng trong app bundle, suy từ binary: `<App>.app/Contents/MacOS/<bin>` →
/// `<App>.app/Contents/Resources/web`. Trả None nếu không có `index.html`.
pub fn bundled_web_dir(exe: &std::path::Path) -> Option<PathBuf> {
    let contents = exe.parent()?.parent()?;
    let dir = contents.join("Resources").join("web");
    dir.join("index.html").is_file().then_some(dir)
}

/// Liệt kê toàn bộ màn hình avfoundation kèm độ phân giải thực trên macOS
pub async fn list_screens(ffmpeg: &str) -> Result<Vec<MacScreenDevice>, String> {
    let out = Command::new(ffmpeg)
        .args([
            "-hide_banner",
            "-f",
            "avfoundation",
            "-list_devices",
            "true",
            "-i",
            "",
        ])
        .output()
        .await
        .map_err(|e| format!("Không chạy được ffmpeg: {e}"))?;
    let listing = String::from_utf8_lossy(&out.stderr);
    let parsed = parse_screen_devices(&listing);
    if parsed.is_empty() {
        return Err("Không tìm thấy màn hình để quay (avfoundation)".into());
    }
    let displays = active_display_infos();
    let fallback = main_display_size();
    Ok(parsed
        .into_iter()
        .enumerate()
        .map(|(i, (av_idx, screen_num, name))| {
            let (display_id, w, h) = displays
                .get(screen_num as usize)
                .or_else(|| displays.get(i))
                .copied()
                .unwrap_or((0, fallback.0, fallback.1));
            MacScreenDevice {
                avfoundation_index: av_idx,
                screen_num,
                name,
                width: w,
                height: h,
                display_id,
            }
        })
        .collect())
}

/// Chọn màn hình thực sự quay: `wanted` nếu được cấp (hoặc chưa có danh sách cấp), không thì màn đầu tiên được cấp.
/// `granted = None` nghĩa là mọi màn hình đều được cấp.
pub fn pick_granted(wanted: usize, granted: Option<&[usize]>, total: usize) -> usize {
    let total = total.max(1);
    let wanted = wanted.min(total - 1);
    match granted {
        None => wanted,
        Some(list) => {
            if list.contains(&wanted) {
                wanted
            } else {
                list.iter().copied().find(|i| *i < total).unwrap_or(wanted)
            }
        }
    }
}

/// Bật chụp màn hình 1080p RGB24 cho chỉ số màn hình `screen_index` (phải thuộc `granted`).
/// Trả về `(child, stdout, out_w, out_h, chosen_index, screens)`.
pub async fn start_screen(
    screen_index: usize,
    granted: Option<&[usize]>,
) -> Result<(Child, ChildStdout, u32, u32, usize, Vec<MacScreenDevice>), String> {
    let ffmpeg = crate::infra::tools::require("ffmpeg")?;
    if !screen_access_granted() {
        // Yêu cầu quyền và mở đúng trang System Settings, để người dùng bật ngay từ lần bấm này
        request_screen_access();
        open_screen_recording_settings();
        return Err(PERMISSION_MSG.into());
    }
    kill_orphan_captures();
    let screens = list_screens(&ffmpeg).await?;
    let chosen = pick_granted(screen_index, granted, screens.len());
    let dev = &screens[chosen];
    let (src_w, src_h) = (dev.width, dev.height);
    let (out_w, out_h) = output_size(src_w, src_h);
    let mut child = Command::new(&ffmpeg)
        .args(ffmpeg_args(
            dev.avfoundation_index,
            src_w,
            src_h,
            out_w,
            out_h,
        ))
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .map_err(|e| format!("Không chạy được ffmpeg: {e}"))?;
    if let Some(stderr) = child.stderr.take() {
        use tokio::io::{AsyncBufReadExt, BufReader};
        tokio::spawn(async move {
            let mut lines = BufReader::new(stderr).lines();
            while let Ok(Some(line)) = lines.next_line().await {
                tracing::warn!("ffmpeg: {line}");
            }
        });
    }
    let stdout = child
        .stdout
        .take()
        .ok_or("Không lấy được stdout của ffmpeg")?;
    Ok((child, stdout, out_w, out_h, chosen, screens))
}

#[cfg(test)]
mod tests {
    use super::*;

    const LISTING: &str = "[AVFoundation indev @ 0x7f8] AVFoundation video devices:\n\
        [AVFoundation indev @ 0x7f8] [0] FaceTime HD Camera\n\
        [AVFoundation indev @ 0x7f8] [2] Capture screen 0\n\
        [AVFoundation indev @ 0x7f8] [3] Capture screen 1\n\
        [AVFoundation indev @ 0x7f8] AVFoundation audio devices:\n";

    #[test]
    fn picks_first_screen_index_and_lists_all_screens() {
        assert_eq!(parse_screen_index(LISTING), Some(2));
        let all = parse_screen_devices(LISTING);
        assert_eq!(
            all,
            vec![
                (2, 0, "Capture screen 0".to_string()),
                (3, 1, "Capture screen 1".to_string()),
            ]
        );
    }

    #[test]
    fn pick_granted_keeps_wanted_when_granted_and_falls_back_otherwise() {
        assert_eq!(pick_granted(1, None, 3), 1);
        assert_eq!(pick_granted(1, Some(&[0, 1]), 3), 1);
        assert_eq!(pick_granted(0, Some(&[2]), 3), 2);
        assert_eq!(pick_granted(9, None, 2), 1);
        assert_eq!(pick_granted(0, Some(&[]), 2), 0);
    }

    #[test]
    fn no_screen_gives_none() {
        assert_eq!(
            parse_screen_index("[AVFoundation indev @ 0x1] [0] FaceTime HD Camera"),
            None
        );
    }

    #[test]
    fn args_scale_to_size_and_write_raw_rgb_to_stdout() {
        let scaled = ffmpeg_args(2, 2560, 1600, 1728, 1080);
        assert!(scaled.contains(&"2:none".to_string()));
        assert!(scaled
            .iter()
            .any(|a| a == "scale=1728:1080:flags=fast_bilinear"));
        assert!(scaled.contains(&"nobuffer".to_string()));
        assert!(scaled.contains(&"-flush_packets".to_string()));
        assert!(scaled.windows(2).any(|w| w == ["-pixel_format", "bgr0"]));
        assert!(scaled.windows(2).any(|w| w == ["-fps_mode", "passthrough"]));
        assert!(scaled.contains(&"rgb24".to_string()));
        assert!(scaled.contains(&"rawvideo".to_string()));
        assert_eq!(scaled.last().map(String::as_str), Some("pipe:1"));
        assert!(!scaled.iter().any(|a| a.contains("264") || a == "rtp"));

        // Đúng 1080p gốc + khớp 30fps thì bỏ hoàn toàn -vf (0 bước filter CPU)
        let native = ffmpeg_args(2, 1920, 1080, 1920, 1080);
        assert!(!native.iter().any(|a| a == "-vf" || a.contains("scale=")));
    }

    #[test]
    fn orphan_capture_detects_only_stale_avfoundation_ffmpeg() {
        let stale = "  8990     1 /opt/homebrew/bin/ffmpeg -hide_banner -f avfoundation -framerate 30 -capture_cursor 1 -i 0:none -an";
        assert_eq!(orphan_capture_pid(stale).as_deref(), Some("8990"));
        // Con của máy chủ đang chạy (PPID khác 1) không bị dừng
        let live =
            "65335 62674 /opt/homebrew/bin/ffmpeg -f avfoundation -capture_cursor 1 -i 0:none";
        assert_eq!(orphan_capture_pid(live), None);
        // Tiến trình không phải chụp màn hình
        assert_eq!(
            orphan_capture_pid("1234 1 /usr/bin/ffmpeg -i in.mp4 out.mp4"),
            None
        );
    }

    #[test]
    fn bundled_web_dir_is_found_next_to_app_binary() {
        let base = std::env::temp_dir().join(format!("muop-bundle-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let exe = base.join("App.app/Contents/MacOS/muop-agent-server");
        std::fs::create_dir_all(exe.parent().unwrap()).unwrap();
        assert_eq!(bundled_web_dir(&exe), None);
        let web = base.join("App.app/Contents/Resources/web");
        std::fs::create_dir_all(&web).unwrap();
        std::fs::write(web.join("index.html"), "<html/>").unwrap();
        assert_eq!(bundled_web_dir(&exe), Some(web));
        let _ = std::fs::remove_dir_all(&base);
    }
}
