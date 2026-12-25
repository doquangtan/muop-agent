//! Tải manifest và gói cập nhật OTA bằng `curl`, theo dõi tiến độ theo kích thước file,
//! xác minh size và SHA-256, hỗ trợ hủy và dọn thư mục cũ.

use std::fs::{self, File};
use std::io::Read;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use sha2::{Digest, Sha256};

use crate::infra::app_version::parse_version;
use crate::update::manifest::Asset;
use crate::update::state::{DownloadProgress, DownloadedAsset};

/// Giới hạn kích thước `latest.json` (1 MiB) và `latest.json.sig` (4 KiB).
pub const MAX_MANIFEST_BYTES: usize = 1024 * 1024;
pub const MAX_SIG_BYTES: usize = 4096;

/// Thời gian tối đa tải một gói cập nhật (10 phút).
const ASSET_DOWNLOAD_MAX_TIME_SECS: &str = "600";
/// Thời gian tối đa tải manifest / chữ ký (20 giây).
const METADATA_MAX_TIME_SECS: &str = "20";

/// Lỗi khi tải gói cập nhật.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DownloadError {
    Cancelled,
    Failed(String),
}

/// Tay cầm hủy cho một job tải đang chạy (mỗi thời điểm chỉ có tối đa một job).
#[derive(Debug, Default)]
pub struct DownloadHandle {
    cancelled: AtomicBool,
    active_pid: Mutex<Option<u32>>,
}

impl DownloadHandle {
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    pub fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::SeqCst)
    }

    pub fn set_pid(&self, pid: Option<u32>) {
        if let Ok(mut g) = self.active_pid.lock() {
            *g = pid;
        }
    }

    /// Đánh dấu hủy và kết thúc tiến trình `curl` đang chạy (nếu có).
    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::SeqCst);
        let pid = self.active_pid.lock().ok().and_then(|g| *g);
        if let Some(pid) = pid {
            // SAFETY: gửi SIGTERM cho tiến trình con curl thuộc chính server này.
            unsafe {
                libc::kill(pid as libc::pid_t, libc::SIGTERM);
            }
        }
    }
}

/// Tải nội dung một URL nhỏ (`latest.json`, `latest.json.sig`) bằng `curl -fsSL --max-time 20`.
/// URL cập nhật không chứa bí mật nên truyền trực tiếp. Phải gọi trong `spawn_blocking`.
pub fn fetch_url_bytes(url: &str, max_bytes: usize) -> Result<Vec<u8>, String> {
    let output = Command::new("curl")
        .args(["-fsSL", "--max-time", METADATA_MAX_TIME_SECS, url])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
        .map_err(|e| format!("Không chạy được curl để kiểm tra cập nhật: {e}"))?;

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
        let detail = if stderr.is_empty() {
            format!("mã thoát {:?}", output.status.code())
        } else {
            stderr
        };
        return Err(format!(
            "Không thể tải dữ liệu từ máy chủ cập nhật: {detail}"
        ));
    }

    if output.stdout.len() > max_bytes {
        return Err(format!(
            "Phản hồi từ máy chủ cập nhật vượt quá giới hạn ({max_bytes} byte)."
        ));
    }

    Ok(output.stdout)
}

/// Tính mã băm SHA-256 dạng hex chữ thường của một tệp trên đĩa (đọc theo khối).
pub fn file_sha256_hex(path: &Path) -> Result<String, String> {
    let mut file = File::open(path).map_err(|e| {
        format!(
            "Không mở được tệp '{}' để kiểm tra SHA-256: {e}",
            path.display()
        )
    })?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = file
            .read(&mut buf)
            .map_err(|e| format!("Lỗi đọc tệp '{}' khi kiểm tra SHA-256: {e}", path.display()))?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hex::encode(hasher.finalize()))
}

/// Xác minh kích thước tệp (không tin `Content-Length`) rồi kiểm tra SHA-256.
pub fn verify_file_size_and_sha256(
    path: &Path,
    expected_size: u64,
    expected_sha256: &str,
) -> Result<(), String> {
    let meta = fs::metadata(path).map_err(|e| {
        format!(
            "Không đọc được thông tin tệp '{}': {e}",
            path.file_name().and_then(|s| s.to_str()).unwrap_or("")
        )
    })?;
    let actual_size = meta.len();
    if actual_size != expected_size {
        return Err(format!(
            "Kích thước gói không khớp (nhận {} byte, mong đợi {} byte).",
            actual_size, expected_size
        ));
    }
    let actual_sha = file_sha256_hex(path)?;
    if !actual_sha.eq_ignore_ascii_case(expected_sha256) {
        return Err("Mã kiểm tra SHA-256 của gói tải về không khớp.".to_string());
    }
    Ok(())
}

/// Dọn các thư mục `updates/<ver>` cũ, giữ nguyên thư mục `current/` và phiên bản `keep_version`.
pub fn cleanup_old_update_dirs(updates_root: &Path, keep_version: &str) {
    let Ok(entries) = fs::read_dir(updates_root) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_dir() {
            continue;
        }
        let Some(name) = path.file_name().and_then(|s| s.to_str()) else {
            continue;
        };
        if name == "current" || name == keep_version {
            continue;
        }
        let _ = fs::remove_dir_all(&path);
    }
}

/// Tải tuần tự toàn bộ các asset bắt buộc vào `<updates_root>/<version>/`.
///
/// - Mỗi asset tải vào `<file>.part` bằng `curl -fL -C - --max-time`, báo tiến độ theo kích thước file.
/// - Kiểm tra kích thước thực tế rồi SHA-256; nếu sai thì XÓA file và trả lỗi.
/// - Thành công mới đổi tên sang `<file>`, cuối cùng dọn thư mục cũ (giữ `current/` và `<version>`).
pub fn download_assets(
    base_url: &str,
    version: &str,
    assets: &[(String, Asset)],
    updates_root: &Path,
    handle: &Arc<DownloadHandle>,
    mut on_progress: impl FnMut(DownloadProgress),
) -> Result<Vec<DownloadedAsset>, DownloadError> {
    if parse_version(version).is_none() {
        return Err(DownloadError::Failed(format!(
            "Phiên bản cập nhật không hợp lệ: '{version}'."
        )));
    }
    let base = base_url.trim().trim_end_matches('/');
    if base.is_empty() {
        return Err(DownloadError::Failed(
            "Chưa cấu hình địa chỉ cập nhật.".to_string(),
        ));
    }

    let version_dir = updates_root.join(version);
    fs::create_dir_all(&version_dir).map_err(|e| {
        DownloadError::Failed(format!("Không tạo được thư mục tải bản cập nhật: {e}"))
    })?;

    let total_bytes: u64 = assets.iter().map(|(_, a)| a.size).sum();
    let mut completed_bytes: u64 = 0;
    let mut result = Vec::with_capacity(assets.len());

    on_progress(DownloadProgress {
        downloaded_bytes: 0,
        total_bytes,
    });

    for (key, asset) in assets {
        if handle.is_cancelled() {
            return Err(DownloadError::Cancelled);
        }

        let final_path = version_dir.join(&asset.file);
        let part_path = version_dir.join(format!("{}.part", asset.file));

        // Nếu gói đã có sẵn trên đĩa và khớp size + sha256 thì tái sử dụng luôn.
        if final_path.is_file()
            && verify_file_size_and_sha256(&final_path, asset.size, &asset.sha256).is_ok()
        {
            completed_bytes = completed_bytes.saturating_add(asset.size);
            on_progress(DownloadProgress {
                downloaded_bytes: completed_bytes,
                total_bytes,
            });
            result.push(DownloadedAsset {
                key: key.clone(),
                file: asset.file.clone(),
                size: asset.size,
                sha256: asset.sha256.clone(),
            });
            continue;
        }

        let asset_url = format!("{base}/assets/downloads/{}", asset.file);
        download_single_asset(
            &asset_url,
            asset,
            &part_path,
            completed_bytes,
            total_bytes,
            handle,
            &mut on_progress,
        )?;

        if handle.is_cancelled() {
            let _ = fs::remove_file(&part_path);
            return Err(DownloadError::Cancelled);
        }

        if let Err(err) = verify_file_size_and_sha256(&part_path, asset.size, &asset.sha256) {
            let _ = fs::remove_file(&part_path);
            return Err(DownloadError::Failed(format!(
                "Xác minh gói '{}' thất bại: {err}",
                asset.file
            )));
        }

        fs::rename(&part_path, &final_path).map_err(|e| {
            let _ = fs::remove_file(&part_path);
            DownloadError::Failed(format!("Không lưu được gói '{}': {e}", asset.file))
        })?;

        completed_bytes = completed_bytes.saturating_add(asset.size);
        on_progress(DownloadProgress {
            downloaded_bytes: completed_bytes,
            total_bytes,
        });

        result.push(DownloadedAsset {
            key: key.clone(),
            file: asset.file.clone(),
            size: asset.size,
            sha256: asset.sha256.clone(),
        });
    }

    cleanup_old_update_dirs(updates_root, version);
    Ok(result)
}

fn download_single_asset(
    url: &str,
    asset: &Asset,
    part_path: &Path,
    completed_bytes: u64,
    total_bytes: u64,
    handle: &Arc<DownloadHandle>,
    on_progress: &mut impl FnMut(DownloadProgress),
) -> Result<(), DownloadError> {
    // Nếu file .part cũ lớn hơn kích thước khai báo thì xóa để tải lại sạch.
    if let Ok(meta) = fs::metadata(part_path) {
        if meta.len() > asset.size {
            let _ = fs::remove_file(part_path);
        }
    }

    let had_existing_part = fs::metadata(part_path)
        .map(|m| m.len() > 0)
        .unwrap_or(false);
    match run_curl_to_part(
        url,
        asset.size,
        part_path,
        true,
        completed_bytes,
        total_bytes,
        handle,
        on_progress,
    ) {
        Ok(()) => Ok(()),
        Err(CurlPartError::Cancelled) => {
            let _ = fs::remove_file(part_path);
            Err(DownloadError::Cancelled)
        }
        // Mã thoát 33 của curl: máy chủ HTTP không hỗ trợ Range khi resume (-C -).
        // Xóa .part và tải lại một lần từ đầu.
        Err(CurlPartError::RangeUnsupported) if had_existing_part => {
            let _ = fs::remove_file(part_path);
            match run_curl_to_part(
                url,
                asset.size,
                part_path,
                false,
                completed_bytes,
                total_bytes,
                handle,
                on_progress,
            ) {
                Ok(()) => Ok(()),
                Err(CurlPartError::Cancelled) => {
                    let _ = fs::remove_file(part_path);
                    Err(DownloadError::Cancelled)
                }
                Err(CurlPartError::RangeUnsupported) => {
                    let _ = fs::remove_file(part_path);
                    Err(DownloadError::Failed(format!(
                        "Không tải được gói '{}': máy chủ từ chối tải tiếp.",
                        asset.file
                    )))
                }
                Err(CurlPartError::Failed(msg)) => {
                    let _ = fs::remove_file(part_path);
                    Err(DownloadError::Failed(msg))
                }
            }
        }
        Err(CurlPartError::RangeUnsupported) => {
            let _ = fs::remove_file(part_path);
            Err(DownloadError::Failed(format!(
                "Không tải được gói '{}': lỗi tải tiếp (HTTP Range).",
                asset.file
            )))
        }
        Err(CurlPartError::Failed(msg)) => {
            let _ = fs::remove_file(part_path);
            Err(DownloadError::Failed(msg))
        }
    }
}

enum CurlPartError {
    Cancelled,
    RangeUnsupported,
    Failed(String),
}

#[allow(clippy::too_many_arguments)]
fn run_curl_to_part(
    url: &str,
    expected_size: u64,
    part_path: &Path,
    use_resume: bool,
    completed_bytes: u64,
    total_bytes: u64,
    handle: &Arc<DownloadHandle>,
    on_progress: &mut impl FnMut(DownloadProgress),
) -> Result<(), CurlPartError> {
    let mut cmd = Command::new("curl");
    cmd.args([
        "-fL",
        "-sS",
        "--connect-timeout",
        "20",
        "--max-time",
        ASSET_DOWNLOAD_MAX_TIME_SECS,
    ]);
    if use_resume {
        cmd.args(["-C", "-"]);
    }
    cmd.arg("-o")
        .arg(part_path)
        .arg(url)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped());

    let mut child = cmd
        .spawn()
        .map_err(|e| CurlPartError::Failed(format!("Không chạy được curl để tải gói: {e}")))?;

    handle.set_pid(Some(child.id()));

    let mut last_reported: u64 = 0;
    let mut last_emit = Instant::now();

    let status = loop {
        if handle.is_cancelled() {
            let _ = child.kill();
            let _ = child.wait();
            handle.set_pid(None);
            return Err(CurlPartError::Cancelled);
        }

        if let Ok(meta) = fs::metadata(part_path) {
            let len = meta.len();
            // Bảo vệ khỏi gói phình vượt kích thước khai báo trong manifest.
            if len > expected_size {
                let _ = child.kill();
                let _ = child.wait();
                handle.set_pid(None);
                return Err(CurlPartError::Failed(format!(
                    "Kích thước gói tải về vượt quá khai báo ({len} > {expected_size} byte)."
                )));
            }
            if len > last_reported && last_emit.elapsed() >= Duration::from_millis(250) {
                last_reported = len;
                last_emit = Instant::now();
                on_progress(DownloadProgress {
                    downloaded_bytes: completed_bytes.saturating_add(len),
                    total_bytes,
                });
            }
        }

        match child.try_wait() {
            Ok(Some(st)) => break st,
            Ok(None) => std::thread::sleep(Duration::from_millis(120)),
            Err(e) => {
                let _ = child.kill();
                let _ = child.wait();
                handle.set_pid(None);
                return Err(CurlPartError::Failed(format!(
                    "Lỗi theo dõi tiến trình tải: {e}"
                )));
            }
        }
    };

    handle.set_pid(None);

    if handle.is_cancelled() {
        return Err(CurlPartError::Cancelled);
    }

    if !status.success() {
        if status.code() == Some(33) {
            return Err(CurlPartError::RangeUnsupported);
        }
        let mut stderr_buf = String::new();
        if let Some(mut err) = child.stderr.take() {
            let _ = err.read_to_string(&mut stderr_buf);
        }
        let detail = stderr_buf.trim();
        let msg = if detail.is_empty() {
            format!("Tải gói thất bại (curl mã thoát {:?}).", status.code())
        } else {
            format!("Tải gói thất bại: {detail}")
        };
        return Err(CurlPartError::Failed(msg));
    }

    Ok(())
}

/// Xóa toàn bộ tệp `.part` còn sót trong thư mục phiên bản (dùng khi hủy tải).
pub fn remove_part_files(version_dir: &Path) {
    let Ok(entries) = fs::read_dir(version_dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path
            .file_name()
            .and_then(|s| s.to_str())
            .is_some_and(|n| n.ends_with(".part"))
        {
            let _ = fs::remove_file(&path);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::net::TcpListener;
    use std::path::PathBuf;

    struct TempDir(PathBuf);
    impl TempDir {
        fn new(prefix: &str) -> Self {
            let dir = std::env::temp_dir().join(format!("{prefix}-{}", uuid::Uuid::new_v4()));
            fs::create_dir_all(&dir).unwrap();
            Self(dir)
        }
    }
    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn spawn_static_server(files: Vec<(String, Vec<u8>)>) -> String {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        std::thread::spawn(move || {
            for stream in listener.incoming().take(10) {
                let Ok(mut s) = stream else { break };
                let mut req_buf = [0u8; 2048];
                let n = s.read(&mut req_buf).unwrap_or(0);
                let req = String::from_utf8_lossy(&req_buf[..n]);
                let path = req
                    .lines()
                    .next()
                    .and_then(|l| l.split_whitespace().nth(1))
                    .unwrap_or("/");
                if let Some((_, body)) = files.iter().find(|(p, _)| p == path) {
                    let header = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        body.len()
                    );
                    let _ = s.write_all(header.as_bytes());
                    let _ = s.write_all(body);
                } else {
                    let _ = s.write_all(
                        b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                    );
                }
            }
        });
        format!("http://{addr}")
    }

    #[test]
    fn verify_size_and_sha256_accepts_valid_and_rejects_bad() {
        let tmp = TempDir::new("muop-upd-sha");
        let path = tmp.0.join("pkg.deb");
        let data = b"hello muop ota package payload";
        fs::write(&path, data).unwrap();
        let good_sha = hex::encode(Sha256::digest(data));

        assert!(verify_file_size_and_sha256(&path, data.len() as u64, &good_sha).is_ok());
        assert!(verify_file_size_and_sha256(
            &path,
            data.len() as u64,
            &good_sha.to_ascii_uppercase()
        )
        .is_ok());

        let err_size = verify_file_size_and_sha256(&path, 999, &good_sha).unwrap_err();
        assert!(err_size.contains("Kích thước"), "{err_size}");

        let bad_sha = "0".repeat(64);
        let err_sha = verify_file_size_and_sha256(&path, data.len() as u64, &bad_sha).unwrap_err();
        assert!(err_sha.contains("SHA-256"), "{err_sha}");
    }

    #[test]
    fn download_deletes_file_on_sha256_or_size_mismatch() {
        let tmp = TempDir::new("muop-upd-dl-bad");
        let payload = b"actual server payload bytes".to_vec();
        let base_url = spawn_static_server(vec![(
            "/assets/downloads/muop-agent-server_1.2.0-1_amd64.deb".to_string(),
            payload.clone(),
        )]);

        // Sai SHA-256 -> xóa file và trả Failed
        let bad_sha_asset = Asset {
            file: "muop-agent-server_1.2.0-1_amd64.deb".to_string(),
            size: payload.len() as u64,
            sha256: "f".repeat(64),
        };
        let handle = DownloadHandle::new();
        let err = download_assets(
            &base_url,
            "1.2.0-1",
            &[("linux-amd64-server".to_string(), bad_sha_asset)],
            &tmp.0,
            &handle,
            |_| {},
        )
        .unwrap_err();
        assert!(matches!(err, DownloadError::Failed(ref m) if m.contains("SHA-256")));
        assert!(!tmp
            .0
            .join("1.2.0-1/muop-agent-server_1.2.0-1_amd64.deb")
            .exists());
        assert!(!tmp
            .0
            .join("1.2.0-1/muop-agent-server_1.2.0-1_amd64.deb.part")
            .exists());

        // Sai size -> xóa file và trả Failed
        let base_url2 = spawn_static_server(vec![(
            "/assets/downloads/muop-agent-server_1.2.0-1_amd64.deb".to_string(),
            payload.clone(),
        )]);
        let good_sha = hex::encode(Sha256::digest(&payload));
        let bad_size_asset = Asset {
            file: "muop-agent-server_1.2.0-1_amd64.deb".to_string(),
            size: (payload.len() + 50) as u64,
            sha256: good_sha,
        };
        let err2 = download_assets(
            &base_url2,
            "1.2.0-1",
            &[("linux-amd64-server".to_string(), bad_size_asset)],
            &tmp.0,
            &handle,
            |_| {},
        )
        .unwrap_err();
        assert!(matches!(err2, DownloadError::Failed(ref m) if m.contains("Kích thước")));
        assert!(!tmp
            .0
            .join("1.2.0-1/muop-agent-server_1.2.0-1_amd64.deb.part")
            .exists());
    }

    #[test]
    fn download_succeeds_and_cleans_old_dirs_keeping_current() {
        let tmp = TempDir::new("muop-upd-dl-ok");
        fs::create_dir_all(tmp.0.join("current")).unwrap();
        fs::write(tmp.0.join("current/old.deb"), b"prev").unwrap();
        fs::create_dir_all(tmp.0.join("1.0.0-1")).unwrap();
        fs::write(tmp.0.join("1.0.0-1/stale.deb"), b"stale").unwrap();

        let payload = b"valid deb content 1234567890".to_vec();
        let sha = hex::encode(Sha256::digest(&payload));
        let base_url = spawn_static_server(vec![(
            "/assets/downloads/muop-agent-server_1.2.0-1_amd64.deb".to_string(),
            payload.clone(),
        )]);

        let asset = Asset {
            file: "muop-agent-server_1.2.0-1_amd64.deb".to_string(),
            size: payload.len() as u64,
            sha256: sha.clone(),
        };
        let handle = DownloadHandle::new();
        let mut last_progress = None;
        let downloaded = download_assets(
            &base_url,
            "1.2.0-1",
            &[("linux-amd64-server".to_string(), asset)],
            &tmp.0,
            &handle,
            |p| last_progress = Some(p),
        )
        .unwrap();

        assert_eq!(downloaded.len(), 1);
        assert_eq!(downloaded[0].sha256, sha);
        assert!(tmp
            .0
            .join("1.2.0-1/muop-agent-server_1.2.0-1_amd64.deb")
            .is_file());
        assert!(
            tmp.0.join("current/old.deb").is_file(),
            "phải giữ thư mục current/"
        );
        assert!(!tmp.0.join("1.0.0-1").exists(), "phải dọn thư mục bản cũ");
        assert_eq!(
            last_progress,
            Some(DownloadProgress {
                downloaded_bytes: payload.len() as u64,
                total_bytes: payload.len() as u64,
            })
        );
    }
}
