//! Đăng ký MCP server `muop-agent` vào Claude CLI (user scope) khi máy chủ khởi động.
//!
//! Mỗi lần khởi động: nếu Claude CLI đã có `muop-agent` trỏ đúng binary hiện tại với đối số `mcp` thì không
//! làm gì; chưa có hoặc trỏ tới binary khác (sau khi build/cài lại) thì gỡ rồi thêm lại.
//! agy: cấu hình MCP người dùng (`agy mcp add/list`, file `mcp_config.json`) được kiểm tra và đăng ký
//! theo cùng cách. Codex: `codex mcp add/list --json` (cấu hình `config.toml` dùng chung với extension).
//! OpenCode v2.7.0: kiểm tra và cập nhật đúng mục `mcp.servers.muop-agent` trong `opencode.json`
//! qua `crate::opencode::config::update` (giữ khóa lạ, giữ secret, tạo bản sao lưu `.bak`).

use std::path::{Path, PathBuf};
use std::process::Command;

use super::{ensure_claude_entry_in_home, ensure_codex_entry, HomeRegistration, SERVER_NAME};
use crate::cli_sandbox::{CliKind, SandboxProfile};

/// Tách `Command:` và `Args:` từ đầu ra `claude mcp get <tên>`. Trả về `None` nếu không đọc được.
pub fn parse_mcp_get(text: &str) -> Option<(String, Vec<String>)> {
    let mut command: Option<String> = None;
    let mut args: Option<Vec<String>> = None;
    for line in text.lines() {
        let t = line.trim();
        if let Some(v) = t.strip_prefix("Command:") {
            command = Some(v.trim().to_string());
        } else if let Some(v) = t.strip_prefix("Args:") {
            args = Some(v.split_whitespace().map(str::to_string).collect());
        }
    }
    Some((command?, args.unwrap_or_default()))
}

/// Cấu hình hiện có có đúng với binary này không
pub fn matches_current(text: &str, exe: &str) -> bool {
    match parse_mcp_get(text) {
        Some((command, args)) => command == exe && args == ["mcp"],
        None => false,
    }
}

fn claude_mcp_get(bin: &str) -> Option<String> {
    let out = Command::new(bin)
        .args(["mcp", "get", SERVER_NAME])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    Some(String::from_utf8_lossy(&out.stdout).into_owned())
}

/// Đảm bảo Claude CLI có `muop-agent` trỏ tới binary đang chạy. Trả về mô tả kết quả để ghi log.
pub fn ensure_claude_registration() -> String {
    let bin = match crate::claude::code::claude_bin() {
        Ok(b) => b,
        Err(e) => return format!("Bỏ qua đăng ký MCP cho Claude: {e}"),
    };
    let exe = match std::env::current_exe().and_then(|p| p.canonicalize()) {
        Ok(p) => p.to_string_lossy().into_owned(),
        Err(e) => return format!("Không xác định được đường dẫn binary: {e}"),
    };
    if let Some(text) = claude_mcp_get(&bin) {
        if matches_current(&text, &exe) {
            return "MCP muop-agent đã đăng ký trong Claude CLI".to_string();
        }
    }
    // Gỡ bản cũ (nếu có) rồi thêm lại; lỗi gỡ bỏ qua vì có thể chưa tồn tại
    let _ = Command::new(&bin)
        .args(["mcp", "remove", SERVER_NAME, "-s", "user"])
        .output();
    match Command::new(&bin)
        .args(["mcp", "add", "-s", "user", SERVER_NAME, "--", &exe, "mcp"])
        .output()
    {
        Ok(out) if out.status.success() => {
            format!("Đã đăng ký MCP muop-agent trong Claude CLI ({exe} mcp)")
        }
        Ok(out) => format!(
            "Đăng ký MCP muop-agent thất bại: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        ),
        Err(e) => format!("Không chạy được Claude CLI để đăng ký MCP: {e}"),
    }
}

/// Dòng `agy mcp list` có đúng `muop-agent` trỏ tới binary này (với đối số `mcp`) và đang bật
pub fn agy_list_matches(text: &str, exe: &str) -> bool {
    let want = format!("{exe} mcp");
    text.lines().any(|line| {
        line.split_whitespace().next() == Some(SERVER_NAME)
            && line.contains(&want)
            && line.contains("enabled")
    })
}

/// Đảm bảo agy có `muop-agent` trỏ tới binary đang chạy. `agy mcp add` cũng là lệnh cập nhật nên
/// chỉ gọi khi danh sách hiện tại chưa khớp.
pub fn ensure_agy_registration() -> String {
    let Some(bin) = crate::infra::tools::resolve("agy") else {
        return "Bỏ qua đăng ký MCP cho agy: không tìm thấy agy".to_string();
    };
    let exe = match std::env::current_exe().and_then(|p| p.canonicalize()) {
        Ok(p) => p.to_string_lossy().into_owned(),
        Err(e) => return format!("Không xác định được đường dẫn binary: {e}"),
    };
    if let Ok(out) = Command::new(&bin).args(["mcp", "list"]).output() {
        if out.status.success() && agy_list_matches(&String::from_utf8_lossy(&out.stdout), &exe) {
            return "MCP muop-agent đã đăng ký trong agy".to_string();
        }
    }
    match Command::new(&bin)
        .args(["mcp", "add", SERVER_NAME, "--", &exe, "mcp"])
        .output()
    {
        Ok(out) if out.status.success() => {
            format!("Đã đăng ký MCP muop-agent trong agy ({exe} mcp)")
        }
        Ok(out) => format!(
            "Đăng ký MCP muop-agent trong agy thất bại: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        ),
        Err(e) => format!("Không chạy được agy để đăng ký MCP: {e}"),
    }
}

/// Đầu ra `codex mcp list --json` có `muop-agent` trỏ tới binary này (đối số đúng `mcp`) và đang bật
pub fn codex_list_matches(text: &str, exe: &str) -> bool {
    let Ok(serde_json::Value::Array(items)) = serde_json::from_str::<serde_json::Value>(text)
    else {
        return false;
    };
    items.iter().any(|item| {
        item.get("name").and_then(|v| v.as_str()) == Some(SERVER_NAME)
            && item.get("enabled").and_then(|v| v.as_bool()) == Some(true)
            && item.pointer("/transport/command").and_then(|v| v.as_str()) == Some(exe)
            && item
                .pointer("/transport/args")
                .and_then(|v| v.as_array())
                .is_some_and(|args| args.len() == 1 && args[0].as_str() == Some("mcp"))
    })
}

/// Đảm bảo Codex (và OpenCode khi có) có `muop-agent` trỏ tới binary đang chạy.
/// Chưa khớp thì gỡ rồi thêm lại (Codex) hoặc cập nhật đúng mục `mcp.servers.muop-agent` (OpenCode).
pub fn ensure_codex_registration() -> String {
    format!(
        "{}; {}",
        ensure_codex_only(),
        ensure_opencode_registration()
    )
}

fn ensure_codex_only() -> String {
    let Some(bin) = crate::infra::tools::resolve("codex") else {
        return "Bỏ qua đăng ký MCP cho Codex: không tìm thấy codex".to_string();
    };
    let exe = match std::env::current_exe().and_then(|p| p.canonicalize()) {
        Ok(p) => p.to_string_lossy().into_owned(),
        Err(e) => return format!("Không xác định được đường dẫn binary: {e}"),
    };
    if let Ok(out) = Command::new(&bin).args(["mcp", "list", "--json"]).output() {
        if out.status.success() && codex_list_matches(&String::from_utf8_lossy(&out.stdout), &exe) {
            return "MCP muop-agent đã đăng ký trong Codex".to_string();
        }
    }
    // Gỡ bản cũ (nếu có) trước, lỗi gỡ (chưa có) không quan trọng
    let _ = Command::new(&bin)
        .args(["mcp", "remove", SERVER_NAME])
        .output();
    match Command::new(&bin)
        .args(["mcp", "add", SERVER_NAME, "--", &exe, "mcp"])
        .output()
    {
        Ok(out) if out.status.success() => {
            format!("Đã đăng ký MCP muop-agent trong Codex ({exe} mcp)")
        }
        Ok(out) => format!(
            "Đăng ký MCP muop-agent trong Codex thất bại: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        ),
        Err(e) => format!("Không chạy được codex để đăng ký MCP: {e}"),
    }
}

/// Bản ghi `mcp.servers.muop-agent` theo schema `Mcp.LocalConfigEncoded` của OpenCode v2.7.0.
pub fn opencode_mcp_entry(exe: &str, port: u16) -> serde_json::Value {
    serde_json::json!({
        "type": "local",
        "command": [exe, "mcp"],
        "environment": {
            "PORT": port.to_string(),
        },
    })
}

/// Kiểm tra tài liệu cấu hình OpenCode (đã parse) đã có `mcp.servers.muop-agent` khớp `exe` và `port`.
pub fn opencode_entry_matches(config: &serde_json::Value, exe: &str, port: u16) -> bool {
    let Some(entry) = config.pointer(&format!("/mcp/servers/{SERVER_NAME}")) else {
        return false;
    };
    entry.get("type").and_then(|v| v.as_str()) == Some("local")
        && entry
            .get("command")
            .and_then(|v| v.as_array())
            .is_some_and(|cmd| {
                cmd.len() == 2 && cmd[0].as_str() == Some(exe) && cmd[1].as_str() == Some("mcp")
            })
        && entry
            .pointer("/environment/PORT")
            .and_then(|v| v.as_str())
            .is_some_and(|p| p == port.to_string())
}

/// Đảm bảo tệp cấu hình OpenCode tại `path` có `mcp.servers.muop-agent` trỏ đúng `exe` và `port`.
/// Dùng `crate::opencode::config::update` để giữ nguyên thứ tự khóa, khóa lạ, secret `apiKey`,
/// các server MCP khác, và tạo bản sao lưu `.bak` an toàn (mode 0600). Không ghi nếu đã khớp.
pub fn ensure_opencode_entry(
    path: &Path,
    exe: &str,
    port: u16,
) -> Result<HomeRegistration, String> {
    if exe.trim().is_empty() {
        return Err("Đường dẫn binary rỗng".to_string());
    }
    // Kiểm tra trước không ghi đĩa: lỗi cú pháp JSON/JSONC sẽ dừng ngay, không ghi đè file người dùng.
    let current = crate::opencode::config::update(path, br#"{"config":{}}"#, false)?;
    let view = serde_json::to_value(&current)
        .map_err(|_| "Không đọc được cấu hình OpenCode hiện có".to_string())?;
    let config = &view["config"];
    if let Some(mcp) = config.get("mcp") {
        if !mcp.is_object() && !mcp.is_null() {
            return Err("Trường mcp trong cấu hình OpenCode không phải đối tượng".to_string());
        }
        if let Some(servers) = mcp.get("servers") {
            if !servers.is_object() && !servers.is_null() {
                return Err(
                    "Trường mcp.servers trong cấu hình OpenCode không phải đối tượng".to_string(),
                );
            }
        }
    }
    if opencode_entry_matches(config, exe, port) {
        return Ok(HomeRegistration::AlreadyPresent);
    }
    let existed = config
        .pointer(&format!("/mcp/servers/{SERVER_NAME}"))
        .is_some();
    let patch = serde_json::json!({
        "config": {
            "mcp": {
                "servers": {
                    SERVER_NAME: opencode_mcp_entry(exe, port),
                }
            }
        }
    });
    let body = serde_json::to_vec(&patch)
        .map_err(|_| "Không tuần tự hóa được bản vá MCP cho OpenCode".to_string())?;
    crate::opencode::config::update(path, &body, true)?;
    Ok(if existed {
        HomeRegistration::Updated
    } else {
        HomeRegistration::Added
    })
}

/// Đảm bảo OpenCode v2.7.0 có `mcp.servers.muop-agent` trỏ tới binary và cổng đang chạy.
/// Chỉ chạy khi tìm thấy binary `opencode`; ghi qua `opencode::config::update` để không mất cấu hình người dùng.
pub fn ensure_opencode_registration() -> String {
    if crate::infra::tools::resolve("opencode").is_none() {
        return "Bỏ qua đăng ký MCP cho OpenCode: không tìm thấy opencode".to_string();
    }
    let exe = match std::env::current_exe().and_then(|p| p.canonicalize()) {
        Ok(p) => p.to_string_lossy().into_owned(),
        Err(e) => return format!("Không xác định được đường dẫn binary: {e}"),
    };
    let path = match crate::opencode::config::path() {
        Ok(p) => p,
        Err(e) => return format!("Bỏ qua đăng ký MCP cho OpenCode: {e}"),
    };
    let port = crate::scanner::listen_port();
    match ensure_opencode_entry(&path, &exe, port) {
        Ok(HomeRegistration::AlreadyPresent) => {
            "MCP muop-agent đã đăng ký trong OpenCode".to_string()
        }
        Ok(HomeRegistration::Added) => {
            format!("Đã đăng ký MCP muop-agent trong OpenCode ({exe} mcp)")
        }
        Ok(HomeRegistration::Updated) => {
            format!("Đã cập nhật MCP muop-agent trong OpenCode ({exe} mcp)")
        }
        Err(e) => format!("Đăng ký MCP muop-agent trong OpenCode thất bại: {e}"),
    }
}

fn normalize_for_compare(path: &Path) -> PathBuf {
    if let Ok(c) = path.canonicalize() {
        return c;
    }
    if let (Some(parent), Some(name)) = (path.parent(), path.file_name()) {
        if let Ok(cp) = parent.canonicalize() {
            return cp.join(name);
        }
    }
    path.to_path_buf()
}

fn same_dir(a: &Path, b: &Path) -> bool {
    normalize_for_compare(a) == normalize_for_compare(b)
}

/// Đảm bảo mục `muop-agent` có mặt và trỏ đúng `exe`/`port` trong `<profile.home_dir()>/.claude.json`.
/// Chỉ ghi JSON trong HOME riêng của profile, KHÔNG gọi `claude` CLI trên HOME khác và từ chối
/// nếu HOME sandbox trùng `profile.host_home()`.
pub fn ensure_claude_registration_in_home_with(
    profile: &SandboxProfile,
    exe: &str,
    port: u16,
) -> Result<HomeRegistration, String> {
    let home = profile.home_dir();
    if same_dir(&home, profile.host_home()) {
        return Err(
            "HOME của sandbox trùng HOME tài khoản chính, từ chối đăng ký MCP vào .claude.json"
                .to_string(),
        );
    }
    ensure_claude_entry_in_home(&home, exe, port)
}

/// Đảm bảo mục `muop-agent` trong `<profile.home_dir()>/.claude.json` trỏ đúng binary đang chạy
/// và cổng server hiện tại (`scanner::listen_port()`). Không gọi `claude` CLI.
pub fn ensure_claude_registration_in_home(
    profile: &SandboxProfile,
) -> Result<HomeRegistration, String> {
    let exe = std::env::current_exe()
        .and_then(|p| p.canonicalize())
        .map_err(|e| format!("Không xác định được đường dẫn binary: {e}"))?;
    ensure_claude_registration_in_home_with(
        profile,
        &exe.to_string_lossy(),
        crate::scanner::listen_port(),
    )
}

fn ensure_codex_registration_in_home(
    profile: &SandboxProfile,
    exe: &str,
    port: u16,
) -> Result<HomeRegistration, String> {
    let home = profile.home_dir();
    if same_dir(&home, profile.host_home()) {
        return Err("HOME của sandbox trùng HOME tài khoản chính, từ chối đăng ký MCP".into());
    }
    for dir in [profile.root_dir(), &home] {
        let meta = std::fs::symlink_metadata(dir)
            .map_err(|e| format!("Không đọc được {}: {e}", dir.display()))?;
        if !meta.is_dir() {
            return Err(format!("{} không phải thư mục sandbox thật", dir.display()));
        }
    }
    ensure_codex_entry(&crate::cli_sandbox::codex_config_path(profile), exe, port)
}

fn register_profiles(kind: CliKind, profiles: &[SandboxProfile], exe: &str, port: u16) -> String {
    let provider = sandbox_provider_name(kind);
    if profiles.is_empty() {
        return format!("Không có tài khoản sandbox {provider} để đăng ký MCP");
    }
    let mut added = 0usize;
    let mut updated = 0usize;
    let mut kept = 0usize;
    let mut skipped = 0usize;
    let mut errors = Vec::new();
    for profile in profiles {
        if !profile.home_dir().is_dir() {
            skipped += 1;
            continue;
        }
        let result = match kind {
            CliKind::Claude => ensure_claude_registration_in_home_with(profile, exe, port),
            CliKind::Codex => ensure_codex_registration_in_home(profile, exe, port),
        };
        match result {
            Ok(HomeRegistration::Added) => added += 1,
            Ok(HomeRegistration::Updated) => updated += 1,
            Ok(HomeRegistration::AlreadyPresent) => kept += 1,
            Err(e) => errors.push(format!("{}: {e}", profile.id())),
        }
    }
    let mut msg =
        format!("MCP sandbox {provider}: thêm {added}, cập nhật {updated}, giữ nguyên {kept}");
    if skipped > 0 {
        msg.push_str(&format!(", bỏ qua {skipped} (thiếu thư mục)"));
    }
    if !errors.is_empty() {
        msg.push_str(&format!(", lỗi: {}", errors.join("; ")));
    }
    msg
}

/// Đăng ký lại MCP `muop-agent` cho mọi tài khoản sandbox Claude khi server khởi động
/// (cập nhật khi đường dẫn binary hoặc cổng thay đổi). Chỉ ghi JSON trong từng HOME riêng.
pub fn register_claude_sandboxes() -> String {
    register_sandboxes(CliKind::Claude)
}

/// Đăng ký lại MCP `muop-agent` trực tiếp trong config.toml của từng sandbox Codex.
pub fn register_codex_sandboxes() -> String {
    register_sandboxes(CliKind::Codex)
}

fn sandbox_provider_name(kind: CliKind) -> &'static str {
    match kind {
        CliKind::Claude => "Claude",
        CliKind::Codex => "Codex",
    }
}

fn register_sandboxes(kind: CliKind) -> String {
    let provider = sandbox_provider_name(kind);
    let exe = match std::env::current_exe().and_then(|p| p.canonicalize()) {
        Ok(p) => p.to_string_lossy().into_owned(),
        Err(e) => return format!("Không xác định được đường dẫn binary: {e}"),
    };
    let rows = match crate::infra::store::list_cli_sandbox_accounts(kind.provider_key()) {
        Ok(r) => r,
        Err(e) => return format!("Bỏ qua đăng ký MCP cho sandbox {provider}: {e}"),
    };
    let mut profiles = Vec::with_capacity(rows.len());
    let mut profile_errors = Vec::new();
    for row in rows {
        match crate::cli_sandbox::profile_for(kind, &row.id) {
            Ok(p) => profiles.push(p),
            Err(e) => profile_errors.push(format!("{}: {e}", row.id)),
        }
    }
    let mut msg = register_profiles(kind, &profiles, &exe, crate::scanner::listen_port());
    if !profile_errors.is_empty() {
        msg.push_str(&format!(", lỗi profile: {}", profile_errors.join("; ")));
    }
    msg
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cli_sandbox::profile_with_base_dir;
    use crate::mcp::claude_config_in_home;

    fn temp_dir(tag: &str) -> PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!(
            "muop-mcp-install-{tag}-{}-{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn ensure_claude_registration_in_home_writes_only_sandbox_json_and_updates_exe() {
        let root = temp_dir("sandbox");
        let app_data = root.join("app-data");
        let main_home = root.join("main-home");
        std::fs::create_dir_all(&main_home).unwrap();
        let main_cfg = claude_config_in_home(&main_home);
        std::fs::write(&main_cfg, r#"{"oauthAccount":"MAIN-ONLY"}"#).unwrap();

        let profile = profile_with_base_dir(
            CliKind::Claude,
            "sb-0123456789ab",
            &app_data,
            main_home.clone(),
        )
        .unwrap();
        std::fs::create_dir_all(profile.home_dir()).unwrap();

        let r1 =
            ensure_claude_registration_in_home_with(&profile, "/srv/v1/muop-agent-server", 8787)
                .unwrap();
        assert_eq!(r1, HomeRegistration::Added);

        let r2 =
            ensure_claude_registration_in_home_with(&profile, "/srv/v1/muop-agent-server", 8787)
                .unwrap();
        assert_eq!(r2, HomeRegistration::AlreadyPresent);

        // Đổi đường dẫn binary: tự cập nhật mà không gọi CLI và không đụng main_home
        let r3 =
            ensure_claude_registration_in_home_with(&profile, "/srv/v2/muop-agent-server", 9911)
                .unwrap();
        assert_eq!(r3, HomeRegistration::Updated);

        let v: serde_json::Value = serde_json::from_str(
            &std::fs::read_to_string(claude_config_in_home(&profile.home_dir())).unwrap(),
        )
        .unwrap();
        assert_eq!(
            v["mcpServers"][SERVER_NAME]["command"],
            "/srv/v2/muop-agent-server"
        );
        assert_eq!(
            v["mcpServers"][SERVER_NAME]["args"],
            serde_json::json!(["mcp"])
        );
        assert_eq!(v["mcpServers"][SERVER_NAME]["env"]["PORT"], "9911");
        assert!(v.get("oauthAccount").is_none());

        assert_eq!(
            std::fs::read_to_string(&main_cfg).unwrap(),
            r#"{"oauthAccount":"MAIN-ONLY"}"#
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn ensure_claude_registration_in_home_rejects_main_home() {
        let root = temp_dir("same-home");
        let app_data = root.join("app-data");
        let fake_id = "sb-111111111111";
        let sandbox_home = app_data.join("claude-sandboxes").join(fake_id).join("home");
        std::fs::create_dir_all(&sandbox_home).unwrap();
        let profile =
            profile_with_base_dir(CliKind::Claude, fake_id, &app_data, sandbox_home.clone())
                .unwrap();
        assert!(ensure_claude_registration_in_home_with(&profile, "/exe", 8787).is_err());
        assert!(!claude_config_in_home(&sandbox_home).exists());
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn register_claude_profiles_updates_all_existing_and_skips_missing() {
        let root = temp_dir("multi");
        let app_data = root.join("app-data");
        let main_home = root.join("main-home");
        std::fs::create_dir_all(&main_home).unwrap();

        let p1 = profile_with_base_dir(
            CliKind::Claude,
            "sb-aaaaaaaaaaaa",
            &app_data,
            main_home.clone(),
        )
        .unwrap();
        let p2 = profile_with_base_dir(
            CliKind::Claude,
            "sb-bbbbbbbbbbbb",
            &app_data,
            main_home.clone(),
        )
        .unwrap();
        let p_missing =
            profile_with_base_dir(CliKind::Claude, "sb-cccccccccccc", &app_data, main_home)
                .unwrap();
        std::fs::create_dir_all(p1.home_dir()).unwrap();
        std::fs::create_dir_all(p2.home_dir()).unwrap();
        std::fs::write(
            claude_config_in_home(&p2.home_dir()),
            r#"{"mcpServers":{"muop-agent":{"type":"stdio","command":"/old","args":["mcp"],"env":{"PORT":"8787"}}}}"#,
        )
        .unwrap();

        let msg = register_profiles(
            CliKind::Claude,
            &[p1.clone(), p2.clone(), p_missing],
            "/new/exe",
            9001,
        );
        assert!(msg.contains("thêm 1"), "{msg}");
        assert!(msg.contains("cập nhật 1"), "{msg}");
        assert!(msg.contains("bỏ qua 1"), "{msg}");
        for p in [&p1, &p2] {
            let v: serde_json::Value = serde_json::from_str(
                &std::fs::read_to_string(claude_config_in_home(&p.home_dir())).unwrap(),
            )
            .unwrap();
            assert_eq!(v["mcpServers"][SERVER_NAME]["command"], "/new/exe");
            assert_eq!(v["mcpServers"][SERVER_NAME]["env"]["PORT"], "9001");
        }
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn parses_command_and_args() {
        let text = "muop-agent:\n  Scope: User config\n  Type: stdio\n  Command: /opt/muop/muop-agent-server\n  Args: mcp\n";
        let (cmd, args) = parse_mcp_get(text).unwrap();
        assert_eq!(cmd, "/opt/muop/muop-agent-server");
        assert_eq!(args, vec!["mcp"]);
    }

    #[test]
    fn codex_registration_creates_config_and_updates_each_managed_field() {
        let root = temp_dir("codex-create");
        let host_home = root.join("main");
        let host_codex = host_home.join(".codex");
        std::fs::create_dir_all(&host_codex).unwrap();
        let host_config = host_codex.join("config.toml");
        let host_text = "token = \"CHỈ TÀI KHOẢN CHÍNH\"\n";
        std::fs::write(&host_config, host_text).unwrap();
        let profile =
            profile_with_base_dir(CliKind::Codex, "sb-0123456789ab", &root, host_home).unwrap();
        std::fs::create_dir_all(profile.home_dir()).unwrap();
        let path = crate::cli_sandbox::codex_config_path(&profile);

        assert_eq!(
            ensure_codex_registration_in_home(&profile, "/srv/old", 8787).unwrap(),
            HomeRegistration::Added
        );
        let created = "[mcp_servers.muop-agent]\ncommand = \"/srv/old\"\nargs = [\"mcp\"]\n\n[mcp_servers.muop-agent.env]\nPORT = \"8787\"\n";
        assert_eq!(std::fs::read_to_string(&path).unwrap(), created);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }

        let mut expected = created.to_string();
        for (exe, port, old, new) in [
            ("/srv/new", 8787, "/srv/old", "/srv/new"),
            ("/srv/new", 9911, "8787", "9911"),
            ("/srv/new", 9911, "legacy-arg", "mcp"),
        ] {
            if old == "legacy-arg" {
                expected = expected.replace("args = [\"mcp\"]", "args = [\"legacy-arg\"]");
                std::fs::write(&path, &expected).unwrap();
            }
            assert_eq!(
                ensure_codex_registration_in_home(&profile, exe, port).unwrap(),
                HomeRegistration::Updated
            );
            expected = expected.replace(old, new);
            assert_eq!(std::fs::read_to_string(&path).unwrap(), expected);
        }
        assert_eq!(
            ensure_codex_registration_in_home(&profile, "/srv/new", 9911).unwrap(),
            HomeRegistration::AlreadyPresent
        );
        assert_eq!(std::fs::read_to_string(&host_config).unwrap(), host_text);
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn codex_registration_preserves_manual_config() {
        let root = temp_dir("codex-preserve");
        let profile =
            profile_with_base_dir(CliKind::Codex, "sb-0123456789ab", &root, root.join("main"))
                .unwrap();
        let path = crate::cli_sandbox::codex_config_path(&profile);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let original = r#"# Cấu hình riêng
model = "custom"
notes = '''
[mcp_servers.muop-agent]
command = "ví dụ"
'''

[mcp_servers.'muop-agent']
command = '/old' # Giữ chú thích này
args = [
    "legacy",
]
enabled = false
env = { OTHER = "giá trị riêng", PORT = '8787' }

[mcp_servers.other]
command = "/other"
args = ["keep"]

[mcp_servers.other.env]
PORT = "8787"
"#;
        std::fs::write(&path, original).unwrap();

        let msg = register_profiles(CliKind::Codex, &[profile], "/new", 9911);
        assert_eq!(msg, "MCP sandbox Codex: thêm 0, cập nhật 1, giữ nguyên 0");
        assert_eq!(
            std::fs::read_to_string(&path).unwrap(),
            original
                .replace("'/old'", "\"/new\"")
                .replace("args = [\n    \"legacy\",\n]", "args = [\"mcp\"]")
                .replace("'8787'", "\"9911\"")
        );
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn codex_registration_fills_missing_keys_in_dotted_and_inline_tables() {
        for (original, expected) in [
            (
                "mcp_servers.muop-agent.command = '/old'\nmcp_servers.muop-agent.env.OTHER = 'kept'\n",
                "mcp_servers.muop-agent.args = [\"mcp\"]\nmcp_servers.muop-agent.env.PORT = \"9911\"\nmcp_servers.muop-agent.command = \"/new\"\nmcp_servers.muop-agent.env.OTHER = 'kept'\n",
            ),
            (
                "mcp_servers = { muop-agent = {command = '/old', enabled = true}, other = {} }\n",
                "mcp_servers = { muop-agent = {command = \"/new\", enabled = true, args = [\"mcp\"], env.PORT = \"9911\"}, other = {} }\n",
            ),
            (
                "[mcp_servers.muop-agent]",
                "[mcp_servers.muop-agent]\ncommand = \"/new\"\nargs = [\"mcp\"]\n\n[mcp_servers.muop-agent.env]\nPORT = \"9911\"\n",
            ),
        ] {
            let (actual, result) = super::super::update_codex_mcp(original, "/new", 9911).unwrap();
            assert_eq!(result, HomeRegistration::Updated);
            assert_eq!(actual, expected);
            assert_eq!(
                super::super::update_codex_mcp(&actual, "/new", 9911).unwrap().1,
                HomeRegistration::AlreadyPresent
            );
        }
    }

    #[test]
    fn codex_registration_rejects_main_home() {
        let root = temp_dir("codex-main-home");
        let id = "sb-111111111111";
        let home = root.join("codex-sandboxes").join(id).join("home");
        std::fs::create_dir_all(&home).unwrap();
        let profile = profile_with_base_dir(CliKind::Codex, id, &root, home).unwrap();
        let error = ensure_codex_registration_in_home(&profile, "/exe", 8787).unwrap_err();
        assert!(error.contains("HOME của sandbox trùng HOME tài khoản chính"));
        assert!(!crate::cli_sandbox::codex_home_dir(&profile).exists());
        std::fs::remove_dir_all(root).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn codex_registration_rejects_symlinks_to_main_config() {
        use std::os::unix::fs::symlink;

        let root = temp_dir("codex-symlink");
        let main_home = root.join("main");
        let main_codex = main_home.join(".codex");
        std::fs::create_dir_all(&main_codex).unwrap();
        let main_config = main_codex.join("config.toml");
        std::fs::write(&main_config, "model = \"main\"\n").unwrap();
        let profile =
            profile_with_base_dir(CliKind::Codex, "sb-111111111111", &root, main_home).unwrap();
        std::fs::create_dir_all(profile.home_dir()).unwrap();
        let codex_home = crate::cli_sandbox::codex_home_dir(&profile);
        symlink(&main_codex, &codex_home).unwrap();
        assert!(ensure_codex_registration_in_home(&profile, "/exe", 8787).is_err());
        std::fs::remove_file(&codex_home).unwrap();
        std::fs::create_dir(&codex_home).unwrap();
        symlink(&main_config, codex_home.join("config.toml")).unwrap();
        assert!(ensure_codex_registration_in_home(&profile, "/exe", 8787).is_err());
        assert_eq!(
            std::fs::read_to_string(&main_config).unwrap(),
            "model = \"main\"\n"
        );
        std::fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn agy_list_matches_enabled_entry_for_same_binary() {
        let text = "NAME        TYPE   STATUS   COMMAND/URL\nmuop-agent  stdio  enabled  /a/b mcp\nother  stdio  enabled  /x mcp\n";
        assert!(agy_list_matches(text, "/a/b"));
        assert!(!agy_list_matches(text, "/a/c"));
        assert!(!agy_list_matches(
            "muop-agent  stdio  disabled  /a/b mcp",
            "/a/b"
        ));
        assert!(!agy_list_matches("No MCP servers configured.", "/a/b"));
    }

    #[test]
    fn matches_only_same_binary_and_mcp_arg() {
        let text = "  Command: /a/b\n  Args: mcp\n";
        assert!(matches_current(text, "/a/b"));
        assert!(!matches_current(text, "/a/c"));
        assert!(!matches_current("  Command: /a/b\n  Args: serve\n", "/a/b"));
        assert!(!matches_current("no such server", "/a/b"));
    }

    #[test]
    fn codex_list_matches_only_enabled_entry_for_same_binary() {
        let ok = r#"[{"name":"muop-agent","enabled":true,"transport":{"type":"stdio","command":"/x/muop","args":["mcp"]}}]"#;
        assert!(codex_list_matches(ok, "/x/muop"));
        assert!(!codex_list_matches(ok, "/y/muop"));
        let disabled = ok.replace("\"enabled\":true", "\"enabled\":false");
        assert!(!codex_list_matches(&disabled, "/x/muop"));
        let other_args = ok.replace("[\"mcp\"]", "[\"serve\"]");
        assert!(!codex_list_matches(&other_args, "/x/muop"));
        assert!(!codex_list_matches("No MCP servers configured", "/x/muop"));
    }

    #[test]
    fn opencode_registration_creates_mcp_servers_entry_and_is_idempotent() {
        let root = temp_dir("opencode-create");
        let path = root.join("opencode.json");

        let r1 = ensure_opencode_entry(&path, "/srv/v1/muop-agent-server", 8787).unwrap();
        assert_eq!(r1, HomeRegistration::Added);
        assert!(!path.with_extension("json.bak").exists());

        let v: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        assert!(v.get("mcp").and_then(|m| m.get("muop-agent")).is_none());
        assert_eq!(v["mcp"]["servers"][SERVER_NAME]["type"], "local");
        assert_eq!(
            v["mcp"]["servers"][SERVER_NAME]["command"],
            serde_json::json!(["/srv/v1/muop-agent-server", "mcp"])
        );
        assert_eq!(
            v["mcp"]["servers"][SERVER_NAME]["environment"]["PORT"],
            "8787"
        );

        // Gọi lại với cùng binary và cổng: không ghi lại đĩa và không tạo .bak
        let r2 = ensure_opencode_entry(&path, "/srv/v1/muop-agent-server", 8787).unwrap();
        assert_eq!(r2, HomeRegistration::AlreadyPresent);
        assert!(!path.with_extension("json.bak").exists());

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn opencode_registration_preserves_unknown_keys_other_servers_secrets_and_backs_up() {
        let root = temp_dir("opencode-preserve");
        let path = root.join("opencode.json");
        let original = r#"{"$schema":"https://opencode.ai/config.json","customFlag":true,"provider":{"muse":{"options":{"baseURL":"https://example.test","apiKey":"real-secret-9999"}}},"mcp":{"servers":{"other":{"type":"local","command":["/bin/other"]},"muop-agent":{"type":"local","command":["/old/bin","mcp"],"environment":{"CUSTOM":"keep","PORT":"8787"},"timeout":{"startup":5000}}}}}"#;
        std::fs::write(&path, original).unwrap();

        let r = ensure_opencode_entry(&path, "/new/bin", 9911).unwrap();
        assert_eq!(r, HomeRegistration::Updated);

        let backup = path.with_extension("json.bak");
        assert_eq!(std::fs::read_to_string(&backup).unwrap(), original);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            for f in [&path, &backup] {
                assert_eq!(
                    std::fs::metadata(f).unwrap().permissions().mode() & 0o777,
                    0o600
                );
            }
        }

        let saved_text = std::fs::read_to_string(&path).unwrap();
        assert!(saved_text.contains("real-secret-9999"));
        let v: serde_json::Value = serde_json::from_str(&saved_text).unwrap();
        assert_eq!(v["customFlag"], true);
        assert_eq!(
            v["provider"]["muse"]["options"]["apiKey"],
            "real-secret-9999"
        );
        assert_eq!(
            v["mcp"]["servers"]["other"]["command"],
            serde_json::json!(["/bin/other"])
        );
        assert_eq!(
            v["mcp"]["servers"][SERVER_NAME]["command"],
            serde_json::json!(["/new/bin", "mcp"])
        );
        assert_eq!(
            v["mcp"]["servers"][SERVER_NAME]["environment"]["PORT"],
            "9911"
        );
        assert_eq!(
            v["mcp"]["servers"][SERVER_NAME]["environment"]["CUSTOM"],
            "keep"
        );
        assert_eq!(v["mcp"]["servers"][SERVER_NAME]["timeout"]["startup"], 5000);

        let r2 = ensure_opencode_entry(&path, "/new/bin", 9911).unwrap();
        assert_eq!(r2, HomeRegistration::AlreadyPresent);
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn opencode_registration_refuses_broken_json_or_invalid_mcp_shape() {
        let root = temp_dir("opencode-broken");
        let broken = root.join("broken.json");
        std::fs::write(&broken, "{invalid").unwrap();
        assert!(ensure_opencode_entry(&broken, "/exe", 8787).is_err());
        assert_eq!(std::fs::read_to_string(&broken).unwrap(), "{invalid");

        let bad_shape = root.join("bad-shape.json");
        std::fs::write(&bad_shape, r#"{"mcp":"not-an-object"}"#).unwrap();
        assert!(ensure_opencode_entry(&bad_shape, "/exe", 8787).is_err());
        assert_eq!(
            std::fs::read_to_string(&bad_shape).unwrap(),
            r#"{"mcp":"not-an-object"}"#
        );

        let bad_servers = root.join("bad-servers.json");
        std::fs::write(&bad_servers, r#"{"mcp":{"servers":[]}}"#).unwrap();
        assert!(ensure_opencode_entry(&bad_servers, "/exe", 8787).is_err());
        assert_eq!(
            std::fs::read_to_string(&bad_servers).unwrap(),
            r#"{"mcp":{"servers":[]}}"#
        );

        let _ = std::fs::remove_dir_all(&root);
    }
}
