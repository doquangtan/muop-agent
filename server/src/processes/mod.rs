//! Task manager cho máy SSH đã lưu (và "Máy này").
//!
//! - Đọc danh sách tiến trình kèm CPU và RAM của máy bằng `sample.sh` (chạy qua stdin của shell trên máy đích).
//! - Dừng tiến trình (`TERM` hoặc `KILL`). Chạy bằng quyền của user SSH trước. Nếu hệ thống từ chối (tiến trình
//!   của user khác) thì dùng `sudo -S`:
//!   1. mật khẩu người dùng vừa nhập (nếu có), 2. không có thì mật khẩu đã lưu của máy,
//!   3. không có/sai hết thì trả `needsPassword` để app hỏi lại. Mật khẩu nhập tay không được lưu vào máy.
//!   Mật khẩu luôn đi qua stdin của lệnh, không xuất hiện trong dòng lệnh hay log.
//! - Cập nhật realtime qua socket: xem [`watch`].

pub mod conn;
pub mod watch;

use crate::models::{
    CpuCoreDto, ProcessKillRequest, ProcessKillResponse, ProcessRowDto, ProcessSnapshotDto,
};
use std::time::Duration;

/// Script thu thập tiến trình (xem đầu file để biết định dạng đầu ra)
const SAMPLE_SCRIPT: &str = include_str!("sample.sh");
const SAMPLE_TIMEOUT: Duration = Duration::from_secs(30);
const KILL_TIMEOUT: Duration = Duration::from_secs(20);
/// Chỉ cho phép hai tín hiệu: không cho gửi tín hiệu tùy ý
const ALLOWED_SIGNALS: [&str; 2] = ["TERM", "KILL"];

/// Ảnh chụp tiến trình hiện tại của máy
pub async fn snapshot(host_id: i64) -> Result<ProcessSnapshotDto, String> {
    let row = crate::infra::store::get_ssh_host(host_id).ok_or("Không tìm thấy máy SSH")?;
    let out = conn::run(&row, "sh -s", Some(SAMPLE_SCRIPT), SAMPLE_TIMEOUT).await?;
    match parse_sample(&out.stdout) {
        Some(sample) => Ok(ProcessSnapshotDto {
            host_id,
            host_name: row.name.clone(),
            sampled_at: chrono::Utc::now().to_rfc3339(),
            cpu_count: sample.cpu_count,
            mem_total_kb: sample.mem_total_kb,
            cpu_cores: sample.cpu_cores,
            cpu_total_pct: sample.cpu_total_pct,
            processes: sample.processes,
        }),
        None => Err(last_line(&out.stderr)
            .unwrap_or_else(|| "Không đọc được danh sách tiến trình trên máy".into())),
    }
}

/// Kết quả phân tích đầu ra của `sample.sh`
#[derive(Debug, Clone, PartialEq)]
pub struct ParsedSample {
    pub cpu_count: u32,
    pub mem_total_kb: u64,
    pub cpu_total_pct: f64,
    pub cpu_cores: Vec<CpuCoreDto>,
    pub processes: Vec<ProcessRowDto>,
}

/// Đọc đầu ra của `sample.sh`: dòng `H|` (số nhân, RAM tổng), `C|` (CPU theo nhân) và `P|` (tiến trình).
/// Trả về `None` nếu thiếu dòng `H|` (lệnh lỗi hoặc shell không chạy được script).
pub fn parse_sample(stdout: &str) -> Option<ParsedSample> {
    let mut header: Option<(u32, u64)> = None;
    let mut cpu_total_pct = -1.0;
    let mut cpu_cores = Vec::new();
    let mut processes = Vec::new();
    for line in stdout.lines() {
        if let Some(rest) = line.strip_prefix("H|") {
            // H|clk|cpus|mem_total_kb|interval
            let f: Vec<&str> = rest.split('|').collect();
            if f.len() >= 3 {
                header = Some((f[1].parse().unwrap_or(0), f[2].parse().unwrap_or(0)));
            }
        } else if let Some(rest) = line.strip_prefix("C|") {
            // C|nhan|pct: "all" là tổng cả máy, còn lại là số thứ tự nhân
            let f: Vec<&str> = rest.split('|').collect();
            if f.len() != 2 {
                continue;
            }
            let Ok(pct) = f[1].parse::<f64>() else {
                continue;
            };
            if f[0] == "all" {
                cpu_total_pct = pct;
            } else if let Ok(index) = f[0].parse::<u32>() {
                cpu_cores.push(CpuCoreDto {
                    index,
                    usage_pct: pct,
                });
            }
        } else if let Some(rest) = line.strip_prefix("P|") {
            // P|pid|ppid|user|state|cpu|rss_kb|mem|elapsed|command (lệnh là trường cuối, có thể chứa `|`)
            let f: Vec<&str> = rest.splitn(9, '|').collect();
            if f.len() != 9 {
                continue;
            }
            let Ok(pid) = f[0].parse::<u32>() else {
                continue;
            };
            processes.push(ProcessRowDto {
                pid,
                ppid: f[1].parse().unwrap_or(0),
                user: f[2].to_string(),
                state: f[3].to_string(),
                cpu_pct: f[4].parse().unwrap_or(0.0),
                rss_kb: f[5].parse().unwrap_or(0),
                mem_pct: f[6].parse().unwrap_or(0.0),
                elapsed_secs: f[7].parse().unwrap_or(0),
                command: f[8].to_string(),
            });
        }
    }
    cpu_cores.sort_by_key(|c| c.index);
    header.map(|(cpus, mem)| ParsedSample {
        cpu_count: cpus,
        mem_total_kb: mem,
        cpu_total_pct,
        cpu_cores,
        processes,
    })
}

/// Dừng tiến trình. Luôn trả về ảnh chụp mới (đối soát) khi đọc được, kể cả khi lỗi.
pub async fn kill(req: &ProcessKillRequest) -> ProcessKillResponse {
    let Some(row) = crate::infra::store::get_ssh_host(req.host_id) else {
        return failed("Không tìm thấy máy SSH".into(), None);
    };
    if !ALLOWED_SIGNALS.contains(&req.signal.as_str()) {
        return failed(
            "Chỉ hỗ trợ kết thúc (TERM) hoặc buộc dừng (KILL)".into(),
            None,
        );
    }
    if req.pid <= 1 {
        return failed(
            "Không dừng được tiến trình hệ thống (PID 0 hoặc 1)".into(),
            None,
        );
    }
    let signal = req.signal.as_str();
    let pid = req.pid;

    // Bước 1: quyền của user SSH
    let plain = format!("kill -s {signal} {pid} 2>&1; echo RC:$?");
    let first = match conn::run(&row, &plain, None, KILL_TIMEOUT).await {
        Ok(out) => classify_kill(&out.stdout),
        Err(e) => KillStep::Failed(e),
    };
    match first {
        KillStep::Done => return done(req.host_id).await,
        KillStep::Failed(e) => return failed(e, snapshot_of(req.host_id).await),
        KillStep::NoPermission => {}
    }

    // Bước 2: sudo không cần mật khẩu (NOPASSWD) thì dùng luôn, không hỏi
    let nopass = format!("sudo -n kill -s {signal} {pid} 2>&1; echo RC:$?");
    if let Ok(out) = conn::run(&row, &nopass, None, KILL_TIMEOUT).await {
        match classify_sudo(&out.stdout) {
            SudoStep::Done => return done(req.host_id).await,
            SudoStep::Denied => {
                return failed(
                    "Tài khoản SSH không có quyền sudo trên máy này".into(),
                    snapshot_of(req.host_id).await,
                )
            }
            // Cần mật khẩu (hoặc lỗi khác): thử bước sudo có mật khẩu bên dưới
            SudoStep::WrongPassword | SudoStep::Failed(_) => {}
        }
    }

    // Bước 3: sudo với mật khẩu người dùng vừa nhập, hoặc mật khẩu đã lưu của máy
    let (password, typed) = if !req.password.is_empty() {
        (req.password.as_str(), true)
    } else if !row.password.is_empty() {
        (row.password.as_str(), false)
    } else {
        return needs_password(String::new());
    };
    let sudo = format!("sudo -S -p '' kill -s {signal} {pid} 2>&1; echo RC:$?");
    let stdin = format!("{password}\n");
    match conn::run(&row, &sudo, Some(&stdin), KILL_TIMEOUT).await {
        Ok(out) => match classify_sudo(&out.stdout) {
            SudoStep::Done => done(req.host_id).await,
            SudoStep::WrongPassword => needs_password(if typed {
                "Mật khẩu sudo không đúng, vui lòng nhập lại".into()
            } else {
                "Mật khẩu đã lưu của máy không dùng được làm mật khẩu sudo. Vui lòng nhập mật khẩu sudo"
                    .into()
            }),
            SudoStep::Denied => failed(
                "Tài khoản SSH không có quyền sudo trên máy này".into(),
                snapshot_of(req.host_id).await,
            ),
            SudoStep::Failed(e) => failed(e, snapshot_of(req.host_id).await),
        },
        Err(e) => failed(e, snapshot_of(req.host_id).await),
    }
}

#[derive(Debug, PartialEq)]
enum KillStep {
    Done,
    NoPermission,
    Failed(String),
}

/// Đọc kết quả `kill -s SIG PID 2>&1; echo RC:$?`
fn classify_kill(stdout: &str) -> KillStep {
    if stdout.lines().any(|l| l.trim() == "RC:0") {
        return KillStep::Done;
    }
    // Tiến trình đã thoát trước khi gửi tín hiệu: coi như xong
    if stdout.contains("No such process") {
        return KillStep::Done;
    }
    if stdout.contains("Operation not permitted") || stdout.contains("Permission denied") {
        return KillStep::NoPermission;
    }
    KillStep::Failed(last_line(stdout).unwrap_or_else(|| "Không dừng được tiến trình".into()))
}

#[derive(Debug, PartialEq)]
enum SudoStep {
    Done,
    WrongPassword,
    Denied,
    Failed(String),
}

/// Đọc kết quả `sudo -S -p '' kill ...; echo RC:$?`
fn classify_sudo(stdout: &str) -> SudoStep {
    if stdout.lines().any(|l| l.trim() == "RC:0") {
        return SudoStep::Done;
    }
    let lower = stdout.to_lowercase();
    if lower.contains("sorry, try again")
        || lower.contains("incorrect password")
        || lower.contains("no password was provided")
        || lower.contains("authentication failed")
    {
        return SudoStep::WrongPassword;
    }
    if lower.contains("not in the sudoers") || lower.contains("is not allowed to execute") {
        return SudoStep::Denied;
    }
    if lower.contains("no such process") {
        return SudoStep::Done;
    }
    SudoStep::Failed(
        last_line(stdout).unwrap_or_else(|| "Không dừng được tiến trình bằng sudo".into()),
    )
}

/// Dòng cuối có chữ, bỏ dòng `RC:` (dùng làm thông báo lỗi)
fn last_line(s: &str) -> Option<String> {
    s.lines()
        .map(|l| l.trim())
        .filter(|l| !l.is_empty() && !l.starts_with("RC:"))
        .last()
        .map(|l| l.to_string())
}

async fn snapshot_of(host_id: i64) -> Option<ProcessSnapshotDto> {
    snapshot(host_id).await.ok()
}

async fn done(host_id: i64) -> ProcessKillResponse {
    ProcessKillResponse {
        ok: true,
        error: String::new(),
        needs_password: false,
        password_kind: String::new(),
        snapshot: snapshot_of(host_id).await,
    }
}

fn failed(error: String, snapshot: Option<ProcessSnapshotDto>) -> ProcessKillResponse {
    ProcessKillResponse {
        ok: false,
        error,
        needs_password: false,
        password_kind: String::new(),
        snapshot,
    }
}

fn needs_password(error: String) -> ProcessKillResponse {
    ProcessKillResponse {
        ok: false,
        error,
        needs_password: true,
        password_kind: "sudo".into(),
        snapshot: None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_header_and_rows_with_pipes_in_command() {
        let out = "H|100|8|16000000|1.02\n\
P|42|1|john|S|12.5|2048|0.1|3600|python3 -c 'a|b'\n\
P|7|0|root|Ss|0.0|1024|0.0|99|/sbin/init\n\
garbage line\n";
        let sample = parse_sample(out).expect("có dòng H");
        let (cpus, mem, rows) = (sample.cpu_count, sample.mem_total_kb, sample.processes);
        assert_eq!((cpus, mem), (8, 16_000_000));
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].pid, 42);
        assert_eq!(rows[0].user, "john");
        assert_eq!(rows[0].cpu_pct, 12.5);
        assert_eq!(rows[0].command, "python3 -c 'a|b'");
        assert_eq!(rows[1].ppid, 0);
        assert_eq!(rows[1].elapsed_secs, 99);
    }

    #[test]
    fn parses_per_core_cpu_lines() {
        let out = "H|100|4|16000000|1.0\n\
C|all|37.5\n\
C|2|50.0\n\
C|0|25.0\n\
C|1|37.4\n\
C|x|1.0\n";
        let sample = parse_sample(out).expect("có dòng H");
        assert_eq!(sample.cpu_total_pct, 37.5);
        let cores: Vec<(u32, f64)> = sample
            .cpu_cores
            .iter()
            .map(|c| (c.index, c.usage_pct))
            .collect();
        assert_eq!(
            cores,
            vec![(0, 25.0), (1, 37.4), (2, 50.0)],
            "theo thứ tự nhân"
        );
    }

    #[test]
    fn no_core_lines_means_empty_core_list() {
        let sample = parse_sample("H|1|1|1000|1\n").expect("có dòng H");
        assert!(sample.cpu_cores.is_empty());
        assert_eq!(sample.cpu_total_pct, -1.0);
    }

    #[test]
    fn missing_header_means_script_failed() {
        assert!(parse_sample("bash: sh: not found\n").is_none());
    }

    #[test]
    fn kill_classification() {
        assert_eq!(classify_kill("RC:0\n"), KillStep::Done);
        assert_eq!(
            classify_kill("sh: kill: (99) - Operation not permitted\nRC:1\n"),
            KillStep::NoPermission
        );
        assert_eq!(
            classify_kill("sh: kill: (99) - No such process\nRC:1\n"),
            KillStep::Done
        );
        assert_eq!(
            classify_kill("boom\nRC:1\n"),
            KillStep::Failed("boom".into())
        );
    }

    #[test]
    fn sudo_classification() {
        assert_eq!(classify_sudo("RC:0\n"), SudoStep::Done);
        assert_eq!(
            classify_sudo("Sorry, try again.\nsudo: 1 incorrect password attempt\nRC:1\n"),
            SudoStep::WrongPassword
        );
        assert_eq!(
            classify_sudo("sudo: no password was provided\nRC:1\n"),
            SudoStep::WrongPassword
        );
        assert_eq!(
            classify_sudo("john is not in the sudoers file.\nRC:1\n"),
            SudoStep::Denied
        );
    }

    #[test]
    fn rejects_signals_other_than_term_and_kill() {
        assert!(!ALLOWED_SIGNALS.contains(&"HUP"));
        assert!(ALLOWED_SIGNALS.contains(&"KILL"));
    }
}
