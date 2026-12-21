//! Quản lý kết nối Reverse Tunnel từ `muop-agent-server` (local) lên `muop-agent-proxy` (public IP).

pub mod client;
pub mod config;
pub mod connector;

use crate::local_auth::server_key::derive_key_x_b64;
use crate::local_auth::LocalAuthManager;
use client::PendingNodeLogin;
use config::ProxyNodeConfig;
use serde::Serialize;
use serde_json::{json, Value};
use socketioxide::SocketIo;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::sync::watch;
use zeroize::Zeroize;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ProxyTunnelStatus {
    pub configured: bool,
    pub enabled: bool,
    pub connected: bool,
    pub proxy_url: String,
    pub node_id: String,
    pub node_name: String,
    pub owner_email: String,
    pub last_error: Option<String>,
}

struct RuntimeState {
    config: Option<ProxyNodeConfig>,
    connected: bool,
    last_error: Option<String>,
    pending_login: Option<PendingNodeLogin>,
}

#[derive(Clone)]
pub struct ProxyTunnelManager {
    data_dir: PathBuf,
    io: Option<SocketIo>,
    runtime: Arc<Mutex<RuntimeState>>,
    control_tx: Arc<watch::Sender<u64>>,
}

impl ProxyTunnelManager {
    pub fn new(data_dir: PathBuf) -> Self {
        Self::create(None, data_dir)
    }

    pub fn new_with_io(io: SocketIo, data_dir: PathBuf) -> Self {
        Self::create(Some(io), data_dir)
    }

    fn create(io: Option<SocketIo>, data_dir: PathBuf) -> Self {
        let loaded = config::load(&data_dir);
        let (tx, _rx) = watch::channel(0u64);
        Self {
            data_dir,
            io,
            runtime: Arc::new(Mutex::new(RuntimeState {
                config: loaded,
                connected: false,
                last_error: None,
                pending_login: None,
            })),
            control_tx: Arc::new(tx),
        }
    }

    pub fn status_payload(&self, event: &str, error: Option<&str>) -> Value {
        json!({
            "ok": error.is_none(),
            "event": event,
            "error": error.unwrap_or(""),
            "status": self.status(),
            "pendingLogin": self.get_pending_login(),
        })
    }

    /// Phát trạng thái Proxy/Tunnel thời gian thực CHỈ tới các client cục bộ (room `local-only`).
    pub fn emit_status(&self, event: &str, error: Option<&str>) {
        let Some(io) = &self.io else { return };
        if let Some(ns) = io.of("/") {
            let payload = self.status_payload(event, error);
            let _ = ns.to("local-only").emit("proxy:status", &payload);
        }
    }

    /// Theo dõi nền Device Flow (tối đa `expires_in_secs`) để ngay khi user bấm xác nhận TOTP trên trình duyệt,
    /// máy local tự lưu cấu hình, bật tunnel WSS+Yamux và phát Socket.IO `proxy:status` báo UI Flutter ngay lập tức!
    pub fn start_pending_login_watcher(&self, pending: PendingNodeLogin) {
        let mgr = self.clone();
        let flow_id = pending.flow_id.clone();
        let ttl = Duration::from_secs(pending.expires_in_secs.clamp(30, 360));
        tokio::spawn(async move {
            let deadline = Instant::now() + ttl;
            let mut ticker = tokio::time::interval(Duration::from_secs(2));
            // Bỏ qua tick đầu tiên ngay lập tức để user kịp mở trình duyệt
            ticker.tick().await;
            loop {
                ticker.tick().await;
                let still_active = mgr
                    .get_pending_login()
                    .is_some_and(|p| p.flow_id == flow_id);
                if !still_active {
                    return;
                }
                if Instant::now() >= deadline {
                    mgr.clear_pending_login_if(&flow_id);
                    mgr.emit_status(
                        "login_expired",
                        Some("Hết thời gian chờ xác nhận Google + TOTP trên trình duyệt"),
                    );
                    return;
                }
                match client::poll_google_device_flow(&pending).await {
                    client::PollNodeLoginResult::Pending => continue,
                    client::PollNodeLoginResult::Approved(cfg) => {
                        if let Err(e) = mgr.save_and_activate(cfg) {
                            mgr.clear_pending_login_if(&flow_id);
                            mgr.emit_status("login_failed", Some(&e));
                        }
                        return;
                    }
                    client::PollNodeLoginResult::Failed(e) => {
                        mgr.clear_pending_login_if(&flow_id);
                        mgr.emit_status("login_failed", Some(&e));
                        return;
                    }
                }
            }
        });
    }

    fn clear_pending_login_if(&self, flow_id: &str) {
        let mut g = self.runtime.lock().unwrap();
        if g.pending_login
            .as_ref()
            .is_some_and(|p| p.flow_id == flow_id)
        {
            g.pending_login = None;
        }
    }

    pub fn subscribe_control(&self) -> watch::Receiver<u64> {
        self.control_tx.subscribe()
    }

    fn bump_control(&self) {
        let next = self.control_tx.borrow().wrapping_add(1);
        let _ = self.control_tx.send(next);
    }

    pub fn current_config(&self) -> Option<ProxyNodeConfig> {
        self.runtime.lock().unwrap().config.clone()
    }

    pub fn current_node_id(&self) -> Option<String> {
        self.runtime
            .lock()
            .unwrap()
            .config
            .as_ref()
            .map(|c| c.node_id.clone())
    }

    pub fn set_runtime_state(&self, connected: bool, last_error: Option<String>) {
        let changed = {
            let mut g = self.runtime.lock().unwrap();
            let diff = g.connected != connected || g.last_error != last_error;
            g.connected = connected;
            g.last_error = last_error.clone();
            diff
        };
        if changed {
            let ev = if connected {
                "tunnel_connected"
            } else {
                "tunnel_disconnected"
            };
            self.emit_status(ev, last_error.as_deref());
        }
    }

    pub fn status(&self) -> ProxyTunnelStatus {
        let g = self.runtime.lock().unwrap();
        match &g.config {
            Some(c) => ProxyTunnelStatus {
                configured: true,
                enabled: c.enabled,
                connected: g.connected,
                proxy_url: c.proxy_url.clone(),
                node_id: c.node_id.clone(),
                node_name: c.node_name.clone(),
                owner_email: c.owner_email.clone(),
                last_error: g.last_error.clone(),
            },
            None => ProxyTunnelStatus {
                configured: false,
                enabled: false,
                connected: false,
                proxy_url: String::new(),
                node_id: String::new(),
                node_name: String::new(),
                owner_email: String::new(),
                last_error: g.last_error.clone(),
            },
        }
    }

    pub fn set_pending_login(&self, pending: Option<PendingNodeLogin>) {
        self.runtime.lock().unwrap().pending_login = pending;
    }

    pub fn get_pending_login(&self) -> Option<PendingNodeLogin> {
        self.runtime.lock().unwrap().pending_login.clone()
    }

    pub fn save_and_activate(&self, cfg: ProxyNodeConfig) -> Result<(), String> {
        config::save(&self.data_dir, &cfg)?;
        {
            let mut g = self.runtime.lock().unwrap();
            g.config = Some(cfg);
            g.pending_login = None;
            g.last_error = None;
        }
        self.bump_control();
        self.emit_status("login_approved", None);
        Ok(())
    }

    pub fn set_enabled(&self, enabled: bool) -> Result<(), String> {
        let updated = {
            let mut g = self.runtime.lock().unwrap();
            let Some(cfg) = g.config.as_mut() else {
                return Err("Chưa cấu hình Proxy".into());
            };
            cfg.enabled = enabled;
            cfg.clone()
        };
        config::save(&self.data_dir, &updated)?;
        self.bump_control();
        self.emit_status("toggled", None);
        Ok(())
    }

    pub fn logout(&self) -> Result<(), String> {
        config::remove(&self.data_dir)?;
        {
            let mut g = self.runtime.lock().unwrap();
            g.config = None;
            g.connected = false;
            g.pending_login = None;
            g.last_error = None;
        }
        self.bump_control();
        self.emit_status("logout", None);
        Ok(())
    }

    pub async fn refresh_tokens(&self) -> Result<ProxyNodeConfig, String> {
        let cur = self
            .current_config()
            .ok_or_else(|| "Chưa cấu hình Proxy".to_string())?;
        let updated = client::refresh_node_tokens(&cur).await?;
        config::save(&self.data_dir, &updated)?;
        self.runtime.lock().unwrap().config = Some(updated.clone());
        Ok(updated)
    }

    /// Đẩy `Key_X` của 1 thiết bị mới ghép cặp lên Proxy -> trả về `Edge_Token` (`mpet_...`).
    /// Tự động refresh `node_access_token` 1 lần nếu gặp 401.
    pub async fn register_device_key_x(
        &self,
        device_id: &str,
        key_x_b64: &str,
    ) -> Result<String, String> {
        let cfg = self
            .current_config()
            .ok_or_else(|| "Máy local chưa kết nối tới Proxy".to_string())?;
        match client::register_device_key_x(&cfg, device_id, key_x_b64).await {
            Ok(edge) => Ok(edge),
            Err((true, _)) => {
                let fresh = self.refresh_tokens().await?;
                client::register_device_key_x(&fresh, device_id, key_x_b64)
                    .await
                    .map_err(|(_, m)| m)
            }
            Err((false, m)) => Err(m),
        }
    }

    /// Đồng bộ lại toàn bộ `trusted_devices.json` -> tính lại `Key_X` trong RAM (zeroize ngay) và gửi lên Proxy.
    pub async fn sync_trusted_devices_to_proxy(
        &self,
        local_auth: &LocalAuthManager,
    ) -> Result<(), String> {
        let Some(cfg) = self.current_config() else {
            return Ok(());
        };
        let mut server_key = local_auth.load_or_create_server_key()?;
        let devices = local_auth.store.list();
        let mut items: Vec<(String, String)> = devices
            .into_iter()
            .map(|d| {
                let kx = derive_key_x_b64(&server_key, &cfg.node_id, &d.device_identity_hex);
                (d.device_id, kx)
            })
            .collect();
        server_key.zeroize();

        let res = match client::sync_all_device_keys(&cfg, &items).await {
            Ok(()) => Ok(()),
            Err((true, _)) => {
                let fresh = self.refresh_tokens().await?;
                client::sync_all_device_keys(&fresh, &items)
                    .await
                    .map_err(|(_, m)| m)
            }
            Err((false, m)) => Err(m),
        };
        for (_, kx) in &mut items {
            kx.zeroize();
        }
        res
    }

    pub async fn delete_device_key_on_proxy(&self, device_id: &str) -> Result<(), String> {
        let Some(cfg) = self.current_config() else {
            return Ok(());
        };
        match client::delete_device_key(&cfg, device_id).await {
            Ok(()) => Ok(()),
            Err((true, _)) => {
                let fresh = self.refresh_tokens().await?;
                client::delete_device_key(&fresh, device_id)
                    .await
                    .map_err(|(_, m)| m)
            }
            Err((false, m)) => Err(m),
        }
    }

    pub async fn clear_all_keys_on_proxy(&self) -> Result<(), String> {
        let Some(cfg) = self.current_config() else {
            return Ok(());
        };
        match client::clear_all_device_keys(&cfg).await {
            Ok(()) => Ok(()),
            Err((true, _)) => {
                let fresh = self.refresh_tokens().await?;
                client::clear_all_device_keys(&fresh)
                    .await
                    .map_err(|(_, m)| m)
            }
            Err((false, m)) => Err(m),
        }
    }

    /// Xóa luôn node của máy local này trên Proxy (`DELETE /proxy/v1/nodes/self`).
    /// Nếu Proxy phiên bản cũ chưa hỗ trợ route này thì fallback gọi `clear_all_keys_on_proxy`.
    pub async fn unregister_node_on_proxy(&self) -> Result<(), String> {
        let Some(cfg) = self.current_config() else {
            return Ok(());
        };
        let res = match client::unregister_self_node(&cfg).await {
            Ok(()) => Ok(()),
            Err((true, _)) => {
                let fresh = self.refresh_tokens().await?;
                client::unregister_self_node(&fresh)
                    .await
                    .map_err(|(_, m)| m)
            }
            Err((false, m)) => Err(m),
        };
        if res.is_err() {
            let _ = self.clear_all_keys_on_proxy().await;
        }
        res
    }
}
