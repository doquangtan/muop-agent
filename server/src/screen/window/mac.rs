//! macOS: quay một cửa sổ bằng helper Swift `muop-agent-capture` (ScreenCaptureKit, `macos/capture/main.swift`).
//!
//! Giao thức helper (cùng thư mục với binary máy chủ, nằm trong bundle `vn.muop.agent-server` nên dùng chung
//! quyền Ghi màn hình):
//! - `muop-agent-capture list` → mảng JSON cửa sổ (cùng dạng [`WindowInfo`]) ra stdout.
//! - `muop-agent-capture window <id> --max-w W --max-h H --fps N` → 16 byte header (`MUOP`, rộng u32 LE,
//!   cao u32 LE, 0 u32) rồi các khung RGB24 `rộng×cao×3` liên tục ra stdout.
//!   stderr: dòng `BOUNDS x y w h` mỗi khi cửa sổ đổi vị trí (toạ độ toàn cục CoreGraphics).
//! - Mã thoát: 3 = cửa sổ đổi cỡ (server dựng lại để đọc header mới), 4 = cửa sổ đã đóng.

use super::{WindowError, WindowInfo};
use std::path::PathBuf;
use std::process::Stdio;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, BufReader};
use tokio::process::{Child, ChildStdout, Command};

pub const HELPER_NAME: &str = "muop-agent-capture";
pub const EXIT_RESIZED: i32 = 3;
pub const EXIT_CLOSED: i32 = 4;
const MAGIC: &[u8; 4] = b"MUOP";
const HEADER_LEN: usize = 16;
const HEADER_TIMEOUT: Duration = Duration::from_secs(8);
const LIST_TIMEOUT: Duration = Duration::from_secs(8);

/// Khung cửa sổ theo toạ độ toàn cục `(x, y, w, h)`
pub type Bounds = (f64, f64, f64, f64);

/// Vì sao helper dừng
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EndReason {
    Resized,
    Closed,
    Other,
}

pub fn end_reason(code: Option<i32>) -> EndReason {
    match code {
        Some(EXIT_RESIZED) => EndReason::Resized,
        Some(EXIT_CLOSED) => EndReason::Closed,
        _ => EndReason::Other,
    }
}

fn helper_path() -> Result<PathBuf, String> {
    let exe =
        std::env::current_exe().map_err(|e| format!("Không xác định được binary máy chủ: {e}"))?;
    let path = exe
        .parent()
        .map(|d| d.join(HELPER_NAME))
        .ok_or("Không xác định được thư mục binary máy chủ")?;
    if path.is_file() {
        Ok(path)
    } else {
        Err(format!(
            "Thiếu helper {HELPER_NAME} cạnh binary máy chủ ({}). Cài lại gói macOS mới.",
            path.display()
        ))
    }
}

pub async fn list() -> Result<Vec<WindowInfo>, WindowError> {
    let helper = helper_path().map_err(WindowError::new)?;
    let out = tokio::time::timeout(
        LIST_TIMEOUT,
        Command::new(helper)
            .arg("list")
            .stdin(Stdio::null())
            .kill_on_drop(true)
            .output(),
    )
    .await
    .map_err(|_| WindowError::new("Helper liệt kê cửa sổ không trả lời"))?
    .map_err(|e| WindowError::new(format!("Không chạy được {HELPER_NAME}: {e}")))?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr);
        return Err(WindowError::new(if stderr.trim().is_empty() {
            "Không liệt kê được cửa sổ (kiểm tra quyền Ghi màn hình)".to_string()
        } else {
            stderr.trim().to_string()
        }));
    }
    parse_list(&String::from_utf8_lossy(&out.stdout)).map_err(WindowError::new)
}

pub fn parse_list(json: &str) -> Result<Vec<WindowInfo>, String> {
    let mut list: Vec<WindowInfo> =
        serde_json::from_str(json).map_err(|e| format!("Danh sách cửa sổ không hợp lệ: {e}"))?;
    list.retain(|w| w.w > 0 && w.h > 0);
    list.sort_by(|a, b| {
        b.focused
            .cmp(&a.focused)
            .then_with(|| a.app.to_lowercase().cmp(&b.app.to_lowercase()))
            .then_with(|| a.title.to_lowercase().cmp(&b.title.to_lowercase()))
    });
    Ok(list)
}

pub fn parse_header(buf: &[u8; HEADER_LEN]) -> Option<(u32, u32)> {
    if &buf[0..4] != MAGIC {
        return None;
    }
    let w = u32::from_le_bytes(buf[4..8].try_into().ok()?);
    let h = u32::from_le_bytes(buf[8..12].try_into().ok()?);
    (w >= 8 && h >= 8 && w <= 16_384 && h <= 16_384).then_some((w, h))
}

/// Dòng stderr `BOUNDS x y w h` → khung cửa sổ
pub fn parse_bounds_line(line: &str) -> Option<Bounds> {
    let rest = line.strip_prefix("BOUNDS ")?;
    let nums: Vec<f64> = rest
        .split_whitespace()
        .filter_map(|p| p.parse().ok())
        .collect();
    (nums.len() == 4 && nums[2] > 0.0 && nums[3] > 0.0)
        .then(|| (nums[0], nums[1], nums[2], nums[3]))
}

/// Chạy helper quay cửa sổ `id`. `on_bounds` được gọi mỗi khi cửa sổ đổi vị trí/kích thước.
pub async fn start(
    id: u64,
    max_w: u32,
    max_h: u32,
    fps: u32,
    on_bounds: impl Fn(Bounds) + Send + 'static,
) -> Result<(Child, ChildStdout, u32, u32), String> {
    let helper = helper_path()?;
    let mut child = Command::new(helper)
        .args([
            "window",
            &id.to_string(),
            "--max-w",
            &max_w.to_string(),
            "--max-h",
            &max_h.to_string(),
            "--fps",
            &fps.to_string(),
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .map_err(|e| format!("Không chạy được {HELPER_NAME}: {e}"))?;
    if let Some(stderr) = child.stderr.take() {
        tokio::spawn(async move {
            let mut lines = BufReader::new(stderr).lines();
            while let Ok(Some(line)) = lines.next_line().await {
                if let Some(b) = parse_bounds_line(&line) {
                    on_bounds(b);
                } else {
                    tracing::warn!("{HELPER_NAME}: {line}");
                }
            }
        });
    }
    let mut stdout = child
        .stdout
        .take()
        .ok_or("Không lấy được stdout của helper")?;
    let mut header = [0u8; HEADER_LEN];
    match tokio::time::timeout(HEADER_TIMEOUT, stdout.read_exact(&mut header)).await {
        Ok(Ok(_)) => {}
        _ => {
            let _ = child.start_kill();
            let _ = child.wait().await;
            return Err(
                "Helper quay cửa sổ không gửi được khung đầu (cửa sổ đã đóng hoặc thiếu quyền Ghi màn hình)"
                    .into(),
            );
        }
    }
    let Some((w, h)) = parse_header(&header) else {
        let _ = child.start_kill();
        let _ = child.wait().await;
        return Err("Header của helper quay cửa sổ không hợp lệ".into());
    };
    Ok((child, stdout, w, h))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn header(w: u32, h: u32) -> [u8; HEADER_LEN] {
        let mut b = [0u8; HEADER_LEN];
        b[0..4].copy_from_slice(MAGIC);
        b[4..8].copy_from_slice(&w.to_le_bytes());
        b[8..12].copy_from_slice(&h.to_le_bytes());
        b
    }

    #[test]
    fn header_roundtrip_and_validation() {
        assert_eq!(parse_header(&header(800, 600)), Some((800, 600)));
        assert_eq!(parse_header(&header(0, 600)), None);
        let mut bad = header(800, 600);
        bad[0] = b'X';
        assert_eq!(parse_header(&bad), None);
    }

    #[test]
    fn bounds_line_parsing() {
        assert_eq!(
            parse_bounds_line("BOUNDS 10 20.5 300 400"),
            Some((10.0, 20.5, 300.0, 400.0))
        );
        assert_eq!(parse_bounds_line("BOUNDS 1 2 0 4"), None);
        assert_eq!(parse_bounds_line("warning: something"), None);
    }

    #[test]
    fn exit_codes_map_to_reasons() {
        assert_eq!(end_reason(Some(3)), EndReason::Resized);
        assert_eq!(end_reason(Some(4)), EndReason::Closed);
        assert_eq!(end_reason(Some(1)), EndReason::Other);
        assert_eq!(end_reason(None), EndReason::Other);
    }

    #[test]
    fn list_drops_empty_windows_and_sorts() {
        let json = r#"[
            {"id":1,"title":"x","app":"Safari","w":100,"h":100},
            {"id":2,"title":"y","app":"Finder","w":0,"h":0},
            {"id":3,"title":"z","app":"Notes","w":50,"h":50,"focused":true}
        ]"#;
        let list = parse_list(json).unwrap();
        assert_eq!(list.iter().map(|w| w.id).collect::<Vec<_>>(), vec![3, 1]);
    }
}
