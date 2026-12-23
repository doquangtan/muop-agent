//! Quay riêng một cửa sổ app (thay vì cả màn hình).
//!
//! - Linux/GNOME: extension `muop-windows@muop.vn` (`packaging/gnome-extension/`) liệt kê cửa sổ qua D-Bus
//!   `vn.muop.WindowBridge`; khung hình lấy từ `org.gnome.Mutter.ScreenCast.RecordWindow` (cửa sổ bị che vẫn chụp được).
//! - macOS: helper Swift `muop-agent-capture` dùng ScreenCaptureKit (`mac.rs`).
//!
//! Phần thuần (kiểu dữ liệu, tính vùng cắt, đọc caps của GStreamer) nằm ở đây để kiểm thử không cần compositor.

pub mod linux;
pub mod mac;
pub(in crate::screen) mod manager;

use serde::{Deserialize, Serialize};

/// Một cửa sổ có thể quay. Toạ độ theo pixel logic của compositor.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct WindowInfo {
    pub id: u64,
    pub title: String,
    /// Tên app (WM class trên Linux, tên ứng dụng trên macOS)
    pub app: String,
    pub pid: u32,
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
    /// Vùng đệm gồm cả bóng đổ (Linux). `bw == 0` nghĩa là không có thông tin.
    pub bx: i32,
    pub by: i32,
    pub bw: i32,
    pub bh: i32,
    pub focused: bool,
    pub minimized: bool,
}

/// Cửa sổ đang được quay (gửi kèm `screen:status`)
#[derive(Debug, Clone, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ActiveWindow {
    pub id: u64,
    pub title: String,
    pub app: String,
}

impl From<&WindowInfo> for ActiveWindow {
    fn from(w: &WindowInfo) -> Self {
        Self {
            id: w.id,
            title: w.title.clone(),
            app: w.app.clone(),
        }
    }
}

/// Lỗi liệt kê cửa sổ; `needs_extension` để UI hiện hướng dẫn bật tiện ích.
#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WindowError {
    pub message: String,
    pub needs_extension: bool,
}

impl WindowError {
    pub fn new(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
            needs_extension: false,
        }
    }
    pub fn needs_extension(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
            needs_extension: true,
        }
    }
}

/// Liệt kê cửa sổ có thể quay trên máy hiện tại
pub async fn list_windows() -> Result<Vec<WindowInfo>, WindowError> {
    if crate::infra::platform::IS_MACOS {
        mac::list().await
    } else if crate::infra::platform::IS_LINUX {
        linux::list().await
    } else {
        Err(WindowError::new(
            "Hệ điều hành này chưa hỗ trợ quay riêng một cửa sổ",
        ))
    }
}

/// Vùng cắt (pixel) lấy từ khung stream để chỉ còn đúng cửa sổ
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Crop {
    pub left: u32,
    pub top: u32,
    pub right: u32,
    pub bottom: u32,
    pub w: u32,
    pub h: u32,
}

/// Stream cửa sổ của Mutter là một khung `stream_w × stream_h` có cửa sổ (kèm bóng đổ) ở góc trên trái.
/// Khung cửa sổ nằm lệch `(x - bx, y - by)` so với góc đó; cắt phần còn lại đi.
pub fn crop_for(win: &WindowInfo, stream_w: u32, stream_h: u32) -> Result<Crop, String> {
    if win.w <= 0 || win.h <= 0 {
        return Err("Cửa sổ chưa có kích thước hợp lệ".into());
    }
    let (off_x, off_y) = if win.bw > 0 && win.bh > 0 {
        (
            (win.x - win.bx).max(0) as u32,
            (win.y - win.by).max(0) as u32,
        )
    } else {
        (0, 0)
    };
    // Không thể cắt rộng hơn khung stream: cửa sổ lớn hơn khung thì lấy phần nhìn thấy
    let w = (win.w as u32).min(stream_w.saturating_sub(off_x));
    let h = (win.h as u32).min(stream_h.saturating_sub(off_y));
    if w < 8 || h < 8 {
        return Err("Khung hình của cửa sổ quá nhỏ để quay".into());
    }
    Ok(Crop {
        left: off_x,
        top: off_y,
        right: stream_w - off_x - w,
        bottom: stream_h - off_y - h,
        w,
        h,
    })
}

/// Toạ độ trong khung stream ứng với điểm chuẩn hoá `(nx, ny)` trên cửa sổ (dùng cho chuột)
pub fn stream_point(win: &WindowInfo, nx: f64, ny: f64) -> (f64, f64) {
    let (off_x, off_y) = if win.bw > 0 && win.bh > 0 {
        (
            (win.x - win.bx).max(0) as f64,
            (win.y - win.by).max(0) as f64,
        )
    } else {
        (0.0, 0.0)
    };
    (
        off_x + nx.clamp(0.0, 1.0) * win.w as f64,
        off_y + ny.clamp(0.0, 1.0) * win.h as f64,
    )
}

/// Đọc `width`/`height` của dòng `caps = video/x-raw ...` đầu tiên trong đầu ra `gst-launch-1.0 -v`
pub fn parse_stream_size(output: &str) -> Option<(u32, u32)> {
    for line in output.lines() {
        if !line.contains("video/x-raw") {
            continue;
        }
        let num = |key: &str| -> Option<u32> {
            let at = line.find(&format!("{key}=(int)"))? + key.len() + 6;
            let digits: String = line[at..]
                .chars()
                .take_while(|c| c.is_ascii_digit())
                .collect();
            digits.parse().ok()
        };
        if let (Some(w), Some(h)) = (num("width"), num("height")) {
            if w > 0 && h > 0 {
                return Some((w, h));
            }
        }
    }
    None
}

/// Dòng lệnh GStreamer: nguồn PipeWire của stream cửa sổ → cắt đúng cửa sổ → RGB24 cỡ cố định ra stdout
pub fn pipeline_args(node_id: u32, crop: Crop, out_w: u32, out_h: u32) -> Vec<String> {
    let source = vec![
        "pipewiresrc".to_string(),
        format!("path={node_id}"),
        "do-timestamp=true".to_string(),
    ];
    let mut args = vec!["-q".to_string()];
    args.extend(source);
    args.extend(
        [
            "!",
            "videorate",
            "drop-only=true",
            &format!("max-rate={}", super::capture::MAX_FPS),
            "!",
            "queue",
            "leaky=downstream",
            "max-size-buffers=1",
            "max-size-bytes=0",
            "max-size-time=0",
            "!",
            "videoconvert",
            "n-threads=2",
            "!",
            "videocrop",
            &format!("left={}", crop.left),
            &format!("top={}", crop.top),
            &format!("right={}", crop.right),
            &format!("bottom={}", crop.bottom),
            "!",
            "videoscale",
            "n-threads=2",
            "method=1",
            "!",
            &format!("video/x-raw,format=RGB,width={out_w},height={out_h}"),
            "!",
            "fdsink",
            "fd=1",
            "sync=false",
        ]
        .map(String::from),
    );
    args
}

#[cfg(test)]
mod tests {
    use super::*;

    fn calc() -> WindowInfo {
        WindowInfo {
            id: 7,
            title: "Calculator".into(),
            app: "org.gnome.Calculator".into(),
            x: 460,
            y: 68,
            w: 360,
            h: 616,
            bx: 435,
            by: 43,
            bw: 410,
            bh: 666,
            ..Default::default()
        }
    }

    #[test]
    fn crop_removes_shadow_and_canvas() {
        let c = crop_for(&calc(), 1280, 720).unwrap();
        assert_eq!((c.left, c.top, c.w, c.h), (25, 25, 360, 616));
        assert_eq!(c.right, 1280 - 25 - 360);
        assert_eq!(c.bottom, 720 - 25 - 616);
    }

    #[test]
    fn crop_without_buffer_info_starts_at_origin() {
        let mut w = calc();
        w.bw = 0;
        w.bh = 0;
        let c = crop_for(&w, 1280, 720).unwrap();
        assert_eq!((c.left, c.top), (0, 0));
    }

    #[test]
    fn crop_clamps_window_larger_than_stream() {
        let mut w = calc();
        w.w = 2000;
        w.h = 1500;
        let c = crop_for(&w, 1280, 720).unwrap();
        assert_eq!((c.w, c.h), (1280 - 25, 720 - 25));
        assert_eq!((c.right, c.bottom), (0, 0));
    }

    #[test]
    fn crop_rejects_empty_window() {
        let mut w = calc();
        w.w = 0;
        assert!(crop_for(&w, 1280, 720).is_err());
    }

    #[test]
    fn stream_point_adds_shadow_offset() {
        let (x, y) = stream_point(&calc(), 0.5, 0.5);
        assert_eq!((x, y), (25.0 + 180.0, 25.0 + 308.0));
        let (x, y) = stream_point(&calc(), 2.0, -1.0);
        assert_eq!((x, y), (25.0 + 360.0, 25.0));
    }

    #[test]
    fn parses_gst_caps_size() {
        let out = "/GstPipeline:pipeline0/GstPipeWireSrc:pipewiresrc0.GstPad:src: caps = video/x-raw, format=(string)BGRA, interlace-mode=(string)progressive, width=(int)1280, height=(int)720, framerate=(fraction)0/1";
        assert_eq!(parse_stream_size(out), Some((1280, 720)));
        assert_eq!(parse_stream_size("nothing here"), None);
    }

    #[test]
    fn deserializes_extension_json() {
        let json = r#"[{"id":3592563972,"title":"Calculator","app":"org.gnome.Calculator","pid":12,"x":460,"y":68,"w":360,"h":616,"bx":435,"by":43,"bw":410,"bh":666,"focused":true,"minimized":false}]"#;
        let list: Vec<WindowInfo> = serde_json::from_str(json).unwrap();
        assert_eq!(list[0].id, 3592563972);
        assert!(list[0].focused);
    }

    #[test]
    fn pipeline_keeps_orphan_markers() {
        let c = crop_for(&calc(), 1280, 720).unwrap();
        let args = pipeline_args(101, c, 360, 616).join(" ");
        // `orphan_gst_pid` nhận diện tiến trình mồ côi bằng các chuỗi này
        assert!(args.contains("pipewiresrc") && args.contains("fdsink") && args.contains("fd=1"));
        assert!(args.contains("videocrop left=25 top=25"));
    }
}
