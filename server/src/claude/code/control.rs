//! Kênh điều khiển (control protocol) của Claude Code CLI cho các truy vấn KHÔNG tạo lượt chat.
//!
//! Giống SDK mà extension Claude Code dùng: CLI chạy ở chế độ stream-json (không `-p`), server ghi
//! `control_request` lên stdin và đọc `control_response` từ stdout. Dùng để lấy:
//! - `initialize`: danh sách model (`models`), tài khoản (`account`). Không gọi model nên không tốn token.
//! - `get_usage`: cửa sổ giới hạn 5 giờ / tuần (`rate_limits`). Không gọi model.
//!
//! Mỗi truy vấn chạy một tiến trình CLI ngắn: gửi các yêu cầu theo thứ tự, đóng stdin và chờ CLI thoát.
//! Không có lượt nào, nên không có phiên nào được ghi vào `~/.claude/projects` (`--no-session-persistence`).

use super::cli::{claude_bin_for, normalize_account_id};
use crate::cli_sandbox::{self, CliKind};
use serde_json::{json, Value};
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

/// Thời gian tối đa cho cả truy vấn (CLI khởi động + các yêu cầu)
const QUERY_TIMEOUT: Duration = Duration::from_secs(30);
/// Thư mục rỗng bên trong HOME riêng của sandbox làm `cwd` cho truy vấn control không theo project
/// (không dùng `app_data_dir()` vì bị `--bind <profile>/home $HOME` che khuất — spike S1 §2).
const SANDBOX_CONTROL_CWD_REL: &str = ".cache/muop-control-cwd";

/// Kết quả: `response` của `initialize` và phản hồi của từng yêu cầu con theo thứ tự đã gửi.
pub struct ControlReplies {
    pub init: Value,
    pub replies: Vec<(String, Result<Value, String>)>,
}

/// Tham số cơ bản cho mọi truy vấn control: stream-json hai chiều và không ghi transcript.
const CONTROL_BASE_ARGS: &[&str] = &[
    "--output-format",
    "stream-json",
    "--verbose",
    "--input-format",
    "stream-json",
    "--no-session-persistence",
];

/// Chạy `initialize` rồi lần lượt các subtype trong `subtypes` (ví dụ `"get_usage"`) trên tài khoản chính.
/// Lỗi khi không chạy được CLI hoặc hết thời gian thì trả `Err`.
pub fn query(subtypes: &[&str]) -> Result<ControlReplies, String> {
    query_for(None, subtypes)
}

/// Giống [`query`] nhưng chạy cho tài khoản chỉ định (`None` / `"main"` = tài khoản chính,
/// `Some(id)` = tài khoản sandbox bọc `bwrap`). Không gọi model, không ghi transcript.
pub fn query_for(account: Option<&str>, subtypes: &[&str]) -> Result<ControlReplies, String> {
    match normalize_account_id(account) {
        None => {
            // Thư mục dữ liệu của server, không phải project: CLI không đọc CLAUDE.md của một project nào
            let cwd = crate::infra::paths::app_data_dir();
            query_with(None, &[], &cwd.to_string_lossy(), false, subtypes)
        }
        Some(id) => query_with(Some(id), &[], "", false, subtypes),
    }
}

/// Giống [`query`] nhưng nạp lại một conversation (`--resume <id>`) trong thư mục `cwd` của nó trên
/// tài khoản chính, để các truy vấn phụ thuộc phiên (ví dụ `get_context_usage`) tính trên đúng lịch sử,
/// CLAUDE.md, skill và MCP. `extra_args` là tham số thêm (model, `--resume`, `--add-dir`...).
/// Không gọi model, không ghi transcript.
pub fn query_session(
    extra_args: &[String],
    cwd: &str,
    subtypes: &[&str],
) -> Result<ControlReplies, String> {
    query_session_for(None, extra_args, cwd, subtypes)
}

/// Giống [`query_session`] nhưng hỗ trợ tài khoản sandbox (`Some(id)` bọc `bwrap` và bind chỉ đọc
/// thư mục `cwd` cùng các `--add-dir` trong `extra_args`). Không ghi transcript.
pub fn query_session_for(
    account: Option<&str>,
    extra_args: &[String],
    cwd: &str,
    subtypes: &[&str],
) -> Result<ControlReplies, String> {
    query_with(
        normalize_account_id(account),
        extra_args,
        cwd,
        true,
        subtypes,
    )
}

/// Dựng [`cli_sandbox::BindSpec`] cho truy vấn control trong sandbox của `profile`.
///
/// - Khi `bind_session_cwd = false` ([`query_for`]): đặt `--chdir` vào thư mục rỗng
///   `<host_home>/.cache/muop-control-cwd` (nằm trong HOME riêng, không dùng `app_data_dir()`).
/// - Khi `bind_session_cwd = true` ([`query_session_for`]): gắn chỉ đọc `cwd` (và các `--add-dir`
///   tuyệt đối trong `extra_args`) rồi đặt `--chdir` vào `cwd` để `get_context_usage` đọc đúng
///   `CLAUDE.md`, skill và MCP của project.
fn control_sandbox_spec(
    profile: &cli_sandbox::SandboxProfile,
    extra_args: &[String],
    cwd: &str,
    bind_session_cwd: bool,
) -> cli_sandbox::BindSpec {
    let mut spec = cli_sandbox::spec_for_short_query(CliKind::Claude, profile);
    let empty_cwd_in_sandbox = profile.host_home().join(SANDBOX_CONTROL_CWD_REL);
    if bind_session_cwd {
        let cwd_path = Path::new(cwd);
        if !cwd.is_empty() && cwd_path.is_absolute() {
            spec.extra_ro_binds.push(cwd_path.to_path_buf());
            spec.chdir = Some(cwd_path.to_path_buf());
        } else {
            spec.chdir = Some(empty_cwd_in_sandbox);
        }
        // Gắn chỉ đọc mọi đường dẫn truyền qua `--add-dir <path>` để CLI đọc được CLAUDE.md/memory
        let mut iter = extra_args.iter();
        while let Some(arg) = iter.next() {
            let dir = if arg == "--add-dir" {
                iter.next().map(String::as_str)
            } else {
                arg.strip_prefix("--add-dir=")
            };
            if let Some(d) = dir.map(str::trim).filter(|s| !s.is_empty()) {
                let p = PathBuf::from(d);
                if p.is_absolute() && !spec.extra_ro_binds.contains(&p) {
                    spec.extra_ro_binds.push(p);
                }
            }
        }
    } else {
        spec.chdir = Some(empty_cwd_in_sandbox);
    }
    spec
}

fn build_control_command(
    account: Option<&str>,
    bin: &str,
    extra_args: &[String],
    cwd: &str,
    bind_session_cwd: bool,
) -> Result<Command, String> {
    let mut all_args: Vec<String> = CONTROL_BASE_ARGS.iter().map(|s| (*s).to_string()).collect();
    all_args.extend(extra_args.iter().cloned());

    let mut cmd = match normalize_account_id(account) {
        None => {
            let mut c = Command::new(bin);
            c.args(&all_args);
            if !cwd.is_empty() {
                c.current_dir(cwd);
            }
            c
        }
        Some(id) => {
            if !cli_sandbox::is_supported() {
                return Err(cli_sandbox::LINUX_ONLY_ERR.to_string());
            }
            let profile = cli_sandbox::profile_for(CliKind::Claude, id)?;
            profile.ensure_dirs()?;
            let empty_cwd_host = profile.home_dir().join(SANDBOX_CONTROL_CWD_REL);
            std::fs::create_dir_all(&empty_cwd_host).map_err(|e| {
                format!(
                    "Không tạo được thư mục làm việc control {}: {e}",
                    empty_cwd_host.display()
                )
            })?;
            let spec = control_sandbox_spec(&profile, extra_args, cwd, bind_session_cwd);
            cli_sandbox::wrap_cli_command(CliKind::Claude, id, bin, &all_args, &spec)?
        }
    };
    cmd.stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    Ok(cmd)
}

fn query_with(
    account: Option<&str>,
    extra_args: &[String],
    cwd: &str,
    bind_session_cwd: bool,
    subtypes: &[&str],
) -> Result<ControlReplies, String> {
    let bin = claude_bin_for(account)?;
    let is_sandbox = normalize_account_id(account).is_some();
    let mut child = build_control_command(account, &bin, extra_args, cwd, bind_session_cwd)?
        .spawn()
        .map_err(|e| format!("Không chạy được Claude Code CLI: {e}"))?;

    let result = run(&mut child, subtypes);
    // Đóng stdin để CLI thoát; nếu còn sống sau một lúc thì dừng (truy vấn này không chạy tool)
    drop(child.stdin.take());
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break,
            _ if Instant::now() >= deadline => {
                // Tiến trình sandbox có process_group(0): dừng cả nhóm bwrap để không sót inner bwrap
                #[cfg(unix)]
                if is_sandbox {
                    let pgid = child.id() as libc::pid_t;
                    if pgid > 0 {
                        // SAFETY: pgid là nhóm riêng tạo bởi process_group(0) của chính child này.
                        unsafe {
                            libc::killpg(pgid, libc::SIGKILL);
                        }
                    }
                }
                let _ = child.kill();
                let _ = child.wait();
                break;
            }
            _ => thread::sleep(Duration::from_millis(50)),
        }
    }
    result
}

fn run(child: &mut Child, subtypes: &[&str]) -> Result<ControlReplies, String> {
    let stdout = child.stdout.take().ok_or("không đọc được stdout của CLI")?;
    let (tx, rx) = mpsc::channel::<String>();
    thread::spawn(move || {
        for line in BufReader::new(stdout).lines().map_while(Result::ok) {
            if tx.send(line).is_err() {
                break;
            }
        }
    });
    let stdin = child.stdin.as_mut().ok_or("không ghi được stdin của CLI")?;
    let deadline = Instant::now() + QUERY_TIMEOUT;

    let init_id = "init-1";
    send_request(stdin, init_id, &json!({ "subtype": "initialize" }))?;
    let init = wait_reply(&rx, init_id, deadline)??;

    let mut replies = Vec::new();
    for (n, sub) in subtypes.iter().enumerate() {
        let id = format!("{sub}-{}", n + 1);
        send_request(stdin, &id, &json!({ "subtype": sub }))?;
        let reply = wait_reply(&rx, &id, deadline).and_then(|r| r.map_err(|e| e.to_string()));
        replies.push((sub.to_string(), reply));
    }
    Ok(ControlReplies { init, replies })
}

fn send_request(stdin: &mut impl Write, request_id: &str, request: &Value) -> Result<(), String> {
    let line = json!({
        "type": "control_request",
        "request_id": request_id,
        "request": request,
    });
    stdin
        .write_all(format!("{line}\n").as_bytes())
        .and_then(|_| stdin.flush())
        .map_err(|e| format!("Không gửi được yêu cầu tới Claude Code CLI: {e}"))
}

/// Chờ `control_response` có đúng `request_id`. Bỏ qua các dòng khác (sự kiện khởi động của CLI).
fn wait_reply(
    rx: &mpsc::Receiver<String>,
    request_id: &str,
    deadline: Instant,
) -> Result<Result<Value, String>, String> {
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err("Claude Code CLI không trả lời kịp".into());
        }
        let line = rx
            .recv_timeout(left)
            .map_err(|_| "Claude Code CLI không trả lời kịp".to_string())?;
        if let Some(reply) = parse_control_response(&line, request_id) {
            return Ok(reply);
        }
    }
}

/// Phân tích một dòng stdout: nếu là `control_response` của `request_id` thì trả về nội dung
/// (`Ok(response)` khi thành công, `Err(message)` khi CLI báo lỗi). Các dòng khác trả về `None`.
pub(crate) fn parse_control_response(
    line: &str,
    request_id: &str,
) -> Option<Result<Value, String>> {
    let v: Value = serde_json::from_str(line.trim()).ok()?;
    if v.get("type").and_then(Value::as_str) != Some("control_response") {
        return None;
    }
    let resp = v.get("response")?;
    if resp.get("request_id").and_then(Value::as_str) != Some(request_id) {
        return None;
    }
    match resp.get("subtype").and_then(Value::as_str) {
        Some("success") => Some(Ok(resp.get("response").cloned().unwrap_or(Value::Null))),
        _ => Some(Err(resp
            .get("error")
            .and_then(Value::as_str)
            .unwrap_or("lỗi không rõ")
            .to_string())),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn success_reply_returns_response_body() {
        let line = r#"{"type":"control_response","response":{"subtype":"success","request_id":"init-1","response":{"models":[]}}}"#;
        let got = parse_control_response(line, "init-1").expect("khớp id");
        assert_eq!(got.unwrap()["models"], json!([]));
    }

    #[test]
    fn error_reply_returns_message() {
        let line = r#"{"type":"control_response","response":{"subtype":"error","request_id":"get_usage-2","error":"Not logged in"}}"#;
        let got = parse_control_response(line, "get_usage-2").expect("khớp id");
        assert_eq!(got.unwrap_err(), "Not logged in");
    }

    #[test]
    fn other_lines_and_other_ids_are_ignored() {
        let other = r#"{"type":"control_response","response":{"subtype":"success","request_id":"x","response":{}}}"#;
        assert!(parse_control_response(other, "init-1").is_none());
        assert!(
            parse_control_response(r#"{"type":"system","subtype":"init"}"#, "init-1").is_none()
        );
        assert!(parse_control_response("không phải JSON", "init-1").is_none());
    }

    #[test]
    fn control_sandbox_spec_uses_empty_cwd_in_profile_home_not_app_data() {
        let profile = cli_sandbox::profile_with_base_dir(
            CliKind::Claude,
            "sb-0123456789ab",
            Path::new("/home/tester/.local/share/muop-agent"),
            PathBuf::from("/home/tester"),
        )
        .unwrap();
        let spec = control_sandbox_spec(&profile, &[], "", false);
        assert!(spec.die_with_parent);
        assert!(!spec.use_keyring);
        assert_eq!(
            spec.chdir.as_deref(),
            Some(Path::new("/home/tester/.cache/muop-control-cwd"))
        );
        assert!(spec.project_dirs.is_empty());
    }

    #[test]
    fn control_sandbox_spec_for_session_binds_cwd_and_add_dirs_readonly() {
        let profile = cli_sandbox::profile_with_base_dir(
            CliKind::Claude,
            "sb-0123456789ab",
            Path::new("/home/tester/.local/share/muop-agent"),
            PathBuf::from("/home/tester"),
        )
        .unwrap();
        let extra = vec![
            "--resume".to_string(),
            "conv-1".to_string(),
            "--add-dir".to_string(),
            "/work/extra-a".to_string(),
            "--add-dir=/work/extra-b".to_string(),
        ];
        let spec = control_sandbox_spec(&profile, &extra, "/work/proj", true);
        assert!(spec.die_with_parent);
        assert_eq!(spec.chdir.as_deref(), Some(Path::new("/work/proj")));
        assert!(spec.extra_ro_binds.contains(&PathBuf::from("/work/proj")));
        assert!(spec
            .extra_ro_binds
            .contains(&PathBuf::from("/work/extra-a")));
        assert!(spec
            .extra_ro_binds
            .contains(&PathBuf::from("/work/extra-b")));
        // Truy vấn control không gắn project đọc-ghi
        assert!(spec.project_dirs.is_empty());
    }

    #[test]
    fn build_control_command_for_main_runs_claude_directly_without_persistence() {
        let cmd = build_control_command(
            None,
            "/usr/bin/claude",
            &["--model".into(), "x".into()],
            "/tmp",
            false,
        )
        .unwrap();
        assert_eq!(cmd.get_program(), "/usr/bin/claude");
        let argv: Vec<String> = cmd
            .get_args()
            .map(|a| a.to_string_lossy().into_owned())
            .collect();
        assert!(argv.contains(&"--no-session-persistence".to_string()));
        assert!(argv.contains(&"--input-format".to_string()));
        assert!(argv.contains(&"--output-format".to_string()));
        assert_eq!(cmd.get_current_dir(), Some(Path::new("/tmp")));
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn sandbox_control_command_wraps_with_bwrap_and_no_persistence() {
        if cli_sandbox::bwrap_bin().is_err() {
            return;
        }
        let base = std::env::temp_dir().join(format!(
            "muop-control-sb-test-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        let profile = cli_sandbox::profile_with_base_dir(
            CliKind::Claude,
            "sb-aabbccddeeff",
            &base,
            PathBuf::from("/home/tester"),
        )
        .unwrap();
        profile.ensure_dirs().unwrap();
        let extra = vec!["--resume".to_string(), "sess-9".to_string()];
        let mut all_args: Vec<String> =
            CONTROL_BASE_ARGS.iter().map(|s| (*s).to_string()).collect();
        all_args.extend(extra.iter().cloned());
        let spec = control_sandbox_spec(&profile, &extra, "/tmp", true);
        let cmd = cli_sandbox::wrap_cli_command_for_profile(
            CliKind::Claude,
            &profile,
            "/usr/bin/claude",
            &all_args,
            &spec,
            &[],
        )
        .unwrap();
        let prog = cmd.get_program().to_string_lossy().into_owned();
        assert!(prog.ends_with("bwrap"), "phải chạy qua bwrap: {prog}");
        let argv: Vec<String> = cmd
            .get_args()
            .map(|a| a.to_string_lossy().into_owned())
            .collect();
        let sep = argv.iter().position(|a| a == "--").expect("phải có --");
        let after = &argv[sep + 1..];
        assert_eq!(after[0], "/usr/bin/claude");
        assert!(after.contains(&"--no-session-persistence".to_string()));
        assert!(after.contains(&"--resume".to_string()));
        assert!(argv.contains(&"--die-with-parent".to_string()));
        let _ = std::fs::remove_dir_all(&base);
    }
}
