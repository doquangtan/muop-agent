//! Wake-on-LAN (WoL) và thông tin card mạng thật (NIC) của máy chủ.
//!
//! - `collect_wake_info`: liệt kê NIC thật có IPv4 (loại giao diện ảo như lo, docker*, veth*, br-*,
//!   virbr*, wt*), kèm địa chỉ MAC, IPv4, broadcast và gợi ý bật WoL (`wolHint`).
//! - `send_wake`: kiểm tra MAC, dựng magic packet 102 byte (6×0xFF + 16×MAC) và gửi UDP broadcast
//!   tới `255.255.255.255` cùng broadcast từng subnet LAN (cổng 9 và 7, hoặc cổng chỉ định).

use crate::infra::{platform, tools};
use crate::scanner;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::net::{Ipv4Addr, SocketAddr};
use std::path::Path;
use std::process::{Command, Stdio};
use tokio::net::UdpSocket;

/// Số byte cố định của một Wake-on-LAN magic packet: 6 byte 0xFF + 16 lần lặp MAC 6 byte.
pub const MAGIC_PACKET_LEN: usize = 102;

/// Các cổng UDP mặc định cho Wake-on-LAN khi người dùng không chỉ định `port`.
pub const DEFAULT_WOL_PORTS: [u16; 2] = [9, 7];

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WakeNicInfo {
    pub name: String,
    pub mac: String,
    pub ip: String,
    pub broadcast: String,
    /// Trạng thái hỗ trợ/bật WoL đọc từ hệ điều hành: `"enabled"` | `"disabled"` | `"unknown"`.
    pub wol_hint: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WakeInfoResponse {
    pub ok: bool,
    pub platform: String,
    pub hostname: String,
    pub nics: Vec<WakeNicInfo>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub error: String,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WakeSendRequest {
    pub mac: String,
    #[serde(default)]
    pub broadcast: Option<String>,
    #[serde(default)]
    pub port: Option<i64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WakeSentTarget {
    pub target: String,
    pub port: u16,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct WakeSendResponse {
    pub ok: bool,
    pub sent: Vec<WakeSentTarget>,
    pub error: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WakeError {
    BadRequest(String),
    Io(String),
}

/// Thông tin IPv4 + broadcast trích xuất từ đầu ra công cụ hệ thống cho một giao diện mạng.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InterfaceIpv4 {
    pub name: String,
    pub ip: Ipv4Addr,
    pub broadcast: Ipv4Addr,
}

/// Kiểm tra tên giao diện có phải giao diện ảo / loopback cần loại khỏi danh sách NIC thật không.
pub fn is_virtual_interface(name: &str) -> bool {
    let trimmed = name.trim();
    if trimmed.is_empty() {
        return true;
    }
    let is_loopback = trimmed == "lo"
        || (trimmed.starts_with("lo")
            && trimmed.len() > 2
            && trimmed[2..].bytes().all(|b| b.is_ascii_digit()));
    if is_loopback {
        return true;
    }
    const VIRTUAL_PREFIXES: &[&str] = &[
        "docker", "veth", "br-", "virbr", "wt", "utun", "awdl", "llw", "anpi", "gif", "stf",
    ];
    VIRTUAL_PREFIXES
        .iter()
        .any(|prefix| trimmed.starts_with(prefix))
}

/// Phân tích địa chỉ MAC 6 byte hex, chấp nhận ngăn cách bằng `:` hoặc `-` (không trộn lẫn).
pub fn parse_mac(raw: &str) -> Result<[u8; 6], String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("Địa chỉ MAC không được để trống".to_string());
    }
    let has_colon = trimmed.contains(':');
    let has_dash = trimmed.contains('-');
    if has_colon && has_dash {
        return Err(
            "Địa chỉ MAC không hợp lệ: không được trộn dấu ':' và '-' trong cùng một địa chỉ"
                .to_string(),
        );
    }
    let sep = if has_colon {
        ':'
    } else if has_dash {
        '-'
    } else {
        return Err(
            "Địa chỉ MAC không hợp lệ: cần 6 cặp hex ngăn cách bằng ':' hoặc '-' (ví dụ aa:bb:cc:dd:ee:ff)"
                .to_string(),
        );
    };
    let parts: Vec<&str> = trimmed.split(sep).collect();
    if parts.len() != 6 {
        return Err(
            "Địa chỉ MAC không hợp lệ: phải gồm đúng 6 byte hex (ví dụ aa:bb:cc:dd:ee:ff)"
                .to_string(),
        );
    }
    let mut bytes = [0u8; 6];
    for (i, part) in parts.iter().enumerate() {
        if part.len() != 2 || !part.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(format!(
                "Địa chỉ MAC không hợp lệ: phần thứ {} ('{part}') không phải 2 ký tự hex",
                i + 1
            ));
        }
        bytes[i] = u8::from_str_radix(part, 16)
            .map_err(|_| format!("Địa chỉ MAC không hợp lệ ở phần '{part}'"))?;
    }
    Ok(bytes)
}

/// Chuẩn hóa địa chỉ MAC sang dạng chữ thường `xx:xx:xx:xx:xx:xx`.
pub fn format_mac(mac: &[u8; 6]) -> String {
    format!(
        "{:02x}:{:02x}:{:02x}:{:02x}:{:02x}:{:02x}",
        mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]
    )
}

/// Kiểm tra MAC có hợp lệ để gửi Wake-on-LAN không (không toàn 0 và không phải broadcast FF:..:FF).
pub fn validate_wol_mac(raw: &str) -> Result<[u8; 6], String> {
    let mac = parse_mac(raw)?;
    if mac == [0u8; 6] {
        return Err("Địa chỉ MAC toàn số 0 không hợp lệ cho Wake-on-LAN".to_string());
    }
    if mac == [0xff; 6] {
        return Err(
            "Địa chỉ MAC broadcast (ff:ff:ff:ff:ff:ff) không hợp lệ cho Wake-on-LAN".to_string(),
        );
    }
    Ok(mac)
}

/// Dựng gói Wake-on-LAN magic packet đúng 102 byte: 6 byte `0xFF` nối tiếp 16 lần lặp MAC 6 byte.
pub fn build_magic_packet(mac: [u8; 6]) -> [u8; MAGIC_PACKET_LEN] {
    let mut packet = [0u8; MAGIC_PACKET_LEN];
    packet[..6].fill(0xff);
    for i in 0..16 {
        let start = 6 + i * 6;
        packet[start..start + 6].copy_from_slice(&mac);
    }
    packet
}

/// Tính địa chỉ broadcast IPv4 từ IP và độ dài prefix CIDR (`0..=32`).
pub fn broadcast_from_prefix(ip: Ipv4Addr, prefix_len: u8) -> Option<Ipv4Addr> {
    if prefix_len > 32 {
        return None;
    }
    let mask = if prefix_len == 0 {
        0u32
    } else {
        !0u32 << (32 - prefix_len)
    };
    Some(Ipv4Addr::from(u32::from(ip) | !mask))
}

/// Tính địa chỉ broadcast IPv4 từ IP và netmask IPv4.
pub fn broadcast_from_netmask(ip: Ipv4Addr, mask: Ipv4Addr) -> Ipv4Addr {
    Ipv4Addr::from(u32::from(ip) | !u32::from(mask))
}

/// Phân tích chuỗi netmask dạng hex (`0xffffff00`, hay gặp trên macOS `ifconfig`) hoặc dạng thập phân
/// (`255.255.255.0`).
pub fn parse_netmask(raw: &str) -> Option<Ipv4Addr> {
    let trimmed = raw.trim();
    if let Some(hex_str) = trimmed
        .strip_prefix("0x")
        .or_else(|| trimmed.strip_prefix("0X"))
    {
        let value = u32::from_str_radix(hex_str, 16).ok()?;
        return Some(Ipv4Addr::from(value));
    }
    trimmed.parse::<Ipv4Addr>().ok()
}

/// Chuẩn hóa nội dung `/sys/class/net/<if>/device/power/wakeup` thành `enabled` | `disabled` | `unknown`.
pub fn parse_linux_wakeup_hint(raw: Option<&str>) -> &'static str {
    match raw.map(str::trim) {
        Some(s) if s.eq_ignore_ascii_case("enabled") => "enabled",
        Some(s) if s.eq_ignore_ascii_case("disabled") => "disabled",
        _ => "unknown",
    }
}

/// Phân tích đầu ra lệnh `ip -o -4 addr show` trên Linux thành danh sách `(name, ip, broadcast)`.
pub fn parse_linux_ip_addr_output(output: &str) -> Vec<InterfaceIpv4> {
    let mut entries = Vec::new();
    for line in output.lines() {
        let tokens: Vec<&str> = line.split_whitespace().collect();
        if tokens.len() < 4 {
            continue;
        }
        // Dạng: `3: enp5s0    inet 192.168.31.96/24 brd 192.168.31.255 scope ...`
        let raw_name = tokens[1].trim_end_matches(':');
        let name = raw_name.split('@').next().unwrap_or(raw_name).trim();
        if name.is_empty() {
            continue;
        }
        let Some(inet_pos) = tokens.iter().position(|&t| t == "inet") else {
            continue;
        };
        let Some(addr_cidr) = tokens.get(inet_pos + 1) else {
            continue;
        };
        let (ip_str, prefix_opt) = match addr_cidr.split_once('/') {
            Some((ip_s, p_s)) => (ip_s, p_s.parse::<u8>().ok()),
            None => (*addr_cidr, None),
        };
        let Ok(ip) = ip_str.parse::<Ipv4Addr>() else {
            continue;
        };
        if ip.is_loopback() {
            continue;
        }
        let explicit_brd = tokens
            .iter()
            .position(|&t| t == "brd")
            .and_then(|pos| tokens.get(pos + 1))
            .and_then(|s| s.parse::<Ipv4Addr>().ok());
        let broadcast = match explicit_brd {
            Some(brd) => brd,
            None => match prefix_opt.and_then(|p| broadcast_from_prefix(ip, p)) {
                Some(brd) => brd,
                None => continue,
            },
        };
        entries.push(InterfaceIpv4 {
            name: name.to_string(),
            ip,
            broadcast,
        });
    }
    entries
}

/// Phân tích đầu ra `pmset -g` trên macOS, trích giá trị dòng `womp` thành `enabled` | `disabled` | `unknown`.
pub fn parse_macos_pmset_womp(output: &str) -> &'static str {
    for line in output.lines() {
        let mut parts = line.split_whitespace();
        if parts.next() == Some("womp") {
            return match parts.next() {
                Some("1") => "enabled",
                Some("0") => "disabled",
                _ => "unknown",
            };
        }
    }
    "unknown"
}

/// Phân tích đầu ra lệnh `ifconfig` trên macOS thành danh sách NIC thật có IPv4 và MAC hợp lệ.
pub fn parse_macos_ifconfig_output(output: &str, wol_hint: &str) -> Vec<WakeNicInfo> {
    struct Block {
        name: String,
        mac: Option<[u8; 6]>,
        ipv4: Option<(Ipv4Addr, Ipv4Addr)>,
    }

    let mut blocks: Vec<Block> = Vec::new();
    let mut current: Option<Block> = None;

    for line in output.lines() {
        if line.trim().is_empty() {
            continue;
        }
        let is_header = !line.starts_with(' ') && !line.starts_with('\t');
        if is_header {
            if let Some(prev) = current.take() {
                blocks.push(prev);
            }
            if let Some((raw_name, _)) = line.split_once(':') {
                let name = raw_name.trim().to_string();
                if !name.is_empty() {
                    current = Some(Block {
                        name,
                        mac: None,
                        ipv4: None,
                    });
                }
            }
            continue;
        }

        let Some(block) = current.as_mut() else {
            continue;
        };
        let tokens: Vec<&str> = line.split_whitespace().collect();
        if tokens.len() < 2 {
            continue;
        }
        match tokens[0] {
            "ether" | "lladdr" => {
                if block.mac.is_none() {
                    if let Ok(mac) = parse_mac(tokens[1]) {
                        if mac != [0u8; 6] && mac != [0xff; 6] {
                            block.mac = Some(mac);
                        }
                    }
                }
            }
            "inet" => {
                let Ok(ip) = tokens[1].parse::<Ipv4Addr>() else {
                    continue;
                };
                if ip.is_loopback() {
                    continue;
                }
                let explicit_brd = tokens
                    .iter()
                    .position(|&t| t == "broadcast")
                    .and_then(|pos| tokens.get(pos + 1))
                    .and_then(|s| s.parse::<Ipv4Addr>().ok());
                let computed_brd = tokens
                    .iter()
                    .position(|&t| t == "netmask")
                    .and_then(|pos| tokens.get(pos + 1))
                    .and_then(|s| parse_netmask(s))
                    .map(|mask| broadcast_from_netmask(ip, mask));
                let Some(broadcast) = explicit_brd.or(computed_brd) else {
                    continue;
                };
                // Ưu tiên giữ IPv4 không phải link-local (169.254.x.x) nếu giao diện có nhiều địa chỉ
                let replace = match block.ipv4 {
                    None => true,
                    Some((prev_ip, _)) => prev_ip.is_link_local() && !ip.is_link_local(),
                };
                if replace {
                    block.ipv4 = Some((ip, broadcast));
                }
            }
            _ => {}
        }
    }
    if let Some(last) = current.take() {
        blocks.push(last);
    }

    let mut result = Vec::new();
    for block in blocks {
        if is_virtual_interface(&block.name) {
            continue;
        }
        let (Some(mac), Some((ip, broadcast))) = (block.mac, block.ipv4) else {
            continue;
        };
        result.push(WakeNicInfo {
            name: block.name,
            mac: format_mac(&mac),
            ip: ip.to_string(),
            broadcast: broadcast.to_string(),
            wol_hint: wol_hint.to_string(),
        });
    }
    result
}

/// Sắp xếp NIC thật ưu tiên các IP xuất hiện trong `scanner::detect_lan_ips()`, sau đó theo tên.
fn sort_nics_by_lan_priority(nics: &mut [WakeNicInfo], lan_ips: &[String]) {
    nics.sort_by(|a, b| {
        let pos_a = lan_ips
            .iter()
            .position(|ip| ip == &a.ip)
            .unwrap_or(usize::MAX);
        let pos_b = lan_ips
            .iter()
            .position(|ip| ip == &b.ip)
            .unwrap_or(usize::MAX);
        pos_a.cmp(&pos_b).then_with(|| a.name.cmp(&b.name))
    });
}

/// Kết hợp dữ liệu `/sys/class/net` và danh sách IPv4 của Linux (tách hàm nhận `sys_net_dir` để test).
pub fn collect_linux_nics_from_dir(
    sys_net_dir: &Path,
    ipv4_entries: &[InterfaceIpv4],
    lan_ips: &[String],
) -> Result<Vec<WakeNicInfo>, String> {
    let mut ip_by_if: HashMap<&str, (Ipv4Addr, Ipv4Addr)> = HashMap::new();
    for entry in ipv4_entries {
        let replace = match ip_by_if.get(entry.name.as_str()) {
            None => true,
            Some((prev_ip, _)) => prev_ip.is_link_local() && !entry.ip.is_link_local(),
        };
        if replace {
            ip_by_if.insert(entry.name.as_str(), (entry.ip, entry.broadcast));
        }
    }

    let read_dir = fs::read_dir(sys_net_dir).map_err(|e| {
        format!(
            "Không đọc được thư mục giao diện mạng {}: {e}",
            sys_net_dir.display()
        )
    })?;

    let mut nics = Vec::new();
    for entry_res in read_dir {
        let Ok(entry) = entry_res else {
            continue;
        };
        let name = entry.file_name().to_string_lossy().into_owned();
        if is_virtual_interface(&name) {
            continue;
        }
        let Some(&(ip, broadcast)) = ip_by_if.get(name.as_str()) else {
            continue;
        };
        let if_dir = entry.path();
        let Ok(mac_raw) = fs::read_to_string(if_dir.join("address")) else {
            continue;
        };
        let Ok(mac) = parse_mac(&mac_raw) else {
            continue;
        };
        if mac == [0u8; 6] || mac == [0xff; 6] {
            continue;
        }
        let wakeup_raw = fs::read_to_string(if_dir.join("device/power/wakeup")).ok();
        let wol_hint = parse_linux_wakeup_hint(wakeup_raw.as_deref());
        nics.push(WakeNicInfo {
            name,
            mac: format_mac(&mac),
            ip: ip.to_string(),
            broadcast: broadcast.to_string(),
            wol_hint: wol_hint.to_string(),
        });
    }

    sort_nics_by_lan_priority(&mut nics, lan_ips);
    Ok(nics)
}

fn run_tool(name: &str, args: &[&str]) -> Result<String, String> {
    let bin = tools::require(name)?;
    let out = Command::new(&bin)
        .args(args)
        .stdin(Stdio::null())
        .output()
        .map_err(|e| format!("Không chạy được `{name}`: {e}"))?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return Err(if stderr.is_empty() {
            format!("Lệnh `{name}` thoát với mã lỗi {}", out.status)
        } else {
            format!("Lệnh `{name}` báo lỗi: {stderr}")
        });
    }
    Ok(String::from_utf8_lossy(&out.stdout).into_owned())
}

fn list_nics_linux() -> Result<(Vec<WakeNicInfo>, Option<String>), String> {
    let ip_out = run_tool("ip", &["-o", "-4", "addr", "show"])?;
    let ipv4_entries = parse_linux_ip_addr_output(&ip_out);
    let lan_ips = scanner::detect_lan_ips();
    let nics = collect_linux_nics_from_dir(Path::new("/sys/class/net"), &ipv4_entries, &lan_ips)?;
    Ok((nics, None))
}

fn list_nics_macos() -> Result<(Vec<WakeNicInfo>, Option<String>), String> {
    let ifconfig_out = run_tool("ifconfig", &[])?;
    let (wol_hint, warning) = match run_tool("pmset", &["-g"]) {
        Ok(pmset_out) => (parse_macos_pmset_womp(&pmset_out), None),
        Err(err) => ("unknown", Some(err)),
    };
    let mut nics = parse_macos_ifconfig_output(&ifconfig_out, wol_hint);
    let lan_ips = scanner::detect_lan_ips();
    sort_nics_by_lan_priority(&mut nics, &lan_ips);
    Ok((nics, warning))
}

/// Thu thập danh sách NIC thật và thông tin Wake-on-LAN của máy chủ hiện tại.
pub fn collect_wake_info() -> WakeInfoResponse {
    let platform_name = platform::name().to_string();
    let hostname = scanner::detect_hostname();

    let res = if platform::IS_MACOS {
        list_nics_macos()
    } else if platform::IS_LINUX {
        list_nics_linux()
    } else {
        Err("Nền tảng này chưa hỗ trợ quét thông tin Wake-on-LAN".to_string())
    };

    match res {
        Ok((nics, warning)) => WakeInfoResponse {
            ok: true,
            platform: platform_name,
            hostname,
            nics,
            error: warning.unwrap_or_default(),
        },
        Err(err) => WakeInfoResponse {
            ok: false,
            platform: platform_name,
            hostname,
            nics: Vec::new(),
            error: err,
        },
    }
}

/// Thu thập các địa chỉ broadcast đích mặc định: `255.255.255.255` + broadcast của từng subnet LAN.
pub fn collect_default_broadcast_targets() -> Vec<Ipv4Addr> {
    let mut targets = vec![Ipv4Addr::BROADCAST];
    let mut seen: HashSet<Ipv4Addr> = HashSet::from([Ipv4Addr::BROADCAST]);

    let info = collect_wake_info();
    for nic in info.nics {
        if let Ok(brd) = nic.broadcast.parse::<Ipv4Addr>() {
            if seen.insert(brd) {
                targets.push(brd);
            }
        }
    }

    // Dự phòng nếu chưa lấy được broadcast từ NIC: suy broadcast /24 từ `scanner::detect_lan_ips()`.
    if targets.len() == 1 {
        for raw_ip in scanner::detect_lan_ips() {
            if let Ok(ip) = raw_ip.parse::<Ipv4Addr>() {
                if !ip.is_loopback() {
                    if let Some(brd) = broadcast_from_prefix(ip, 24) {
                        if seen.insert(brd) {
                            targets.push(brd);
                        }
                    }
                }
            }
        }
    }

    targets
}

/// Kiểm tra và phân giải danh sách cổng UDP từ tham số `port?`.
pub fn resolve_ports(port: Option<i64>) -> Result<Vec<u16>, String> {
    match port {
        None => Ok(DEFAULT_WOL_PORTS.to_vec()),
        Some(p) if (1..=65535).contains(&p) => Ok(vec![p as u16]),
        Some(_) => Err("Cổng UDP không hợp lệ: phải nằm trong khoảng 1–65535".to_string()),
    }
}

/// Kiểm tra và gửi Wake-on-LAN magic packet qua UDP broadcast.
pub async fn send_wake(req: WakeSendRequest) -> Result<Vec<WakeSentTarget>, WakeError> {
    let mac = validate_wol_mac(&req.mac).map_err(WakeError::BadRequest)?;
    let ports = resolve_ports(req.port).map_err(WakeError::BadRequest)?;

    let targets: Vec<Ipv4Addr> = match req
        .broadcast
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        Some(raw) => {
            let ip = raw.parse::<Ipv4Addr>().map_err(|_| {
                WakeError::BadRequest(format!("Địa chỉ broadcast không phải IPv4 hợp lệ: {raw}"))
            })?;
            vec![ip]
        }
        None => tokio::task::spawn_blocking(collect_default_broadcast_targets)
            .await
            .unwrap_or_else(|_| vec![Ipv4Addr::BROADCAST]),
    };

    let packet = build_magic_packet(mac);
    let socket = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0))
        .await
        .map_err(|e| WakeError::Io(format!("Không mở được socket UDP để gửi WoL: {e}")))?;
    socket
        .set_broadcast(true)
        .map_err(|e| WakeError::Io(format!("Không bật được chế độ UDP broadcast: {e}")))?;

    let mut sent = Vec::new();
    let mut last_err: Option<String> = None;

    for target in targets {
        for &port in &ports {
            let dest = SocketAddr::from((target, port));
            match socket.send_to(&packet, dest).await {
                Ok(n) if n == packet.len() => {
                    sent.push(WakeSentTarget {
                        target: target.to_string(),
                        port,
                    });
                }
                Ok(n) => {
                    last_err = Some(format!("Chỉ gửi được {n}/{} byte tới {dest}", packet.len()));
                }
                Err(e) => {
                    tracing::warn!("Gửi gói WoL tới {dest} thất bại: {e}");
                    last_err = Some(format!("Không gửi được gói WoL tới {dest}: {e}"));
                }
            }
        }
    }

    if sent.is_empty() {
        return Err(WakeError::Io(last_err.unwrap_or_else(|| {
            "Không gửi được gói đánh thức Wake-on-LAN tới bất kỳ đích nào".to_string()
        })));
    }

    Ok(sent)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn magic_packet_is_102_bytes_with_sync_stream_and_16_mac_copies() {
        let mac = [0x70, 0x85, 0xc2, 0x3c, 0xf5, 0x1d];
        let packet = build_magic_packet(mac);
        assert_eq!(packet.len(), 102);
        assert_eq!(&packet[..6], &[0xff; 6]);
        for i in 0..16 {
            let start = 6 + i * 6;
            assert_eq!(&packet[start..start + 6], &mac);
        }
    }

    #[test]
    fn parse_mac_accepts_colon_and_dash_and_rejects_invalid() {
        assert_eq!(
            parse_mac("70:85:c2:3c:f5:1d").unwrap(),
            [0x70, 0x85, 0xc2, 0x3c, 0xf5, 0x1d]
        );
        assert_eq!(
            parse_mac(" 70-85-C2-3C-F5-1D ").unwrap(),
            [0x70, 0x85, 0xc2, 0x3c, 0xf5, 0x1d]
        );
        assert_eq!(
            format_mac(&[0x70, 0x85, 0xc2, 0x3c, 0xf5, 0x1d]),
            "70:85:c2:3c:f5:1d"
        );

        // Các định dạng sai
        for bad in [
            "",
            "   ",
            "7085c23cf51d",
            "70:85:c2:3c:f5",
            "70:85:c2:3c:f5:1d:00",
            "70:85-c2:3c:f5:1d",
            "70:85:zz:3c:f5:1d",
            "7:85:c2:3c:f5:1d",
            "700:85:c2:3c:f5:1d",
            "not-a-mac",
        ] {
            let err = parse_mac(bad).unwrap_err();
            assert!(
                err.contains("MAC"),
                "Lỗi phải bằng tiếng Việt rõ ràng cho '{bad}': {err}"
            );
        }

        // MAC toàn 0 hoặc broadcast không hợp lệ cho WoL
        assert!(validate_wol_mac("00:00:00:00:00:00").is_err());
        assert!(validate_wol_mac("ff:ff:ff:ff:ff:ff").is_err());
    }

    #[test]
    fn broadcast_calculation_from_prefix_and_netmask() {
        assert_eq!(
            broadcast_from_prefix(Ipv4Addr::new(192, 168, 31, 96), 24),
            Some(Ipv4Addr::new(192, 168, 31, 255))
        );
        assert_eq!(
            broadcast_from_prefix(Ipv4Addr::new(10, 20, 30, 40), 16),
            Some(Ipv4Addr::new(10, 20, 255, 255))
        );
        assert_eq!(
            broadcast_from_prefix(Ipv4Addr::new(192, 168, 1, 50), 26),
            Some(Ipv4Addr::new(192, 168, 1, 63))
        );
        assert_eq!(
            broadcast_from_prefix(Ipv4Addr::new(192, 168, 1, 10), 32),
            Some(Ipv4Addr::new(192, 168, 1, 10))
        );
        assert_eq!(
            broadcast_from_prefix(Ipv4Addr::new(192, 168, 1, 10), 0),
            Some(Ipv4Addr::new(255, 255, 255, 255))
        );
        assert_eq!(
            broadcast_from_prefix(Ipv4Addr::new(192, 168, 1, 10), 33),
            None
        );

        let mask_hex = parse_netmask("0xffffff00").unwrap();
        assert_eq!(mask_hex, Ipv4Addr::new(255, 255, 255, 0));
        assert_eq!(
            broadcast_from_netmask(Ipv4Addr::new(192, 168, 1, 42), mask_hex),
            Ipv4Addr::new(192, 168, 1, 255)
        );
        let mask_dec = parse_netmask("255.255.240.0").unwrap();
        assert_eq!(
            broadcast_from_netmask(Ipv4Addr::new(172, 16, 5, 10), mask_dec),
            Ipv4Addr::new(172, 16, 15, 255)
        );
        assert!(parse_netmask("invalid").is_none());
    }

    #[test]
    fn filters_out_virtual_interfaces_and_keeps_physical_nics() {
        for virt in [
            "",
            "lo",
            "lo0",
            "docker0",
            "docker_gwbridge",
            "veth1099379",
            "br-9a3b9c41ed47",
            "virbr0",
            "wt0",
            "utun0",
            "awdl0",
            "llw0",
        ] {
            assert!(
                is_virtual_interface(virt),
                "Phải loại giao diện ảo '{virt}'"
            );
        }
        for phys in ["enp5s0", "enp0s25", "eth0", "en0", "en1", "wlp6s0", "wlan0"] {
            assert!(
                !is_virtual_interface(phys),
                "Không được loại NIC thật '{phys}'"
            );
        }
    }

    #[test]
    fn parses_linux_ip_addr_and_wakeup_hint() {
        let sample = "\
1: lo    inet 127.0.0.1/8 scope host lo\\       valid_lft forever preferred_lft forever
3: enp5s0    inet 192.168.31.96/24 brd 192.168.31.255 scope global noprefixroute enp5s0\\       valid_lft forever preferred_lft forever
4: eth1@if9    inet 10.0.5.12/24 scope global eth1\\       valid_lft forever preferred_lft forever
5: docker0    inet 172.17.0.1/16 brd 172.17.255.255 scope global docker0\\       valid_lft forever preferred_lft forever
";
        let parsed = parse_linux_ip_addr_output(sample);
        assert_eq!(parsed.len(), 3);
        assert_eq!(parsed[0].name, "enp5s0");
        assert_eq!(parsed[0].ip, Ipv4Addr::new(192, 168, 31, 96));
        assert_eq!(parsed[0].broadcast, Ipv4Addr::new(192, 168, 31, 255));
        // Thiếu `brd` -> tự tính từ CIDR /24
        assert_eq!(parsed[1].name, "eth1");
        assert_eq!(parsed[1].ip, Ipv4Addr::new(10, 0, 5, 12));
        assert_eq!(parsed[1].broadcast, Ipv4Addr::new(10, 0, 5, 255));

        assert_eq!(parse_linux_wakeup_hint(Some("enabled\n")), "enabled");
        assert_eq!(parse_linux_wakeup_hint(Some("disabled\n")), "disabled");
        assert_eq!(parse_linux_wakeup_hint(Some("")), "unknown");
        assert_eq!(parse_linux_wakeup_hint(None), "unknown");
    }

    #[test]
    fn parses_macos_ifconfig_and_pmset_womp() {
        let pmset_on = "System-wide power settings:\nCurrently in use:\n standby              1\n womp                 1\n sleep                0\n";
        let pmset_off = "System-wide power settings:\n womp                 0\n";
        let pmset_none = "System-wide power settings:\n sleep                0\n";
        assert_eq!(parse_macos_pmset_womp(pmset_on), "enabled");
        assert_eq!(parse_macos_pmset_womp(pmset_off), "disabled");
        assert_eq!(parse_macos_pmset_womp(pmset_none), "unknown");

        let ifconfig_sample = "\
lo0: flags=8049<UP,LOOPBACK,RUNNING,MULTICAST> mtu 16384
\tinet 127.0.0.1 netmask 0xff000000
en0: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
\tether A4:83:E7:12:34:56
\tinet 192.168.1.42 netmask 0xffffff00 broadcast 192.168.1.255
\tstatus: active
en1: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
\tether 10:20:30:40:50:60
\tinet 10.10.2.5 netmask 0xffff0000
en2: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
\tether aa:bb:cc:dd:ee:ff
\tstatus: inactive
docker0: flags=8863<UP,BROADCAST,RUNNING> mtu 1500
\tether 02:42:ac:11:00:01
\tinet 172.17.0.1 netmask 0xffff0000 broadcast 172.17.255.255
utun0: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1380
\tinet 100.64.0.1 --> 100.64.0.1 netmask 0xffff0000
";
        let nics = parse_macos_ifconfig_output(ifconfig_sample, parse_macos_pmset_womp(pmset_on));
        assert_eq!(nics.len(), 2);
        assert_eq!(
            nics[0],
            WakeNicInfo {
                name: "en0".to_string(),
                mac: "a4:83:e7:12:34:56".to_string(),
                ip: "192.168.1.42".to_string(),
                broadcast: "192.168.1.255".to_string(),
                wol_hint: "enabled".to_string(),
            }
        );
        // en1 không có token `broadcast` -> tự tính từ `netmask 0xffff0000`
        assert_eq!(
            nics[1],
            WakeNicInfo {
                name: "en1".to_string(),
                mac: "10:20:30:40:50:60".to_string(),
                ip: "10.10.2.5".to_string(),
                broadcast: "10.10.255.255".to_string(),
                wol_hint: "enabled".to_string(),
            }
        );
    }

    #[test]
    fn resolve_ports_validates_range() {
        assert_eq!(resolve_ports(None).unwrap(), vec![9, 7]);
        assert_eq!(resolve_ports(Some(9)).unwrap(), vec![9]);
        assert_eq!(resolve_ports(Some(65535)).unwrap(), vec![65535]);
        assert!(resolve_ports(Some(0)).is_err());
        assert!(resolve_ports(Some(-1)).is_err());
        assert!(resolve_ports(Some(65536)).is_err());
    }

    #[test]
    fn dto_serializes_camel_case() {
        let nic = WakeNicInfo {
            name: "enp5s0".into(),
            mac: "70:85:c2:3c:f5:1d".into(),
            ip: "192.168.31.96".into(),
            broadcast: "192.168.31.255".into(),
            wol_hint: "enabled".into(),
        };
        let v = serde_json::to_value(&nic).unwrap();
        assert_eq!(v["wolHint"], "enabled");
        assert!(v.get("wol_hint").is_none());
    }

    #[tokio::test]
    async fn send_wake_delivers_exact_102_byte_magic_packet_to_loopback() {
        let listener = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();

        let mac_str = "70-85-C2-3C-F5-1D";
        let expected = build_magic_packet([0x70, 0x85, 0xc2, 0x3c, 0xf5, 0x1d]);

        let sent = send_wake(WakeSendRequest {
            mac: mac_str.to_string(),
            broadcast: Some("127.0.0.1".to_string()),
            port: Some(port as i64),
        })
        .await
        .unwrap();

        assert_eq!(
            sent,
            vec![WakeSentTarget {
                target: "127.0.0.1".to_string(),
                port,
            }]
        );

        let mut buf = [0u8; 256];
        let (len, _) = tokio::time::timeout(Duration::from_secs(2), listener.recv_from(&mut buf))
            .await
            .expect("Chờ gói WoL quá thời gian")
            .unwrap();
        assert_eq!(len, 102);
        assert_eq!(&buf[..len], &expected);
    }

    #[tokio::test]
    async fn send_wake_rejects_bad_mac_broadcast_and_port() {
        let err = send_wake(WakeSendRequest {
            mac: "invalid-mac".into(),
            broadcast: Some("127.0.0.1".into()),
            port: Some(9),
        })
        .await
        .unwrap_err();
        assert!(matches!(err, WakeError::BadRequest(_)));

        let err = send_wake(WakeSendRequest {
            mac: "70:85:c2:3c:f5:1d".into(),
            broadcast: Some("not-an-ip".into()),
            port: Some(9),
        })
        .await
        .unwrap_err();
        assert!(matches!(err, WakeError::BadRequest(_)));

        let err = send_wake(WakeSendRequest {
            mac: "70:85:c2:3c:f5:1d".into(),
            broadcast: Some("127.0.0.1".into()),
            port: Some(0),
        })
        .await
        .unwrap_err();
        assert!(matches!(err, WakeError::BadRequest(_)));
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn collect_wake_info_on_linux_excludes_virtual_nics_and_matches_sysfs_mac() {
        let info = collect_wake_info();
        assert!(info.ok, "collect_wake_info thất bại: {}", info.error);
        assert_eq!(info.platform, "linux");
        for nic in &info.nics {
            assert!(
                !is_virtual_interface(&nic.name),
                "Lọt giao diện ảo: {}",
                nic.name
            );
            assert!(parse_mac(&nic.mac).is_ok());
            assert!(nic.ip.parse::<Ipv4Addr>().is_ok());
            assert!(nic.broadcast.parse::<Ipv4Addr>().is_ok());
            assert!(matches!(
                nic.wol_hint.as_str(),
                "enabled" | "disabled" | "unknown"
            ));
        }
        // Nếu máy chạy test có enp5s0 đang gắn IPv4 thì đối chiếu đúng MAC trong /sys/class/net
        if let Ok(expected_mac) = fs::read_to_string("/sys/class/net/enp5s0/address") {
            let expected = expected_mac.trim().to_ascii_lowercase();
            let enp5s0 = info
                .nics
                .iter()
                .find(|n| n.name == "enp5s0")
                .expect("Phải trả về NIC thật enp5s0");
            assert_eq!(enp5s0.mac, expected);
        }
    }

    #[test]
    fn collect_linux_nics_from_dir_filters_virtual_and_no_ipv4_and_reads_wakeup() {
        let base = std::env::temp_dir().join(format!(
            "muop-wake-sysfs-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        let create_if = |name: &str, mac: &str, wakeup: Option<&str>| {
            let dir = base.join(name);
            fs::create_dir_all(&dir).unwrap();
            fs::write(dir.join("address"), format!("{mac}\n")).unwrap();
            if let Some(w) = wakeup {
                let power = dir.join("device/power");
                fs::create_dir_all(&power).unwrap();
                fs::write(power.join("wakeup"), format!("{w}\n")).unwrap();
            }
        };

        create_if("enp5s0", "70:85:c2:3c:f5:1d", Some("enabled"));
        create_if("wlp6s0", "f4:06:69:f0:64:91", Some("disabled"));
        create_if("enp0s25", "70:85:c2:3c:f5:1f", None); // không có IPv4 -> bị loại
        create_if("lo", "00:00:00:00:00:00", None);
        create_if("docker0", "02:42:ac:11:00:01", None);
        create_if("veth1234", "0a:d1:ab:04:b2:61", None);
        create_if("br-9a3b9c41ed47", "4e:d4:53:26:99:17", None);
        create_if("virbr0", "52:54:00:cb:22:73", None);
        create_if("wt0", "", None);

        let ipv4s = vec![
            InterfaceIpv4 {
                name: "wlp6s0".into(),
                ip: Ipv4Addr::new(192, 168, 31, 99),
                broadcast: Ipv4Addr::new(192, 168, 31, 255),
            },
            InterfaceIpv4 {
                name: "enp5s0".into(),
                ip: Ipv4Addr::new(192, 168, 31, 96),
                broadcast: Ipv4Addr::new(192, 168, 31, 255),
            },
            InterfaceIpv4 {
                name: "docker0".into(),
                ip: Ipv4Addr::new(172, 17, 0, 1),
                broadcast: Ipv4Addr::new(172, 17, 255, 255),
            },
            InterfaceIpv4 {
                name: "br-9a3b9c41ed47".into(),
                ip: Ipv4Addr::new(172, 20, 0, 1),
                broadcast: Ipv4Addr::new(172, 20, 255, 255),
            },
        ];

        let lan_ips = vec!["192.168.31.96".to_string()];
        let nics = collect_linux_nics_from_dir(&base, &ipv4s, &lan_ips).unwrap();
        let _ = fs::remove_dir_all(&base);

        assert_eq!(nics.len(), 2);
        assert_eq!(
            nics[0],
            WakeNicInfo {
                name: "enp5s0".into(),
                mac: "70:85:c2:3c:f5:1d".into(),
                ip: "192.168.31.96".into(),
                broadcast: "192.168.31.255".into(),
                wol_hint: "enabled".into(),
            }
        );
        assert_eq!(
            nics[1],
            WakeNicInfo {
                name: "wlp6s0".into(),
                mac: "f4:06:69:f0:64:91".into(),
                ip: "192.168.31.99".into(),
                broadcast: "192.168.31.255".into(),
                wol_hint: "disabled".into(),
            }
        );
    }
}
