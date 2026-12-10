//! Kết nối SSH cho màn tiến trình, theo cùng cách với phiên Docker (`docker::sessions`):
//!
//! - Mỗi máy có tối đa một kết nối ControlMaster (`ssh -MNf`) giữ socket trong thư mục tạm 0700. Lệnh sau đó
//!   chạy qua socket đó nên không phải đăng nhập lại. Kết nối rớt thì tự kết nối lại bằng thông tin đã lưu.
//! - Xác thực dùng đúng mật khẩu/private key đã lưu của máy (`ssh::hosts::apply_auth`). Không hỏi tương tác.
//! - **Máy này** (loopback, đúng user server): không dùng ssh, chạy trực tiếp bằng shell của server.
//! - Kết nối không được dùng quá [`IDLE_TIMEOUT`] thì đóng. Khi server khởi động, dọn kết nối của lần chạy trước.

use crate::infra::store::SshHostRow;
use crate::ssh::hosts::{
    apply_auth, is_local, local_shell, remote_interactive_command, remove_auth_files,
    strip_shell_noise,
};
use std::collections::HashMap;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::process::Stdio;
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant};
use tokio::io::AsyncWriteExt;
use tokio::process::Command;
use tokio::sync::Mutex as AsyncMutex;

/// Tiền tố thư mục tạm của kết nối tiến trình (dùng để dọn khi khởi động)
const DIR_PREFIX: &str = "muop-proc-";
const CONNECT_TIMEOUT: Duration = Duration::from_secs(40);
/// Không dùng quá lâu thì đóng kết nối (màn tiến trình đang mở vẫn giữ kết nối qua các lần quét)
const IDLE_TIMEOUT: Duration = Duration::from_secs(30 * 60);

pub struct RunOutput {
    pub ok: bool,
    pub stdout: String,
    pub stderr: String,
}

struct Conn {
    /// `user@host`, để thoát kết nối
    target: String,
    dir: PathBuf,
    ctl: PathBuf,
    /// Giữ khi thiết lập/kết nối lại để hai lần không cùng tạo một socket
    connect_lock: AsyncMutex<()>,
    last_active: Mutex<Instant>,
}

static CONNS: OnceLock<Mutex<HashMap<i64, Arc<Conn>>>> = OnceLock::new();

fn registry() -> &'static Mutex<HashMap<i64, Arc<Conn>>> {
    CONNS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

fn touch(c: &Conn) {
    *lock(&c.last_active) = Instant::now();
}

/// Kết nối của máy (tạo thư mục tạm nếu chưa có)
fn conn_for(row: &SshHostRow) -> Result<Arc<Conn>, String> {
    let mut map = lock(registry());
    if let Some(c) = map.get(&row.id) {
        return Ok(c.clone());
    }
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let dir = std::env::temp_dir().join(format!("{DIR_PREFIX}{}-{nanos}", row.id));
    if fs::create_dir(&dir).is_err()
        || fs::set_permissions(&dir, fs::Permissions::from_mode(0o700)).is_err()
    {
        return Err("Không tạo được thư mục tạm".into());
    }
    let conn = Arc::new(Conn {
        target: format!("{}@{}", row.username, row.host),
        ctl: dir.join("ctl"),
        dir,
        connect_lock: AsyncMutex::new(()),
        last_active: Mutex::new(Instant::now()),
    });
    map.insert(row.id, conn.clone());
    Ok(conn)
}

/// Lệnh chạy trực tiếp trên server (máy này), cùng PATH với terminal của user
fn local_command(command: &str) -> Command {
    let mut cmd = Command::new(local_shell());
    cmd.args(["-l", "-i", "-c", command]);
    if let Some(home) = std::env::var_os("HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_dir())
    {
        cmd.current_dir(home);
    }
    cmd
}

/// Lệnh `ssh` dùng socket của kết nối (không tự mở master mới)
fn ssh_command(conn: &Conn, command: &str) -> Command {
    let mut cmd = Command::new("ssh");
    cmd.arg("-S")
        .arg(&conn.ctl)
        .args(["-o", "ControlMaster=no"])
        .args(["-o", "ConnectTimeout=10"])
        .arg(&conn.target)
        // Shell tương tác của user để PATH đầy đủ (giống lệnh SSH thường)
        .arg(remote_interactive_command(command));
    cmd
}

async fn master_alive(conn: &Conn) -> bool {
    Command::new("ssh")
        .arg("-S")
        .arg(&conn.ctl)
        .args(["-O", "check"])
        .arg(&conn.target)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .await
        .map(|st| st.success())
        .unwrap_or(false)
}

/// Thiết lập kết nối ControlMaster (`ssh -MNf`): sau khi xác thực, ssh tự chạy nền và giữ socket
async fn connect(conn: &Conn, row: &SshHostRow) -> Result<(), String> {
    let _ = fs::remove_file(&conn.ctl);
    let mut cmd = Command::new("ssh");
    cmd.arg("-M")
        .arg("-N")
        .arg("-f")
        .arg("-S")
        .arg(&conn.ctl)
        .arg("-p")
        .arg(row.port.to_string())
        .args(["-o", "StrictHostKeyChecking=accept-new"])
        .args(["-o", "ConnectTimeout=10"])
        .args(["-o", "NumberOfPasswordPrompts=1"])
        .args(["-o", "ServerAliveInterval=30"])
        .args(["-o", "ServerAliveCountMax=3"])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    apply_auth(&mut cmd, row, &conn.dir)?;
    cmd.arg(&conn.target);

    let child = cmd
        .spawn()
        .map_err(|e| format!("Không chạy được ssh: {e}"))?;
    let res = tokio::time::timeout(CONNECT_TIMEOUT, child.wait_with_output()).await;
    remove_auth_files(&conn.dir);
    match res {
        Ok(Ok(out)) if out.status.success() => Ok(()),
        Ok(Ok(out)) => Err(connect_error(&String::from_utf8_lossy(&out.stderr))),
        Ok(Err(e)) => Err(format!("Lỗi khi chạy ssh: {e}")),
        Err(_) => Err("Hết thời gian kết nối SSH".into()),
    }
}

/// Bảo đảm có kết nối đang sống; nếu không thì kết nối lại bằng thông tin đã lưu
async fn ensure_connected(conn: &Conn, row: &SshHostRow) -> Result<(), String> {
    let _guard = conn.connect_lock.lock().await;
    if master_alive(conn).await {
        return Ok(());
    }
    connect(conn, row).await
}

/// Chạy `command` trên máy. `stdin` (nếu có) được ghi vào đầu vào của lệnh; mật khẩu đi qua đây thay vì dòng lệnh.
/// Kết nối rớt giữa chừng thì kết nối lại và chạy lại một lần.
pub async fn run(
    row: &SshHostRow,
    command: &str,
    stdin: Option<&str>,
    timeout: Duration,
) -> Result<RunOutput, String> {
    if is_local(row) {
        return run_command(local_command(command), stdin, timeout).await;
    }
    if row.password.is_empty() && row.private_key.trim().is_empty() {
        return Err("Máy này chưa có mật khẩu hoặc private key".into());
    }
    let conn = conn_for(row)?;
    touch(&conn);
    ensure_connected(&conn, row).await?;
    let first = run_command(ssh_command(&conn, command), stdin, timeout).await?;
    if first.ok || master_alive(&conn).await {
        return Ok(first);
    }
    ensure_connected(&conn, row).await?;
    run_command(ssh_command(&conn, command), stdin, timeout).await
}

async fn run_command(
    mut cmd: Command,
    stdin: Option<&str>,
    timeout: Duration,
) -> Result<RunOutput, String> {
    cmd.stdin(if stdin.is_some() {
        Stdio::piped()
    } else {
        Stdio::null()
    })
    .stdout(Stdio::piped())
    .stderr(Stdio::piped())
    .kill_on_drop(true);
    let mut child = cmd
        .spawn()
        .map_err(|e| format!("Không chạy được lệnh: {e}"))?;
    let input = stdin.map(|s| s.as_bytes().to_vec());
    let work = async move {
        if let (Some(data), Some(mut pipe)) = (input, child.stdin.take()) {
            pipe.write_all(&data)
                .await
                .map_err(|e| format!("Không gửi được dữ liệu vào lệnh: {e}"))?;
            // Đóng đầu vào để lệnh biết đã hết dữ liệu
            drop(pipe);
        }
        child
            .wait_with_output()
            .await
            .map_err(|e| format!("Lỗi khi chạy lệnh: {e}"))
    };
    let out = tokio::time::timeout(timeout, work)
        .await
        .map_err(|_| "Hết thời gian chờ lệnh trên máy".to_string())??;
    Ok(RunOutput {
        ok: out.status.success(),
        stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
        stderr: strip_shell_noise(&String::from_utf8_lossy(&out.stderr)),
    })
}

/// Đóng các kết nối không được dùng quá [`IDLE_TIMEOUT`]. Trả về số kết nối đã đóng.
pub async fn reap_idle() -> usize {
    let idle: Vec<(i64, Arc<Conn>)> = lock(registry())
        .iter()
        .filter(|(_, c)| lock(&c.last_active).elapsed() > IDLE_TIMEOUT)
        .map(|(id, c)| (*id, c.clone()))
        .collect();
    for (id, conn) in &idle {
        lock(registry()).remove(id);
        shutdown(conn).await;
    }
    idle.len()
}

async fn shutdown(conn: &Conn) {
    let _ = tokio::time::timeout(
        Duration::from_secs(5),
        Command::new("ssh")
            .arg("-S")
            .arg(&conn.ctl)
            .args(["-O", "exit"])
            .arg(&conn.target)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status(),
    )
    .await;
    let _ = fs::remove_dir_all(&conn.dir);
}

/// Khi server khởi động: đóng kết nối còn sót lại của lần chạy trước và xóa thư mục tạm
pub fn cleanup_stale() {
    let Ok(entries) = fs::read_dir(std::env::temp_dir()) else {
        return;
    };
    for entry in entries.flatten() {
        if !entry.file_name().to_string_lossy().starts_with(DIR_PREFIX) {
            continue;
        }
        let dir = entry.path();
        let _ = std::process::Command::new("ssh")
            .arg("-S")
            .arg(dir.join("ctl"))
            .args(["-O", "exit", "muop-proc-stale"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
        let _ = fs::remove_dir_all(&dir);
    }
}

/// Dòng lỗi cuối cùng của stderr (lỗi kết nối thường nằm cuối)
fn connect_error(stderr: &str) -> String {
    stderr
        .lines()
        .rev()
        .map(|l| l.trim())
        .find(|l| !l.is_empty())
        .map(|l| l.to_string())
        .unwrap_or_else(|| "Không kết nối được SSH".into())
}
