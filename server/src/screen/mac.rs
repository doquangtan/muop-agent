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

use super::capture::{MAX_FPS, TARGET_HEIGHT};

/// FPS của thiết bị chụp; khung thừa được lọc xuống `MAX_FPS` trong bộ lọc `fps`
const CAPTURE_INPUT_FPS: u32 = 30;

pub const PERMISSION_MSG: &str =
    "Chưa cấp quyền Ghi màn hình cho \"Mướp Agents Server\": vào Cài đặt hệ thống → \
     Quyền riêng tư & Bảo mật → Ghi màn hình, bật \"Mướp Agents Server\", rồi bấm Quay màn hình lại \
     (nếu vẫn lỗi, khởi động lại máy chủ: launchctl kickstart -k gui/$(id -u)/vn.muop.agent-server)";

/// Chỉ số màn hình trong danh sách thiết bị avfoundation (dòng `[N] Capture screen M`).
/// Hàm thuần để kiểm thử; danh sách là đầu ra stderr của `ffmpeg -f avfoundation -list_devices true -i ""`.
pub fn parse_screen_index(listing: &str) -> Option<u32> {
    for line in listing.lines() {
        if let Some(pos) = line.find("Capture screen") {
            let before = &line[..pos];
            let open = before.rfind('[')?;
            let close = open + before[open..].find(']')?;
            return before[open + 1..close].trim().parse().ok();
        }
    }
    None
}

/// Tham số ffmpeg: chụp màn hình `screen`, giảm tốc độ khung về `MAX_FPS`, scale về `out_h`,
/// xuất từng khung JPEG (`image2pipe`) ra stdout. `-q:v` 6 tương đương chất lượng ~75 của libjpeg.
pub fn ffmpeg_args(screen: u32, out_h: u32) -> Vec<String> {
    let s = |v: &str| v.to_string();
    vec![
        s("-hide_banner"),
        s("-loglevel"),
        s("warning"),
        s("-f"),
        s("avfoundation"),
        s("-framerate"),
        CAPTURE_INPUT_FPS.to_string(),
        s("-capture_cursor"),
        s("1"),
        s("-i"),
        format!("{screen}:none"),
        s("-an"),
        s("-vf"),
        format!("fps={MAX_FPS},scale=-2:{out_h}"),
        s("-c:v"),
        s("mjpeg"),
        // 4:2:0 như trên Linux: file nhỏ hơn đáng kể so với 4:4:4
        s("-pix_fmt"),
        s("yuvj420p"),
        s("-q:v"),
        s("6"),
        s("-f"),
        s("image2pipe"),
        s("pipe:1"),
    ]
}

#[cfg(target_os = "macos")]
#[link(name = "CoreGraphics", kind = "framework")]
extern "C" {
    fn CGPreflightScreenCaptureAccess() -> bool;
    fn CGRequestScreenCaptureAccess() -> bool;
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

/// Khi máy chủ khởi động (sau khi đăng nhập): nếu chưa có quyền thì hiện hộp thoại yêu cầu ngay,
/// vì máy chủ chạy nền và người dùng không có nút nào để kích hoạt yêu cầu quyền.
pub fn prompt_screen_access_at_startup() {
    if !screen_access_granted() {
        tracing::info!("📺 Chưa có quyền Ghi màn hình: yêu cầu quyền cho \"Mướp Agents Server\"");
        request_screen_access();
    }
}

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

/// Lấy chỉ số màn hình đầu tiên từ ffmpeg (danh sách thiết bị được in ra stderr)
async fn find_screen(ffmpeg: &str) -> Result<u32, String> {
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
    parse_screen_index(&listing)
        .ok_or_else(|| "Không tìm thấy màn hình để quay (avfoundation)".into())
}

/// Bật chụp màn hình. Trả lỗi có nội dung hiển thị cho người dùng nếu chưa có quyền, thiếu ffmpeg...
/// Khung JPEG đọc từ `stdout` của tiến trình (xem `capture::read_frames`).
pub async fn start() -> Result<(Child, ChildStdout), String> {
    let ffmpeg = crate::infra::tools::require("ffmpeg")?;
    if !screen_access_granted() {
        // Yêu cầu quyền và mở đúng trang System Settings, để người dùng bật ngay từ lần bấm này
        request_screen_access();
        open_screen_recording_settings();
        return Err(PERMISSION_MSG.into());
    }
    kill_orphan_captures();
    let screen = find_screen(&ffmpeg).await?;
    let mut child = Command::new(&ffmpeg)
        .args(ffmpeg_args(screen, OUTPUT_HEIGHT))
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
    Ok((child, stdout))
}

/// Chiều cao đầu ra mặc định (giống luồng Linux)
pub const OUTPUT_HEIGHT: u32 = TARGET_HEIGHT;

#[cfg(test)]
mod tests {
    use super::*;

    const LISTING: &str = "[AVFoundation indev @ 0x7f8] AVFoundation video devices:\n\
        [AVFoundation indev @ 0x7f8] [0] FaceTime HD Camera\n\
        [AVFoundation indev @ 0x7f8] [2] Capture screen 0\n\
        [AVFoundation indev @ 0x7f8] [3] Capture screen 1\n\
        [AVFoundation indev @ 0x7f8] AVFoundation audio devices:\n";

    #[test]
    fn picks_first_screen_index() {
        assert_eq!(parse_screen_index(LISTING), Some(2));
    }

    #[test]
    fn no_screen_gives_none() {
        assert_eq!(
            parse_screen_index("[AVFoundation indev @ 0x1] [0] FaceTime HD Camera"),
            None
        );
    }

    #[test]
    fn args_scale_to_height_and_write_jpeg_to_stdout() {
        let args = ffmpeg_args(2, 720);
        assert!(args.contains(&"2:none".to_string()));
        assert!(args.iter().any(|a| a == "fps=10,scale=-2:720"));
        assert!(args.contains(&"mjpeg".to_string()));
        assert!(args.contains(&"image2pipe".to_string()));
        assert_eq!(args.last().map(String::as_str), Some("pipe:1"));
        assert!(!args.iter().any(|a| a.contains("264") || a == "rtp"));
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
