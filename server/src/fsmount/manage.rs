//! Quản lý mount thủ công: liệt kê điểm mount, gỡ, mount lại, và phát `fsmount:update` cho mọi client.
//!
//! Mount chat (tự mount khi có lượt chat) và mount thủ công dùng chung một registry. Gỡ thủ công giữ lại
//! thông tin máy gốc (`KNOWN`) để mount lại được mà không cần lượt chat; thông tin này mất khi server
//! khởi động lại (mặc định: không giữ mount qua khởi động lại, giống trước).

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use serde::Serialize;
use serde_json::json;
use socketioxide::SocketIo;

use super::{fusermount_quiet, in_mount_table, lock_registry, session_running, MOUNT_OPS};
use crate::models::RemoteProject;

static IO: OnceLock<SocketIo> = OnceLock::new();
/// Thông tin máy gốc của mọi điểm mount từng được mount từ máy này (khóa: điểm mount)
static KNOWN: OnceLock<Mutex<HashMap<PathBuf, RemoteProject>>> = OnceLock::new();

/// Thời gian tối đa chờ điểm mount biến khỏi bảng mount sau khi gỡ
const UNMOUNT_WAIT: Duration = Duration::from_secs(5);

fn known() -> &'static Mutex<HashMap<PathBuf, RemoteProject>> {
    KNOWN.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Gắn socket để phát `fsmount:update` (gọi khi khởi động socket)
pub fn init(io: SocketIo) {
    let _ = IO.set(io);
}

/// Ghi nhớ máy gốc của điểm mount sau khi mount thành công (để mount lại thủ công)
pub(super) fn remember(mount_point: &Path, req: &RemoteProject) {
    known()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(mount_point.to_path_buf(), req.clone());
}

/// Một điểm mount trên máy này
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct MountEntry {
    /// Đường dẫn điểm mount trên máy này
    pub mount_point: String,
    /// Tên máy gốc (máy có project), dùng đặt tên điểm mount
    pub origin_host: String,
    /// Địa chỉ máy gốc đang dùng ("" nếu chưa biết)
    pub origin: String,
    /// Đường dẫn project trên máy gốc
    pub project_path: String,
    /// Điểm mount đang là FUSE còn gắn trong bảng mount
    pub live: bool,
    /// Máy gốc đang trả lời (false khi watchdog đang đếm thời gian mất kết nối)
    pub connected: bool,
}

/// Mọi điểm mount: đang gắn (từ registry) và đã gỡ nhưng còn nhớ máy gốc (`live: false`)
pub fn list_mounts() -> Vec<MountEntry> {
    let mut out: Vec<MountEntry> = Vec::new();
    let mut seen: Vec<PathBuf> = Vec::new();
    {
        let registry = lock_registry();
        for (mount_point, active) in registry.iter() {
            out.push(MountEntry {
                mount_point: mount_point.to_string_lossy().into_owned(),
                origin_host: active.origin_host.clone(),
                origin: active.origin.clone(),
                project_path: active.project.clone(),
                live: session_running(&active._session) && in_mount_table(mount_point),
                connected: !active.health.is_failing(),
            });
            seen.push(mount_point.clone());
        }
    }
    let known = known().lock().unwrap_or_else(|e| e.into_inner());
    for (mount_point, req) in known.iter() {
        if seen.contains(mount_point) {
            continue;
        }
        out.push(MountEntry {
            mount_point: mount_point.to_string_lossy().into_owned(),
            origin_host: req.origin_host.clone(),
            origin: req.urls.first().cloned().unwrap_or_default(),
            project_path: req.project_path.clone(),
            live: false,
            connected: false,
        });
    }
    out.sort_by(|a, b| a.mount_point.cmp(&b.mount_point));
    out
}

/// Phát `fsmount:update` với toàn bộ danh sách mount để mọi client cập nhật icon
pub fn emit_list() {
    let Some(io) = IO.get() else {
        return;
    };
    let mounts = list_mounts();
    if let Some(ns) = io.of("/") {
        let _ = ns.emit("fsmount:update", &json!({ "mounts": mounts }));
    }
}

/// Lượt chạy có thư mục làm việc nằm dưới điểm mount thì không được gỡ mount đó
pub fn stream_uses_mount(stream_project_path: &str, mount_point: &str) -> bool {
    Path::new(stream_project_path).starts_with(mount_point)
}

/// Gỡ điểm mount. Điểm mount không có trong registry và không có trong danh sách đã biết → lỗi;
/// đã gỡ rồi (chỉ còn trong danh sách đã biết) → thành công, không làm gì.
pub fn unmount(mount_point: &str) -> Result<(), String> {
    let mp = PathBuf::from(mount_point);
    let _ops = MOUNT_OPS.lock().unwrap_or_else(|e| e.into_inner());
    let removed = lock_registry().remove(&mp);
    let Some(active) = removed else {
        let known_here = known()
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .contains_key(&mp);
        if known_here {
            return Ok(());
        }
        return Err("điểm mount này không thuộc máy này".into());
    };
    // Drop phiên FUSE ở luồng riêng (có thể chờ luồng FUSE thoát), rồi gỡ điểm mount như khi mount lại
    std::thread::spawn(move || drop(active));
    fusermount_quiet(&mp);
    if !wait_unmounted(&mp) {
        return Err("chưa gỡ được điểm mount, thử lại sau ít giây".into());
    }
    tracing::info!("fsmount: đã gỡ mount thủ công {}", mp.display());
    Ok(())
}

/// Chờ điểm mount rời bảng mount. Trên macOS không đọc được bảng mount (xem `in_mount_table`): tin vào lệnh gỡ.
fn wait_unmounted(mount_point: &Path) -> bool {
    if !cfg!(target_os = "linux") {
        return true;
    }
    let start = Instant::now();
    while start.elapsed() < UNMOUNT_WAIT {
        if !in_mount_table(mount_point) {
            return true;
        }
        std::thread::sleep(Duration::from_millis(200));
    }
    !in_mount_table(mount_point)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stream_on_mount_or_below_blocks_unmount() {
        let mp = "/home/john/.local/share/muop-agent/mounts/abc";
        assert!(stream_uses_mount(mp, mp));
        assert!(stream_uses_mount(&format!("{mp}/lib"), mp));
        // Tiền tố chữ không đủ: mounts/abcd là thư mục khác
        assert!(!stream_uses_mount(
            "/home/john/.local/share/muop-agent/mounts/abcd",
            mp
        ));
        assert!(!stream_uses_mount("/home/john/project", mp));
    }

    #[test]
    fn unmount_of_unknown_point_is_refused_without_side_effects() {
        let err = unmount("/tmp/khong-thuoc-muop-mount-test").unwrap_err();
        assert!(err.contains("không thuộc máy này"));
    }

    #[test]
    fn entry_serializes_camel_case_for_clients() {
        let e = MountEntry {
            mount_point: "/m".into(),
            origin_host: "Johns-Mac".into(),
            origin: "http://192.168.31.149:8787".into(),
            project_path: "/p".into(),
            live: true,
            connected: true,
        };
        let v = serde_json::to_value(&e).unwrap();
        assert_eq!(v["mountPoint"], "/m");
        assert_eq!(v["originHost"], "Johns-Mac");
        assert_eq!(v["projectPath"], "/p");
        assert_eq!(v["live"], true);
    }
}
