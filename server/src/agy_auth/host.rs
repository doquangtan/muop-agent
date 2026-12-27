//! Dọn tiến trình agy do server mở ở lần chạy trước (hub, terminal đăng nhập).
//!
//! Hub chạy trong nhóm tiến trình riêng để sống qua việc server bị kill (xem `agy_account::hub`). Vì vậy khi
//! server thoát đột ngột (kill -9, cập nhật, crash) hub vẫn còn và phải được dọn ở lần khởi động sau.
//! Trên Linux danh sách lấy từ `/proc`; trên macOS không có `/proc` nên lấy từ `ps -E` (in biến môi trường).

use std::collections::{HashMap, HashSet};
use std::process::Command;
use std::thread;
use std::time::{Duration, Instant};

use crate::agy_account::AccountKey;
use crate::infra::platform::IS_LINUX;

/// Biến môi trường đánh dấu tiến trình do server mở (đặt khi spawn, đọc khi dọn)
pub const MARK_ENV: &str = "MUOP_AGY_HOST";
/// Biến môi trường gắn khóa tài khoản cho tiến trình agy do server mở (`main` hoặc `<sandbox_id>`).
/// Dùng để phân tách khi dọn tiến trình theo từng tài khoản và đối chiếu tiến trình bọc `bwrap`.
pub const ACCOUNT_ENV: &str = "MUOP_AGY_ACCOUNT";

/// Thời gian chờ sau SIGTERM trước khi gửi SIGKILL
const STOP_GRACE: Duration = Duration::from_secs(4);

/// Tiến trình có đánh dấu [`MARK_ENV`]
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Marked {
    pub pid: u32,
    pub ppid: u32,
    pub uid: u32,
    /// Giá trị của [`ACCOUNT_ENV`] nếu có. `None` với tiến trình đời cũ (coi thuộc tài khoản Main).
    pub account: Option<String>,
}

/// Kiểm tra tiến trình `p` có thuộc tài khoản `account` hay không.
/// - `AccountKey::Main`: khớp `None` (tiến trình cũ chưa có `MUOP_AGY_ACCOUNT`) hoặc `Some("main")`.
/// - `AccountKey::Sandbox(id)`: chỉ khớp đúng `Some(id)`.
pub(crate) fn matches_account(p: &Marked, account: &AccountKey) -> bool {
    match account {
        AccountKey::Main => p
            .account
            .as_deref()
            .is_none_or(|a| a.is_empty() || a == AccountKey::MAIN_DB_ID),
        AccountKey::Sandbox(id) => p.account.as_deref() == Some(id.as_str()),
    }
}

/// Kiểm tra `pid` có nằm trong `keep` hoặc là hậu duệ ở bất kỳ độ sâu nào của một pid trong `keep` không.
/// Bắt buộc phải đi ngược toàn bộ cây `ppid` vì hub sandbox có dạng `outer bwrap → inner bwrap → agy → mcp`.
fn is_kept_or_descendant(
    pid: u32,
    keep_set: &HashSet<u32>,
    parent_map: &HashMap<u32, u32>,
) -> bool {
    let mut cur = pid;
    let mut visited = HashSet::new();
    for _ in 0..64 {
        if keep_set.contains(&cur) {
            return true;
        }
        if !visited.insert(cur) {
            break;
        }
        let Some(&parent) = parent_map.get(&cur) else {
            break;
        };
        if parent == 0 || parent == cur {
            break;
        }
        cur = parent;
    }
    false
}

/// Chọn tiến trình cần dọn: cùng user, có đánh dấu, không nằm trong `keep` và không phải hậu duệ của hub trong `keep`
/// (inner bwrap, `agy --hub`, MCP con của hub đang nhận lại đều được giữ nguyên).
pub(crate) fn select_victims(marked: &[Marked], me: u32, keep: &[u32]) -> Vec<u32> {
    select_victims_for(marked, me, keep, None)
}

/// Như [`select_victims`] nhưng cho phép lọc theo một tài khoản cụ thể (`Some(account)`).
/// Khi `account` là `Some`, tuyệt đối không chọn tiến trình thuộc tài khoản khác.
pub(crate) fn select_victims_for(
    marked: &[Marked],
    me: u32,
    keep: &[u32],
    account: Option<&AccountKey>,
) -> Vec<u32> {
    select_victims_with_parents(marked, me, keep, account, &HashMap::new())
}

/// Phiên bản nhận thêm bản đồ `pid -> ppid` bên ngoài (đọc từ `/proc/<pid>/stat` cho các tiến trình trung gian
/// không có biến đánh dấu) để đi ngược cây cha-con không bị đứt đoạn.
pub(crate) fn select_victims_with_parents(
    marked: &[Marked],
    me: u32,
    keep: &[u32],
    account: Option<&AccountKey>,
    extra_parents: &HashMap<u32, u32>,
) -> Vec<u32> {
    let keep_set: HashSet<u32> = keep.iter().copied().collect();
    let mut parent_map: HashMap<u32, u32> = extra_parents.clone();
    for p in marked {
        parent_map.insert(p.pid, p.ppid);
    }
    marked
        .iter()
        .filter(|p| {
            p.uid == me
                && account.is_none_or(|acc| matches_account(p, acc))
                && !is_kept_or_descendant(p.pid, &keep_set, &parent_map)
        })
        .map(|p| p.pid)
        .collect()
}

/// Phân tích một dòng của `ps -axwwE -o pid=,ppid=,uid=,command=`. Trả về tiến trình nếu có đánh dấu.
pub(crate) fn parse_ps_line(line: &str) -> Option<Marked> {
    let mut it = line.split_whitespace();
    let pid = it.next()?.parse().ok()?;
    let ppid = it.next()?.parse().ok()?;
    let uid = it.next()?.parse().ok()?;
    let mark_needle = format!("{MARK_ENV}=1");
    let acc_prefix = format!("{ACCOUNT_ENV}=");
    let mut has_mark = false;
    let mut account = None;
    // Dòng lệnh và biến môi trường cách nhau bằng khoảng trắng: so khớp nguyên token
    for tok in it {
        if tok == mark_needle {
            has_mark = true;
        } else if let Some(val) = tok.strip_prefix(&acc_prefix) {
            if !val.is_empty() {
                account = Some(val.to_string());
            }
        }
    }
    has_mark.then_some(Marked {
        pid,
        ppid,
        uid,
        account,
    })
}

/// Trường ppid trong `/proc/<pid>/stat` (sau dấu ngoặc đóng của tên tiến trình: trạng thái, rồi ppid)
pub(crate) fn parse_stat_ppid(stat: &str) -> Option<u32> {
    let after = stat.rsplit_once(')')?.1;
    after.split_whitespace().nth(1)?.parse().ok()
}

/// Đọc giá trị `MUOP_AGY_ACCOUNT` từ bộ byte `/proc/<pid>/environ` (các mục ngăn bởi `\0`).
pub(crate) fn parse_proc_environ(env: &[u8]) -> (bool, Option<String>) {
    let mark_needle = format!("{MARK_ENV}=1");
    let acc_prefix = format!("{ACCOUNT_ENV}=");
    let mut has_mark = false;
    let mut account = None;
    for kv in env.split(|b| *b == 0) {
        if kv == mark_needle.as_bytes() {
            has_mark = true;
        } else if let Some(rest) = kv.strip_prefix(acc_prefix.as_bytes()) {
            if !rest.is_empty() {
                account = Some(String::from_utf8_lossy(rest).into_owned());
            }
        }
    }
    (has_mark, account)
}

/// Liệt kê tiến trình có đánh dấu bằng `/proc` (Linux)
fn list_proc() -> Vec<Marked> {
    use std::os::unix::fs::MetadataExt;
    let Ok(entries) = std::fs::read_dir("/proc") else {
        return Vec::new();
    };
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
        let (has_mark, account) = parse_proc_environ(&env);
        if !has_mark {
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
            account,
        });
    }
    out
}

/// Bổ sung `ppid` từ `/proc/<pid>/stat` cho mọi tổ tiên trung gian chưa có trong `marked` (Linux).
fn resolve_missing_parents_linux(marked: &[Marked]) -> HashMap<u32, u32> {
    let mut parents = HashMap::new();
    if !IS_LINUX {
        return parents;
    }
    let marked_pids: HashSet<u32> = marked.iter().map(|p| p.pid).collect();
    let mut queue: Vec<u32> = marked
        .iter()
        .map(|p| p.ppid)
        .filter(|&ppid| ppid > 1 && !marked_pids.contains(&ppid))
        .collect();
    while let Some(pid) = queue.pop() {
        if parents.contains_key(&pid) || marked_pids.contains(&pid) {
            continue;
        }
        let Some(ppid) = std::fs::read_to_string(format!("/proc/{pid}/stat"))
            .ok()
            .and_then(|s| parse_stat_ppid(&s))
        else {
            continue;
        };
        parents.insert(pid, ppid);
        if ppid > 1 && !parents.contains_key(&ppid) && !marked_pids.contains(&ppid) {
            queue.push(ppid);
        }
    }
    parents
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
/// dừng; agy do người dùng tự mở (không có đánh dấu, ví dụ hub của IDE/daemon) và mọi hub đang ghi trong file
/// trạng thái (Main lẫn sandbox, kèm toàn bộ cây tiến trình con trong bwrap) đều được giữ.
pub fn cleanup_stale() {
    cleanup_inner(None);
}

/// Dọn tiến trình mồ côi chỉ của đúng một tài khoản (`Main` hoặc `Sandbox(id)`).
/// Không bao giờ chạm tới hub hay tiến trình của tài khoản khác hoặc của IDE/daemon.
#[allow(dead_code)]
pub fn cleanup_stale_for(account: &AccountKey) {
    cleanup_inner(Some(account));
}

fn cleanup_inner(account: Option<&AccountKey>) {
    // SAFETY: getuid không có điều kiện nào và không thể lỗi
    let me = unsafe { libc::getuid() };
    // Hub mà server mở lần trước còn sống và nhận lại được: giữ lại (không tắt)
    let keep = match account {
        Some(acc) => crate::agy_account::recorded_hub_pids_for(acc),
        None => crate::agy_account::recorded_hub_pids(),
    };
    let marked = if IS_LINUX { list_proc() } else { list_ps() };
    let extra_parents = resolve_missing_parents_linux(&marked);
    let victims = select_victims_with_parents(&marked, me, &keep, account, &extra_parents);
    if victims.is_empty() {
        return;
    }
    match account {
        Some(acc) => eprintln!(
            "agy: dọn {} tiến trình mồ côi của tài khoản {acc}",
            victims.len()
        ),
        None => eprintln!(
            "agy: dọn {} tiến trình mồ côi do server mở ở lần chạy trước",
            victims.len()
        ),
    }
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
                uid: 501,
                account: None,
            })
        );

        let with_account =
            "  2001     1   1000 bwrap -- agy --hub MUOP_AGY_HOST=1 MUOP_AGY_ACCOUNT=sb-work";
        assert_eq!(
            parse_ps_line(with_account),
            Some(Marked {
                pid: 2001,
                ppid: 1,
                uid: 1000,
                account: Some("sb-work".to_string()),
            })
        );
    }

    #[test]
    fn proc_environ_reads_mark_and_account() {
        let raw = b"HOME=/home/u\0MUOP_AGY_HOST=1\0MUOP_AGY_ACCOUNT=sb-alpha\0";
        assert_eq!(parse_proc_environ(raw), (true, Some("sb-alpha".into())));

        let unmarked = b"HOME=/home/u\0MUOP_AGY_ACCOUNT=sb-alpha\0";
        assert_eq!(
            parse_proc_environ(unmarked),
            (false, Some("sb-alpha".into()))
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
                account: None,
            }, // hub giữ lại
            Marked {
                pid: 11,
                ppid: 10,
                uid: 501,
                account: None,
            }, // mcp con của hub giữ lại: phải giữ
            Marked {
                pid: 20,
                ppid: 1,
                uid: 501,
                account: None,
            }, // hub mồ côi: dọn
            Marked {
                pid: 21,
                ppid: 20,
                uid: 501,
                account: None,
            }, // con của hub mồ côi: dọn
            Marked {
                pid: 30,
                ppid: 1,
                uid: 0,
                account: None,
            }, // user khác: giữ
        ];
        let mut victims = select_victims(&marked, 501, &[10]);
        victims.sort();
        assert_eq!(victims, vec![20, 21]);
    }

    #[test]
    fn victims_preserve_full_bwrap_descendant_chain() {
        // outer bwrap (100) -> inner bwrap (101) -> agy hub (102) -> mcp (103)
        let marked = [
            Marked {
                pid: 100,
                ppid: 1,
                uid: 1000,
                account: Some("sb-1".into()),
            },
            Marked {
                pid: 101,
                ppid: 100,
                uid: 1000,
                account: Some("sb-1".into()),
            },
            Marked {
                pid: 102,
                ppid: 101,
                uid: 1000,
                account: Some("sb-1".into()),
            },
            Marked {
                pid: 103,
                ppid: 102,
                uid: 1000,
                account: Some("sb-1".into()),
            },
            Marked {
                pid: 200,
                ppid: 1,
                uid: 1000,
                account: Some("sb-1".into()),
            },
            Marked {
                pid: 201,
                ppid: 200,
                uid: 1000,
                account: Some("sb-1".into()),
            },
        ];
        let mut victims = select_victims(&marked, 1000, &[100]);
        victims.sort();
        assert_eq!(victims, vec![200, 201]);
    }

    #[test]
    fn cleanup_for_account_never_touches_other_accounts_or_daemon() {
        let sb1 = AccountKey::Sandbox("sb-1".into());
        let sb2 = AccountKey::Sandbox("sb-2".into());
        let marked = [
            // Tài khoản sb-1: hub đang giữ (10 -> 11 -> 12) + mồ côi (20 -> 21)
            Marked {
                pid: 10,
                ppid: 1,
                uid: 1000,
                account: Some("sb-1".into()),
            },
            Marked {
                pid: 11,
                ppid: 10,
                uid: 1000,
                account: Some("sb-1".into()),
            },
            Marked {
                pid: 12,
                ppid: 11,
                uid: 1000,
                account: Some("sb-1".into()),
            },
            Marked {
                pid: 20,
                ppid: 1,
                uid: 1000,
                account: Some("sb-1".into()),
            },
            Marked {
                pid: 21,
                ppid: 20,
                uid: 1000,
                account: Some("sb-1".into()),
            },
            // Tài khoản sb-2: không được đụng khi dọn sb-1 hoặc Main
            Marked {
                pid: 30,
                ppid: 1,
                uid: 1000,
                account: Some("sb-2".into()),
            },
            // Tài khoản Main (có nhãn và đời cũ không có nhãn)
            Marked {
                pid: 40,
                ppid: 1,
                uid: 1000,
                account: Some("main".into()),
            },
            Marked {
                pid: 50,
                ppid: 1,
                uid: 1000,
                account: None,
            },
        ];

        // Dọn sb-1: chỉ đụng mồ côi của sb-1 (20, 21), không đụng sb-1 đang giữ, sb-2, hay Main
        let mut v_sb1 = select_victims_for(&marked, 1000, &[10], Some(&sb1));
        v_sb1.sort();
        assert_eq!(v_sb1, vec![20, 21]);

        // Dọn sb-2 (không giữ hub nào): chỉ đụng 30
        assert_eq!(select_victims_for(&marked, 1000, &[], Some(&sb2)), vec![30]);

        // Dọn Main (giữ 40): chỉ đụng 50 (đời cũ), không đụng sb-1 hay sb-2
        assert_eq!(
            select_victims_for(&marked, 1000, &[40], Some(&AccountKey::Main)),
            vec![50]
        );
    }

    #[test]
    fn victims_preserve_descendant_through_unmarked_intermediate_parent() {
        let marked = [
            Marked {
                pid: 100,
                ppid: 1,
                uid: 1000,
                account: Some("sb-1".into()),
            },
            Marked {
                pid: 102,
                ppid: 101, // 101 không có trong marked
                uid: 1000,
                account: Some("sb-1".into()),
            },
        ];
        let mut extra = HashMap::new();
        extra.insert(101, 100);
        assert!(select_victims_with_parents(&marked, 1000, &[100], None, &extra).is_empty());
    }

    #[test]
    fn no_victims_when_nothing_marked() {
        assert!(select_victims(&[], 501, &[]).is_empty());
    }
}
