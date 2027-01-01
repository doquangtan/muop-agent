use super::client::Client;
use crate::infra::tools;
use std::{net::Ipv4Addr, process::Stdio};
use tokio::{
    io::{AsyncBufReadExt, BufReader},
    net::TcpListener,
    process::{Child, Command},
    sync::Mutex,
};

struct Server {
    child: Child,
    client: Client,
}

static SERVER: Mutex<Option<Server>> = Mutex::const_new(None);

fn listening(line: &str, port: u16) -> bool {
    line.trim() == format!("server listening on http://{}:{port}", Ipv4Addr::LOCALHOST)
}

fn password(line: &str) -> Option<&str> {
    line.trim()
        .strip_prefix("server password ")
        .filter(|v| !v.is_empty())
}

async fn start() -> Result<Server, String> {
    let binary = tokio::task::spawn_blocking(|| tools::require("opencode"))
        .await
        .map_err(|_| "Không dò được OpenCode")??;
    let host = Ipv4Addr::LOCALHOST;
    let port = TcpListener::bind((host, 0))
        .await
        .and_then(|listener| listener.local_addr())
        .map_err(|_| "Không tìm được cổng trống cho OpenCode")?
        .port();
    let mut child = Command::new(binary)
        .args([
            "serve",
            "--hostname",
            &host.to_string(),
            "--port",
            &port.to_string(),
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()
        .map_err(|_| "Không khởi động được OpenCode")?;
    let stdout = child
        .stdout
        .take()
        .ok_or("Không đọc được stdout của OpenCode")?;
    let mut lines = BufReader::new(stdout).lines();
    let mut ready = false;
    let mut secret = None;
    while let Some(line) = lines
        .next_line()
        .await
        .map_err(|_| "Không đọc được phản hồi khởi động OpenCode")?
    {
        ready |= listening(&line, port);
        if let Some(value) = password(&line) {
            secret = Some(value.to_owned());
        }
        if ready && secret.is_some() {
            break;
        }
    }
    let secret = secret
        .filter(|_| ready)
        .ok_or("OpenCode đã dừng trước khi sẵn sàng")?;
    // Tiếp tục tiêu thụ stdout để pipe không đầy. Không ghi nội dung ra log.
    tokio::spawn(async move { while let Ok(Some(_)) = lines.next_line().await {} });
    Ok(Server {
        child,
        client: Client::new(port, secret)?,
    })
}

fn current(slot: &mut Option<Server>) -> Option<Client> {
    let server = slot.as_mut()?;
    if matches!(server.child.try_wait(), Ok(None)) {
        return Some(server.client.clone());
    }
    *slot = None;
    None
}

pub async fn running() -> Option<Client> {
    current(&mut *SERVER.lock().await)
}

pub async fn shared() -> Result<Client, String> {
    let mut slot = SERVER.lock().await;
    if let Some(client) = current(&mut slot) {
        return Ok(client);
    }
    let server = start().await?;
    let client = server.client.clone();
    *slot = Some(server);
    Ok(client)
}

// main dùng process::exit nên cần thả Child tường minh.
pub async fn shutdown() {
    if let Some(mut server) = SERVER.lock().await.take() {
        let _ = server.child.kill().await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_serve_stdout_only_for_our_port() {
        assert!(listening(
            "server listening on http://127.0.0.1:44153\r\n",
            44153
        ));
        assert!(!listening(
            "server listening on http://127.0.0.1:44154",
            44153
        ));
        assert!(!listening(
            "server listening on http://example.org:44153",
            44153
        ));
        assert_eq!(password("server password test=+\n"), Some("test=+"));
        assert_eq!(password("server password "), None);
        assert_eq!(password("other password mock"), None);
    }
}
