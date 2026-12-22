//! Dọn tiến trình agy do server mở ở lần chạy trước (hub, terminal đăng nhập).
//!
//! Hub chạy trong nhóm tiến trình riêng để sống qua việc server bị kill (xem `agy_account::hub`). Vì vậy khi
//! server thoát đột ngột (kill -9, cập nhật, crash) hub vẫn còn và phải được dọn ở lần khởi động sau.
//! Trên Linux danh sách lấy từ `/proc`; trên macOS không có `/proc` nên lấy từ `ps -E` (in biến môi trường).

use std::process::Command;
use std::thread;
use std::time::{Duration, Instant};

use crate::infra::platform::IS_LINUX;

/// Biến môi trường đánh dấu tiến trình do server mở (đặt khi spawn, đọc khi dọn)
pub const MARK_ENV: &str = "MUOP_AGY_HOST";

/// Thời gian chờ sau SIGTERM trước khi gửi SIGKILL
const STOP_GRACE: Duration = Duration::from_secs(4);

/// Tiến trình có đánh dấu [`MARK_ENV`]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Marked {
    pub pid: u32,
    pub ppid: u32,
    pub uid: u32,
}

/// Chọn tiến trình cần dọn: cùng user, có đánh dấu, không nằm trong `keep` và không phải con của hub trong `keep`
/// (MCP con của hub đang nhận lại phải được giữ nguyên).
pub(crate) fn select_victims(marked: &[Marked], me: u32, keep: &[u32]) -> Vec<u32> {
    marked
        .iter()
        .filter(|p| p.uid == me && !keep.contains(&p.pid) && !keep.contains(&p.ppid))
        .map(|p| p.pid)
        .collect()
}

/// Phân tích một dòng của `ps -axwwE -o pid=,ppid=,uid=,command=`. Trả về tiến trình nếu có đánh dấu.
pub(crate) fn parse_ps_line(line: &str) -> Option<Marked> {
    let mut it = line.split_whitespace();
    let pid = it.next()?.parse().ok()?;
    let ppid = it.next()?.parse().ok()?;
    let uid = it.next()?.parse().ok()?;
    let needle = format!("{MARK_ENV}=1");
    // Dòng lệnh và biến môi trường cách nhau bằng khoảng trắng: so khớp nguyên token
    it.any(|tok| tok == needle)
        .then_some(Marked { pid, ppid, uid })
}

/// Trường ppid trong `/proc/<pid>/stat` (sau dấu ngoặc đóng của tên tiến trình: trạng thái, rồi ppid)
pub(crate) fn parse_stat_ppid(stat: &str) -> Option<u32> {
    let after = stat.rsplit_once(')')?.1;
    after.split_whitespace().nth(1)?.parse().ok()
}

/// Liệt kê tiến trình có đánh dấu bằng `/proc` (Linux)
fn list_proc() -> Vec<Marked> {
    use std::os::unix::fs::MetadataExt;
    let Ok(entries) = std::fs::read_dir("/proc") else {
        return Vec::new();
    };
    let needle = format!("{MARK_ENV}=1").into_bytes();
    let mut out = Vec::new();
    for entry in entries.flatten() {
        let Some(pid) = entry
            .file_name()
            .to_str()
            .and_then(|s| s.parse::<u32>().ok())
        else {
            continue;
        };
        let dir = entry.path();
        let Ok(meta) = std::fs::metadata(&dir) else {
            continue;
        };
        let Ok(env) = std::fs::read(dir.join("environ")) else {
            continue;
        };
        if !env.split(|b| *b == 0).any(|kv| kv == needle.as_slice()) {
            continue;
        }
        let ppid = std::fs::read_to_string(dir.join("stat"))
            .ok()
            .and_then(|s| parse_stat_ppid(&s))
            .unwrap_or(0);
        out.push(Marked {
            pid,
            ppid,
            uid: meta.uid(),
        });
    }
    out
}

/// Liệt kê tiến trình có đánh dấu bằng `ps -E` (macOS, không có `/proc`)
fn list_ps() -> Vec<Marked> {
    let Ok(out) = Command::new("ps")
        .args(["-axwwE", "-o", "pid=,ppid=,uid=,command="])
        .output()
    else {
        return Vec::new();
    };
    String::from_utf8_lossy(&out.stdout)
        .lines()
        .filter_map(parse_ps_line)
        .collect()
}

/// Dọn tiến trình agy do server mở ở lần chạy trước. Chỉ tiến trình cùng user và có đánh dấu [`MARK_ENV`] mới bị
/// dừng; agy do người dùng tự mở (không có đánh dấu, ví dụ hub của IDE) được giữ.
pub fn cleanup_stale() {
    // SAFETY: getuid không có điều kiện nào và không thể lỗi
    let me = unsafe { libc::getuid() };
    // Hub mà server mở lần trước còn sống và nhận lại được: giữ lại (không tắt)
    let keep = crate::agy_account::recorded_hub_pids();
    let marked = if IS_LINUX { list_proc() } else { list_ps() };
    let victims = select_victims(&marked, me, &keep);
    if victims.is_empty() {
        return;
    }
    eprintln!(
        "agy: dọn {} tiến trình mồ côi do server mở ở lần chạy trước",
        victims.len()
    );
    // Chạy nền để không chặn khởi động server (tối đa STOP_GRACE)
    thread::spawn(move || stop_all(victims));
}

/// SIGTERM cho các tiến trình, chờ tối đa [`STOP_GRACE`], rồi SIGKILL phần còn sống.
fn stop_all(pids: Vec<u32>) {
    for &pid in &pids {
        signal(pid, libc::SIGTERM);
    }
    let deadline = Instant::now() + STOP_GRACE;
    while Instant::now() < deadline && pids.iter().any(|&p| alive(p)) {
        thread::sleep(Duration::from_millis(200));
    }
    for &pid in &pids {
        if alive(pid) {
            signal(pid, libc::SIGKILL);
        }
    }
}

fn signal(pid: u32, sig: libc::c_int) {
    // SAFETY: gửi tín hiệu tới tiến trình đã được xác định là do server mở (có đánh dấu, cùng user)
    unsafe {
        libc::kill(pid as libc::pid_t, sig);
    }
}

fn alive(pid: u32) -> bool {
    // SAFETY: tín hiệu 0 chỉ kiểm tra tiến trình có tồn tại
    unsafe { libc::kill(pid as libc::pid_t, 0) == 0 }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ps_line_with_marker_is_parsed() {
        // Thứ tự cột: pid, ppid, uid, rồi dòng lệnh kèm biến môi trường
        let line = "  1427     1   501 /Users/j/.local/bin/agy --hub --hub-port=53198 \
                    AGY_ENABLE_HUB=1 HOME=/Users/j MUOP_AGY_HOST=1 MUOP_WEB_DIR=/a b/c";
        assert_eq!(
            parse_ps_line(line),
            Some(Marked {
                pid: 1427,
                ppid: 1,
                uid: 501
            })
        );
    }

    #[test]
    fn ps_line_without_exact_marker_is_skipped() {
        // Giá trị khác 1 hoặc tên dài hơn không được coi là đánh dấu
        assert_eq!(
            parse_ps_line("10 1 501 agy --hub X=1 MUOP_AGY_HOST=10"),
            None
        );
        assert_eq!(parse_ps_line("10 1 501 agy --hub IDE_ONLY=1"), None);
        assert_eq!(parse_ps_line("garbage"), None);
    }

    #[test]
    fn stat_ppid_is_read_after_command_name() {
        // Tên tiến trình có khoảng trắng và dấu ngoặc vẫn đọc đúng
        let stat = "123 (agy (hub) x) S 77 123 123 0 -1 4194560";
        assert_eq!(parse_stat_ppid(stat), Some(77));
    }

    #[test]
    fn victims_skip_kept_hub_and_its_children() {
        let marked = [
            Marked {
                pid: 10,
                ppid: 1,
                uid: 501,
            }, // hub giữ lại
            Marked {
                pid: 11,
                ppid: 10,
                uid: 501,
            }, // mcp con của hub giữ lại: phải giữ
            Marked {
                pid: 20,
                ppid: 1,
                uid: 501,
            }, // hub mồ côi: dọn
            Marked {
                pid: 21,
                ppid: 20,
                uid: 501,
            }, // con của hub mồ côi: dọn
            Marked {
                pid: 30,
                ppid: 1,
                uid: 0,
            }, // user khác: giữ
        ];
        let mut victims = select_victims(&marked, 501, &[10]);
        victims.sort();
        assert_eq!(victims, vec![20, 21]);
    }

    #[test]
    fn no_victims_when_nothing_marked() {
        assert!(select_victims(&[], 501, &[]).is_empty());
    }
}
