//! Đăng ký MCP server `muop-agent` vào Claude CLI (user scope) khi máy chủ khởi động.
//!
//! Mỗi lần khởi động: nếu Claude CLI đã có `muop-agent` trỏ đúng binary hiện tại với đối số `mcp` thì không
//! làm gì; chưa có hoặc trỏ tới binary khác (sau khi build/cài lại) thì gỡ rồi thêm lại.
//! agy: cấu hình MCP người dùng (`agy mcp add/list`, file `mcp_config.json`) được kiểm tra và đăng ký
//! theo cùng cách. Codex: `codex mcp add/list --json` (cấu hình `config.toml` dùng chung với extension).

use std::process::Command;

use super::SERVER_NAME;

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

/// Đảm bảo Codex có `muop-agent` trỏ tới binary đang chạy. Chưa khớp thì gỡ rồi thêm lại (như Claude).
pub fn ensure_codex_registration() -> String {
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_command_and_args() {
        let text = "muop-agent:\n  Scope: User config\n  Type: stdio\n  Command: /opt/muop/muop-agent-server\n  Args: mcp\n";
        let (cmd, args) = parse_mcp_get(text).unwrap();
        assert_eq!(cmd, "/opt/muop/muop-agent-server");
        assert_eq!(args, vec!["mcp"]);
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
}
