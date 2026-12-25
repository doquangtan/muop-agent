//! Phiên terminal SSH tương tác: `ssh -tt` chạy trên một PTY của server.
//!
//! - Mỗi phiên có một PTY (master/slave). `ssh` nhận slave làm stdin/stdout/stderr và controlling terminal.
//! - Thread đọc master đẩy dữ liệu ra client qua Socket.IO (`ssh:data`), mã hóa base64.
//! - Client gửi phím (`ssh:input`), đổi kích thước (`ssh:resize`), đóng (`ssh:close`).
//! - Khi `ssh` hỏi mật khẩu trên PTY ([`super::prompt`]): mật khẩu đã lưu được gửi tự động; nếu chưa có,
//!   server phát `ssh:password:request` và chờ client gửi `ssh:password`.
//! - Dữ liệu chỉ phát tới room `ssh:<sessionId>`, mà chỉ socket mở phiên mới join vào.

use super::prompt::{PromptDetector, PromptKind, Signal, Source};
use crate::chat::AppState;
use crate::infra::store;
use crate::infra::store::SshHostRow;
use base64::{engine::general_purpose::STANDARD as B64, Engine};
use serde::Serialize;
use serde_json::json;
use socketioxide::SocketIo;
use std::collections::{HashMap, VecDeque};
use std::fs::{self, File};
use std::io::{Read, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};
use tokio::sync::mpsc;

/// Số phiên tối đa cùng lúc
const MAX_SESSIONS: usize = 8;
/// Đầu ra giữ lại để gắn lại phiên (khi app đã thoát)
const SCROLLBACK_BYTES: usize = 256 * 1024;
/// Phiên không có tương tác quá lâu thì tự đóng
pub const IDLE_TIMEOUT: Duration = Duration::from_secs(6 * 3600);
/// Số lần `ssh` được hỏi lại mật khẩu trong một phiên (lần sai thì ssh hỏi lại trên PTY)
const NUMBER_OF_PASSWORD_PROMPTS: u8 = 3;

struct TermSession {
    /// Đầu ghi vào PTY (cũng dùng cho ioctl đổi kích thước)
    master: File,
    pid: i32,
    tmp_dir: PathBuf,
    host_id: i64,
    host_name: String,
    started_at: String,
    last_active: Instant,
    /// Đầu ra gần nhất, gửi lại khi client gắn vào phiên
    scrollback: VecDeque<u8>,
    /// Theo dõi prompt mật khẩu. Không có với phiên không hỏi mật khẩu (agy đăng nhập...)
    detect_password: bool,
    prompt: PromptDetector,
    /// Đang chờ người dùng nhập mật khẩu (đã phát `ssh:password:request`)
    awaiting_password: bool,
    /// Thư mục làm việc ban đầu của phiên (rỗng với phiên SSH máy xa)
    cwd: String,
    /// Kênh phát sự kiện tới room của phiên (đồng bộ trạng thái mật khẩu đa tab)
    tx: mpsc::UnboundedSender<Event>,
}

/// Thông tin một phiên đang chạy (gửi xuống client)
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SshSessionInfo {
    pub session_id: String,
    pub host_id: i64,
    pub host_name: String,
    pub started_at: String,
    pub cwd: String,
    pub awaiting_password: bool,
    pub password_wrong: bool,
    pub password_kind: String,
}

/// Danh sách phiên đang chạy
pub fn list() -> Vec<SshSessionInfo> {
    let Ok(map) = sessions().lock() else {
        return Vec::new();
    };
    let mut items: Vec<SshSessionInfo> = map
        .iter()
        .map(|(id, s)| SshSessionInfo {
            session_id: id.clone(),
            host_id: s.host_id,
            host_name: s.host_name.clone(),
            started_at: s.started_at.clone(),
            cwd: s.cwd.clone(),
            awaiting_password: s.awaiting_password,
            password_wrong: s.prompt.rejected,
            password_kind: s.prompt.kind().label().to_string(),
        })
        .collect();
    items.sort_by(|a, b| a.started_at.cmp(&b.started_at));
    items
}

/// Kết quả gắn lại phiên: đầu ra đã đệm và trạng thái mật khẩu
pub struct AttachInfo {
    pub host_name: String,
    pub buffer: Vec<u8>,
    /// Đang chờ mật khẩu: client phải hiện hộp thoại nhập
    pub awaiting_password: bool,
    /// Lần nhập trước bị từ chối
    pub password_wrong: bool,
    /// Loại prompt đang chờ (`ssh` | `sudo`)
    pub password_kind: &'static str,
    /// Thư mục làm việc ban đầu của phiên
    pub cwd: String,
}

/// Đầu ra đã đệm của phiên, để client vẽ lại màn hình khi gắn vào. Đánh dấu phiên còn được dùng.
pub fn attach(session_id: &str) -> Result<AttachInfo, String> {
    let mut map = sessions().lock().map_err(|_| "Lỗi khóa phiên")?;
    let s = map.get_mut(session_id).ok_or("Phiên đã kết thúc")?;
    s.last_active = Instant::now();
    Ok(AttachInfo {
        host_name: s.host_name.clone(),
        buffer: s.scrollback.iter().copied().collect(),
        awaiting_password: s.awaiting_password,
        password_wrong: s.prompt.rejected,
        password_kind: s.prompt.kind().label(),
        cwd: s.cwd.clone(),
    })
}

/// Đóng các phiên không được dùng quá `IDLE_TIMEOUT`. Trả về số phiên đã yêu cầu đóng.
pub fn reap_idle() -> usize {
    let idle: Vec<String> = match sessions().lock() {
        Ok(map) => map
            .iter()
            .filter(|(_, s)| s.last_active.elapsed() > IDLE_TIMEOUT)
            .map(|(id, _)| id.clone())
            .collect(),
        Err(_) => return 0,
    };
    for id in &idle {
        close(id);
    }
    idle.len()
}

static SESSIONS: OnceLock<Mutex<HashMap<String, TermSession>>> = OnceLock::new();

fn sessions() -> &'static Mutex<HashMap<String, TermSession>> {
    SESSIONS.get_or_init(|| Mutex::new(HashMap::new()))
}

#[derive(Debug, PartialEq, Eq)]
enum Event {
    Data(Vec<u8>),
    /// Trạng thái chờ mật khẩu thay đổi (`awaiting: true` khi cần nhập, `false` khi đã gửi/hủy)
    PasswordRequest {
        awaiting: bool,
        wrong: bool,
        kind: PromptKind,
    },
    Closed(Option<i32>),
}

pub fn new_session_id() -> String {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    format!("ssh-{}-{}", std::process::id(), nanos)
}

pub fn room_for(session_id: &str) -> String {
    format!("ssh:{session_id}")
}

fn clamp_size(cols: u16, rows: u16) -> (u16, u16) {
    (cols.clamp(10, 500), rows.clamp(4, 200))
}

fn make_private_dir() -> Option<PathBuf> {
    let dir = std::env::temp_dir().join(format!("muop-sshterm-{}", new_session_id()));
    fs::create_dir(&dir).ok()?;
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).ok()?;
    Some(dir)
}

fn winsize(cols: u16, rows: u16) -> libc::winsize {
    libc::winsize {
        ws_row: rows,
        ws_col: cols,
        ws_xpixel: 0,
        ws_ypixel: 0,
    }
}

/// Mở phiên `ssh -tt` chạy shell tương tác của user và chuyển tiếp dữ liệu tới room của phiên.
pub fn open(
    state: &AppState,
    session_id: &str,
    row: &SshHostRow,
    cols: u16,
    rows: u16,
    cwd: Option<&str>,
) -> Result<(), String> {
    // Máy này: shell của server trong PTY, không qua ssh
    if crate::ssh::hosts::is_local(row) {
        return open_local(
            state.io.clone(),
            session_id,
            &crate::ssh::hosts::local_shell(),
            &["-l", "-i"],
            &[],
            cols,
            rows,
            row.id,
            &row.name,
            cwd,
        );
    }
    open_with(state.io.clone(), session_id, row, cols, rows, None)
}

/// Như [`open`], nhưng chạy `remote_command` trên máy đích thay cho shell (ví dụ `exec '/path/agy'`).
pub fn open_with(
    io: SocketIo,
    session_id: &str,
    row: &SshHostRow,
    cols: u16,
    rows: u16,
    remote_command: Option<String>,
) -> Result<(), String> {
    if row.username.is_empty() || row.host.is_empty() {
        return Err("Thiếu host hoặc username".into());
    }
    {
        let map = sessions().lock().map_err(|_| "Lỗi khóa phiên")?;
        if map.len() >= MAX_SESSIONS {
            return Err("Đã đạt số phiên SSH tối đa".into());
        }
    }

    let tmp_dir = make_private_dir().ok_or("Không tạo được thư mục tạm")?;
    let cleanup = |dir: &PathBuf| {
        let _ = fs::remove_dir_all(dir);
    };

    let number_of_prompts = format!("NumberOfPasswordPrompts={NUMBER_OF_PASSWORD_PROMPTS}");
    let mut cmd = Command::new("ssh");
    cmd.arg("-tt")
        .arg("-p")
        .arg(row.port.to_string())
        .args(["-o", "StrictHostKeyChecking=accept-new"])
        .args(["-o", "ConnectTimeout=10"])
        .args(["-o", number_of_prompts.as_str()])
        // Không dùng askpass: mật khẩu được trả lời trên PTY (xem `PromptDetector`)
        .env("SSH_ASKPASS_REQUIRE", "never");

    if !row.private_key.trim().is_empty() {
        let key_path = tmp_dir.join("key");
        let mut key = row.private_key.trim_end().to_string();
        key.push('\n');
        if fs::write(&key_path, key).is_err()
            || fs::set_permissions(&key_path, fs::Permissions::from_mode(0o600)).is_err()
        {
            cleanup(&tmp_dir);
            return Err("Không ghi được private key tạm".into());
        }
        cmd.arg("-i")
            .arg(&key_path)
            .args(["-o", "IdentitiesOnly=yes"]);
    } else {
        // Không có khóa: ssh hỏi mật khẩu trên PTY, server (hoặc người dùng) trả lời
        cmd.args(["-o", "PubkeyAuthentication=no"]).args([
            "-o",
            "PreferredAuthentications=password,keyboard-interactive",
        ]);
    }
    // Shell tương tác của user (đọc .bashrc) thay cho shell đăng nhập (chỉ đọc .bash_profile)
    cmd.arg(format!("{}@{}", row.username, row.host))
        .arg(remote_command.unwrap_or_else(|| "exec \"${SHELL:-/bin/sh}\" -i".to_string()))
        .env("TERM", "xterm-256color");

    spawn_pty(
        io,
        session_id,
        cmd,
        cols,
        rows,
        tmp_dir,
        row.id,
        row.name.clone(),
        Some(PromptKind::Ssh),
        String::new(),
    )
}

/// PTY, tiến trình con, đăng ký phiên và luồng đẩy dữ liệu tới client.
/// Dùng chung cho `ssh` (máy đích) và chương trình chạy trực tiếp trên server ([`open_local`]).
#[allow(clippy::too_many_arguments)]
fn spawn_pty(
    io: SocketIo,
    session_id: &str,
    mut cmd: Command,
    cols: u16,
    rows: u16,
    tmp_dir: PathBuf,
    host_id: i64,
    host_name: String,
    prompt_kind: Option<PromptKind>,
    cwd: String,
) -> Result<(), String> {
    let cleanup = |dir: &PathBuf| {
        let _ = fs::remove_dir_all(dir);
    };
    // PTY: master giữ ở server, slave làm stdio của ssh
    let (cols, rows) = clamp_size(cols, rows);
    let mut ws = winsize(cols, rows);
    let mut master_fd: libc::c_int = -1;
    let mut slave_fd: libc::c_int = -1;
    let rc = unsafe {
        libc::openpty(
            &mut master_fd,
            &mut slave_fd,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            &mut ws,
        )
    };
    if rc != 0 {
        cleanup(&tmp_dir);
        return Err("Không mở được PTY".into());
    }
    crate::infra::platform::set_cloexec(master_fd);
    crate::infra::platform::set_cloexec(slave_fd);
    let master = unsafe { OwnedFd::from_raw_fd(master_fd) };
    let slave = unsafe { OwnedFd::from_raw_fd(slave_fd) };
    let (slave_out, slave_err) = match (slave.try_clone(), slave.try_clone()) {
        (Ok(a), Ok(b)) => (a, b),
        _ => {
            cleanup(&tmp_dir);
            return Err("Không nhân được PTY".into());
        }
    };
    cmd.stdin(Stdio::from(slave))
        .stdout(Stdio::from(slave_out))
        .stderr(Stdio::from(slave_err));

    // Trong tiến trình con: tạo phiên mới và đặt PTY làm controlling terminal
    unsafe {
        cmd.pre_exec(|| {
            if libc::setsid() < 0 {
                return Err(std::io::Error::last_os_error());
            }
            if libc::ioctl(0, libc::TIOCSCTTY as _, 0) < 0 {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }

    let child: Child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) => {
            cleanup(&tmp_dir);
            return Err(format!("Không chạy được ssh: {e}"));
        }
    };
    let pid = child.id() as i32;
    let master = File::from(master);
    let reader = match master.try_clone() {
        Ok(r) => r,
        Err(_) => {
            unsafe { libc::kill(pid, libc::SIGKILL) };
            cleanup(&tmp_dir);
            return Err("Không đọc được PTY".into());
        }
    };

    let room = room_for(session_id);
    let host_label = host_name.clone();
    // Chuyển dữ liệu PTY và sự kiện đồng bộ mật khẩu tới client qua kênh bất đồng bộ
    let (tx, mut rx) = mpsc::unbounded_channel::<Event>();
    if let Ok(mut map) = sessions().lock() {
        map.insert(
            session_id.to_string(),
            TermSession {
                master,
                pid,
                tmp_dir: tmp_dir.clone(),
                host_id,
                host_name,
                started_at: chrono::Utc::now().to_rfc3339(),
                last_active: Instant::now(),
                scrollback: VecDeque::new(),
                detect_password: prompt_kind.is_some(),
                prompt: PromptDetector::new(prompt_kind.unwrap_or_default()),
                awaiting_password: false,
                cwd,
                tx: tx.clone(),
            },
        );
    }

    let sid_for_thread = session_id.to_string();
    std::thread::spawn(move || read_loop(sid_for_thread, reader, child, tx));

    let io_task = io;
    let sid = session_id.to_string();
    tokio::spawn(async move {
        while let Some(ev) = rx.recv().await {
            let Some(ns) = io_task.of("/") else {
                continue;
            };
            match ev {
                Event::Data(bytes) => {
                    let _ = ns.to(room.clone()).emit(
                        "ssh:data",
                        &json!({"sessionId": sid, "data": B64.encode(&bytes)}),
                    );
                }
                Event::PasswordRequest {
                    awaiting,
                    wrong,
                    kind,
                } => {
                    let _ = ns.to(room.clone()).emit(
                        "ssh:password:request",
                        &json!({
                            "sessionId": sid,
                            "hostId": host_id,
                            "hostName": host_label,
                            "awaiting": awaiting,
                            "wrong": wrong,
                            "kind": kind.label(),
                        }),
                    );
                }
                Event::Closed(code) => {
                    let _ = ns
                        .to(room.clone())
                        .emit("ssh:closed", &json!({"sessionId": sid, "exitCode": code}));
                    break;
                }
            }
        }
    });

    Ok(())
}

/// Chọn thư mục làm việc thực tế cho phiên local: ưu tiên `cwd` nếu là đường dẫn tuyệt đối tồn tại,
/// ngược lại fallback về `home` nếu là thư mục tồn tại.
fn resolve_local_cwd(cwd: Option<&str>, home: Option<&std::path::Path>) -> Option<PathBuf> {
    if let Some(raw) = cwd {
        let trimmed = raw.trim();
        if !trimmed.is_empty() {
            let path = std::path::Path::new(trimmed);
            if path.is_absolute() && path.is_dir() {
                return Some(path.to_path_buf());
            }
        }
    }
    home.filter(|p| p.is_dir()).map(|p| p.to_path_buf())
}

/// "SSH ảo": chạy `program` trực tiếp trong PTY của server, không qua `ssh`.
/// Tiến trình kế thừa môi trường của server (cùng keyring với các lệnh agy khác). Biến `SSH_*`
/// bị gỡ để agy không chuyển sang lưu token vào file ("file-based token storage because SSH session
/// detected"), nên token đăng nhập nằm đúng chỗ server đọc.
#[allow(clippy::too_many_arguments)]
pub fn open_local(
    io: SocketIo,
    session_id: &str,
    program: &std::path::Path,
    args: &[&str],
    envs: &[(&str, &str)],
    cols: u16,
    rows: u16,
    host_id: i64,
    host_name: &str,
    cwd: Option<&str>,
) -> Result<(), String> {
    {
        let map = sessions().lock().map_err(|_| "Lỗi khóa phiên")?;
        if map.len() >= MAX_SESSIONS {
            return Err("Đã đạt số phiên SSH tối đa".into());
        }
    }
    let tmp_dir = make_private_dir().ok_or("Không tạo được thư mục tạm")?;
    let mut cmd = Command::new(program);
    cmd.args(args)
        .env("SUDO_PROMPT", "[sudo] password: ")
        .envs(envs.iter().copied())
        .env("TERM", "xterm-256color")
        .env_remove("SSH_CLIENT")
        .env_remove("SSH_CONNECTION")
        .env_remove("SSH_TTY");
    let home = std::env::var_os("HOME").map(PathBuf::from);
    let effective_cwd = match resolve_local_cwd(cwd, home.as_deref()) {
        Some(dir) => {
            cmd.current_dir(&dir);
            dir.to_string_lossy().into_owned()
        }
        None => String::new(),
    };
    spawn_pty(
        io,
        session_id,
        cmd,
        cols,
        rows,
        tmp_dir,
        host_id,
        host_name.to_string(),
        // Shell của máy này: hỏi mật khẩu sudo (không hỏi ssh/passwd)
        Some(PromptKind::Sudo),
        effective_cwd,
    )
}

/// Đọc master cho tới khi PTY đóng, rồi thu hồi tiến trình và dọn phiên
fn read_loop(
    session_id: String,
    mut reader: File,
    mut child: Child,
    tx: mpsc::UnboundedSender<Event>,
) {
    let mut buf = [0u8; 8192];
    loop {
        match reader.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                if tx.send(Event::Data(buf[..n].to_vec())).is_err() {
                    break;
                }
                for ev in ingest_output(&session_id, &buf[..n]) {
                    if tx.send(ev).is_err() {
                        break;
                    }
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        }
    }
    let code = child.wait().ok().and_then(|s| s.code());
    let finished = sessions()
        .lock()
        .ok()
        .and_then(|mut map| map.remove(&session_id));
    if let Some(s) = finished {
        let _ = fs::remove_dir_all(&s.tmp_dir);
    }
    let _ = tx.send(Event::Closed(code));
}

/// Đầu ra của PTY: lưu scrollback, theo dõi prompt mật khẩu, tự trả lời khi đã có mật khẩu lưu.
/// Trả về các sự kiện cần gửi tới client.
fn ingest_output(session_id: &str, bytes: &[u8]) -> Vec<Event> {
    let Ok(mut map) = sessions().lock() else {
        return Vec::new();
    };
    let Some(s) = map.get_mut(session_id) else {
        return Vec::new();
    };
    s.scrollback.extend(bytes.iter().copied());
    let overflow = s.scrollback.len().saturating_sub(SCROLLBACK_BYTES);
    if overflow > 0 {
        s.scrollback.drain(..overflow);
    }
    if !s.detect_password {
        return Vec::new();
    }
    let mut events = Vec::new();
    let kind = s.prompt.kind();
    for sig in s.prompt.feed(bytes) {
        match sig {
            Signal::Rejected(Source::Stored) => {
                // Mật khẩu đã lưu bị từ chối: xóa khỏi DB, không tự dùng lại
                store::set_ssh_password(s.host_id, "");
            }
            Signal::Rejected(Source::Typed) => {}
            Signal::Prompt => {
                // ssh và sudo: có mật khẩu đã lưu thì tự điền; chưa có hoặc đã bị từ chối thì hỏi lại
                let stored = store::get_ssh_host(s.host_id)
                    .map(|r| r.password)
                    .unwrap_or_default();
                let auto = !stored.is_empty()
                    && !s.prompt.rejected
                    && write_line(&mut s.master, &stored).is_ok();
                if auto {
                    s.prompt.on_submit(Source::Stored);
                } else {
                    s.awaiting_password = true;
                    events.push(Event::PasswordRequest {
                        awaiting: true,
                        wrong: s.prompt.rejected,
                        kind,
                    });
                }
            }
        }
    }
    events
}

/// Ghi một dòng (kèm ký tự xuống dòng) vào PTY
fn write_line(master: &mut File, text: &str) -> std::io::Result<()> {
    master.write_all(text.as_bytes())?;
    master.write_all(b"\n")
}

/// Mật khẩu người dùng nhập khi `ssh` hỏi. Gửi vào PTY; nếu `save` thì lưu vào DB của máy.
pub fn submit_password(session_id: &str, password: &str, save: bool) -> Result<(), String> {
    let pw = password.trim_end_matches(['\r', '\n']);
    if pw.is_empty() {
        return Err("Mật khẩu trống".into());
    }
    let mut map = sessions().lock().map_err(|_| "Lỗi khóa phiên")?;
    let s = map.get_mut(session_id).ok_or("Phiên đã kết thúc")?;
    if !s.awaiting_password {
        return Err("Phiên không đang chờ mật khẩu".into());
    }
    if save && !store::set_ssh_password(s.host_id, pw) {
        return Err("Không lưu được mật khẩu".into());
    }
    write_line(&mut s.master, pw).map_err(|e| format!("Không ghi được vào PTY: {e}"))?;
    s.awaiting_password = false;
    s.last_active = Instant::now();
    s.prompt
        .on_submit(if save { Source::Stored } else { Source::Typed });
    let _ = s.tx.send(Event::PasswordRequest {
        awaiting: false,
        wrong: false,
        kind: s.prompt.kind(),
    });
    Ok(())
}

/// Xóa trạng thái chờ mật khẩu khi người dùng gõ trực tiếp Enter (`\r`/`\n`) hoặc `Ctrl+C` (`0x03`) vào PTY.
fn maybe_clear_awaiting_on_input(s: &mut TermSession, bytes: &[u8]) {
    if !s.awaiting_password {
        return;
    }
    let has_ctrl_c = bytes.contains(&0x03);
    let has_enter = bytes.contains(&b'\r') || bytes.contains(&b'\n');
    if !has_ctrl_c && !has_enter {
        return;
    }
    s.awaiting_password = false;
    if has_ctrl_c {
        s.prompt.rejected = false;
    } else {
        s.prompt.on_submit(Source::Typed);
    }
    let _ = s.tx.send(Event::PasswordRequest {
        awaiting: false,
        wrong: false,
        kind: s.prompt.kind(),
    });
}

/// Ghi dữ liệu bàn phím vào PTY
pub fn write_input(session_id: &str, data_b64: &str) -> Result<(), String> {
    let bytes = B64.decode(data_b64).map_err(|_| "Dữ liệu không hợp lệ")?;
    let mut map = sessions().lock().map_err(|_| "Lỗi khóa phiên")?;
    let s = map.get_mut(session_id).ok_or("Phiên đã kết thúc")?;
    s.last_active = Instant::now();
    s.master
        .write_all(&bytes)
        .map_err(|e| format!("Không ghi được vào PTY: {e}"))?;
    maybe_clear_awaiting_on_input(s, &bytes);
    Ok(())
}

/// Đổi kích thước terminal (gửi SIGWINCH cho ssh qua ioctl)
pub fn resize(session_id: &str, cols: u16, rows: u16) -> Result<(), String> {
    // Terminal đăng nhập agy giữ kích thước rộng cố định: thu hẹp (màn điện thoại) làm TUI ngắt link OAuth
    if crate::agy_auth::is_login_session(session_id) {
        return Ok(());
    }
    let (cols, rows) = clamp_size(cols, rows);
    let map = sessions().lock().map_err(|_| "Lỗi khóa phiên")?;
    let s = map.get(session_id).ok_or("Phiên đã kết thúc")?;
    let ws = winsize(cols, rows);
    let rc = unsafe { libc::ioctl(s.master.as_raw_fd(), libc::TIOCSWINSZ as _, &ws) };
    if rc != 0 {
        return Err("Không đổi được kích thước".into());
    }
    Ok(())
}

/// Khi server khởi động: phiên SSH không được giữ qua lần chạy trước (PTY đã đóng cùng tiến trình cũ).
/// Xóa thư mục tạm còn sót (key riêng, askpass) nếu server cũ bị kill trước khi kịp dọn.
pub fn cleanup_stale() -> usize {
    cleanup_stale_in(&std::env::temp_dir())
}

/// Xóa thư mục tạm của phiên SSH trong `root`. Trả về số thư mục đã xóa.
fn cleanup_stale_in(root: &std::path::Path) -> usize {
    let Ok(entries) = fs::read_dir(root) else {
        return 0;
    };
    let mut removed = 0;
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if !(name.starts_with("muop-sshterm-") || name.starts_with("muop-ssh-")) {
            continue;
        }
        if fs::remove_dir_all(entry.path()).is_ok() {
            removed += 1;
        }
    }
    removed
}

#[cfg(test)]
mod cleanup_tests {
    use super::cleanup_stale_in;
    use std::fs;

    #[test]
    fn removes_only_ssh_temp_dirs() {
        let root = std::env::temp_dir().join(format!("muop-cleanup-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        fs::create_dir(root.join("muop-sshterm-ssh-1-2")).unwrap();
        fs::create_dir(root.join("muop-ssh-123-456")).unwrap();
        fs::create_dir(root.join("muop-sftp-sess-1")).unwrap();
        fs::create_dir(root.join("muop-docker-x")).unwrap();

        assert_eq!(cleanup_stale_in(&root), 2);
        assert!(!root.join("muop-sshterm-ssh-1-2").exists());
        assert!(!root.join("muop-ssh-123-456").exists());
        assert!(root.join("muop-sftp-sess-1").exists());
        assert!(root.join("muop-docker-x").exists());
        let _ = fs::remove_dir_all(&root);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn make_test_session(
        kind: PromptKind,
        cwd: &str,
        awaiting_password: bool,
        rejected: bool,
    ) -> (TermSession, mpsc::UnboundedReceiver<Event>) {
        let (tx, rx) = mpsc::unbounded_channel();
        let master = File::options().write(true).open("/dev/null").unwrap();
        let mut prompt = PromptDetector::new(kind);
        prompt.rejected = rejected;
        let session = TermSession {
            master,
            pid: 0,
            tmp_dir: PathBuf::new(),
            host_id: 1,
            host_name: "Test".into(),
            started_at: "2026-01-01T00:00:00Z".into(),
            last_active: Instant::now(),
            scrollback: VecDeque::new(),
            detect_password: true,
            prompt,
            awaiting_password,
            cwd: cwd.to_string(),
            tx,
        };
        (session, rx)
    }

    #[test]
    fn resolve_local_cwd_uses_valid_absolute_dir_or_falls_back_to_home() {
        let root = std::env::temp_dir().join(format!("muop-cwd-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let project = root.join("project");
        let home = root.join("home");
        let file = root.join("not-a-dir.txt");
        fs::create_dir_all(&project).unwrap();
        fs::create_dir_all(&home).unwrap();
        fs::write(&file, b"hi").unwrap();

        let project_str = project.to_string_lossy().into_owned();
        let padded = format!("  {project_str}  ");
        assert_eq!(
            resolve_local_cwd(Some(&padded), Some(&home)),
            Some(project.clone())
        );

        // Đường dẫn không tồn tại -> fallback về home
        let missing = root.join("missing").to_string_lossy().into_owned();
        assert_eq!(
            resolve_local_cwd(Some(&missing), Some(&home)),
            Some(home.clone())
        );

        // File thường (không phải thư mục) -> fallback về home
        let file_str = file.to_string_lossy().into_owned();
        assert_eq!(
            resolve_local_cwd(Some(&file_str), Some(&home)),
            Some(home.clone())
        );

        // Đường dẫn tương đối -> fallback về home
        assert_eq!(
            resolve_local_cwd(Some("relative/path"), Some(&home)),
            Some(home.clone())
        );

        // Rỗng / None -> fallback về home
        assert_eq!(
            resolve_local_cwd(Some("   "), Some(&home)),
            Some(home.clone())
        );
        assert_eq!(resolve_local_cwd(None, Some(&home)), Some(home.clone()));

        // Cả cwd và home đều không hợp lệ -> None
        let missing_home = root.join("no-home");
        assert_eq!(resolve_local_cwd(Some(&missing), Some(&missing_home)), None);
        assert_eq!(resolve_local_cwd(None, None), None);

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn write_input_clears_awaiting_password_on_enter_and_ctrl_c() {
        // 1. Gửi ký tự thường: vẫn đang chờ, chưa phát sự kiện
        let sid_enter = format!("test-enter-{}", std::process::id());
        let (sess_enter, mut rx_enter) = make_test_session(PromptKind::Sudo, "/tmp", true, true);
        sessions()
            .lock()
            .unwrap()
            .insert(sid_enter.clone(), sess_enter);

        write_input(&sid_enter, &B64.encode(b"abc")).unwrap();
        {
            let map = sessions().lock().unwrap();
            let s = map.get(&sid_enter).unwrap();
            assert!(s.awaiting_password);
            assert!(s.prompt.rejected);
        }
        assert!(rx_enter.try_recv().is_err());

        // Gửi \r -> tắt awaiting_password, gọi on_submit(Typed), phát awaiting=false
        write_input(&sid_enter, &B64.encode(b"\r")).unwrap();
        {
            let map = sessions().lock().unwrap();
            let s = map.get(&sid_enter).unwrap();
            assert!(!s.awaiting_password);
            assert!(!s.prompt.rejected);
        }
        assert_eq!(
            rx_enter.try_recv().unwrap(),
            Event::PasswordRequest {
                awaiting: false,
                wrong: false,
                kind: PromptKind::Sudo,
            }
        );
        sessions().lock().unwrap().remove(&sid_enter);

        // 2. Gửi Ctrl+C (\x03) -> tắt awaiting_password, xóa rejected, phát awaiting=false
        let sid_ctrlc = format!("test-ctrlc-{}", std::process::id());
        let (sess_ctrlc, mut rx_ctrlc) = make_test_session(PromptKind::Ssh, "", true, true);
        sessions()
            .lock()
            .unwrap()
            .insert(sid_ctrlc.clone(), sess_ctrlc);

        write_input(&sid_ctrlc, &B64.encode(b"\x03")).unwrap();
        {
            let map = sessions().lock().unwrap();
            let s = map.get(&sid_ctrlc).unwrap();
            assert!(!s.awaiting_password);
            assert!(!s.prompt.rejected);
        }
        assert_eq!(
            rx_ctrlc.try_recv().unwrap(),
            Event::PasswordRequest {
                awaiting: false,
                wrong: false,
                kind: PromptKind::Ssh,
            }
        );
        sessions().lock().unwrap().remove(&sid_ctrlc);
    }

    #[test]
    fn list_and_attach_report_cwd_and_password_state() {
        let sid = format!("test-info-{}", std::process::id());
        let (sess, mut rx) = make_test_session(PromptKind::Sudo, "/tmp", true, true);
        sessions().lock().unwrap().insert(sid.clone(), sess);

        let listed = list().into_iter().find(|i| i.session_id == sid).unwrap();
        assert_eq!(listed.cwd, "/tmp");
        assert!(listed.awaiting_password);
        assert!(listed.password_wrong);
        assert_eq!(listed.password_kind, "sudo");

        let attached = attach(&sid).unwrap();
        assert_eq!(attached.cwd, "/tmp");
        assert!(attached.awaiting_password);
        assert!(attached.password_wrong);
        assert_eq!(attached.password_kind, "sudo");

        submit_password(&sid, "secret", false).unwrap();
        assert_eq!(
            rx.try_recv().unwrap(),
            Event::PasswordRequest {
                awaiting: false,
                wrong: false,
                kind: PromptKind::Sudo,
            }
        );

        let after = list().into_iter().find(|i| i.session_id == sid).unwrap();
        assert!(!after.awaiting_password);
        assert!(!after.password_wrong);

        sessions().lock().unwrap().remove(&sid);
    }
}

/// Yêu cầu đóng phiên. Thread đọc sẽ tự dọn khi ssh thoát.
pub fn close(session_id: &str) -> bool {
    let pid = sessions()
        .lock()
        .ok()
        .and_then(|map| map.get(session_id).map(|s| s.pid));
    match pid {
        Some(pid) => {
            unsafe { libc::kill(pid, libc::SIGHUP) };
            true
        }
        None => false,
    }
}
