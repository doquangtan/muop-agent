//! Gieo cấu hình tối thiểu vào `HOME` của tài khoản sandbox Codex (`<profile_home>/.codex`).
//!
//! Việc gieo gồm:
//! - `<profile_home>/.codex/` (mode `0700`) và `<profile_home>/.codex/config.toml` (mode `0600`):
//!   - Đặt `cli_auth_credentials_store = "file"` ở đầu file nếu chưa có (không dùng keyring/D-Bus).
//!   - Đăng ký `[mcp_servers.muop-agent]` (`command = "<exe>"`, `args = ["mcp"]`) kèm
//!     `[mcp_servers.muop-agent.env]` (`PORT = "<port>"`) trực tiếp vào TOML (không gọi `codex mcp add`).
//! - Kế thừa MỘT LẦN tùy chọn (`InheritFromMain::config_toml`, mặc định tắt) từ `<main_home>/.codex/config.toml`:
//!   - Lọc bỏ mọi khóa/bảng nhạy cảm (`token`, `secret`, `api_key`, `auth`, `credential`, `oauth`, ...),
//!     bỏ trọn máy chủ MCP có khóa nhạy cảm, bỏ `mcp_servers.muop-agent` của Main và các khóa
//!     quyền/sandbox do chính sách theo lượt quản lý (tránh sandbox lồng, S2 §4).
//! - Tuyệt đối KHÔNG sao chép `auth.json` hay bất kỳ token/credential nào của tài khoản chính.
//! - Idempotent: file đã có trong profile (kể cả chỉnh sửa tay) không bị ghi đè; từ chối nếu HOME
//!   sandbox trùng HOME tài khoản chính.

use std::collections::HashSet;
use std::io::Write;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

pub use crate::agy_sandbox::seed::SeedReport;
use crate::agy_sandbox::SandboxProfile;
use crate::mcp;

/// Các mục cấu hình có thể sao chép MỘT LẦN từ `~/.codex` của tài khoản chính vào profile sandbox Codex.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct InheritFromMain {
    /// Kế thừa các khóa và MCP an toàn từ `~/.codex/config.toml` (đã lọc bí mật và chính sách quyền).
    /// Mặc định tắt để profile mới luôn tối giản.
    pub config_toml: bool,
}

const CODEX_CONFIG_REL: &str = ".codex/config.toml";
const CREDENTIALS_STORE_KEY: &str = "cli_auth_credentials_store";

/// Từ khóa (chữ thường) đánh dấu khóa nhạy cảm; khớp một phần tên khóa hoặc tên bảng TOML.
const SECRET_KEY_MARKERS: &[&str] = &[
    "token",
    "secret",
    "password",
    "passwd",
    "apikey",
    "api_key",
    "api-key",
    "credential",
    "authorization",
    "auth",
    "cookie",
    "oauth",
    "bearer",
    "private_key",
    "access_key",
];

fn is_secret_key(key: &str) -> bool {
    let k = key.to_ascii_lowercase();
    SECRET_KEY_MARKERS.iter().any(|m| k.contains(m))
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

fn ensure_dir_0700(dir: &Path) -> Result<(), String> {
    std::fs::create_dir_all(dir)
        .map_err(|e| format!("Không tạo được thư mục {}: {e}", dir.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))
            .map_err(|e| format!("Không đặt được quyền 0700 cho {}: {e}", dir.display()))?;
    }
    Ok(())
}

/// Ghi chuỗi nguyên tử với quyền `0600` (tạo file tạm cùng thư mục rồi `rename`).
fn write_text_atomic_0600(path: &Path, content: &str) -> Result<(), String> {
    let parent = path
        .parent()
        .ok_or_else(|| format!("Đường dẫn không hợp lệ: {}", path.display()))?;
    std::fs::create_dir_all(parent)
        .map_err(|e| format!("Không tạo được thư mục {}: {e}", parent.display()))?;
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "config.toml".to_string());
    let tmp = parent.join(format!(
        ".{name}.tmp-{}-{}",
        std::process::id(),
        uuid::Uuid::new_v4().simple()
    ));

    let write_res = (|| -> Result<(), String> {
        let mut opts = std::fs::OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut file = opts
            .open(&tmp)
            .map_err(|e| format!("Không tạo được file tạm {}: {e}", tmp.display()))?;
        file.write_all(content.as_bytes())
            .and_then(|_| file.sync_all())
            .map_err(|e| format!("Không ghi được {}: {e}", tmp.display()))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&tmp, std::fs::Permissions::from_mode(0o600))
                .map_err(|e| format!("Không đặt được quyền 0600 cho {}: {e}", tmp.display()))?;
        }
        std::fs::rename(&tmp, path)
            .map_err(|e| format!("Không thay thế được {}: {e}", path.display()))?;
        Ok(())
    })();

    if write_res.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    write_res
}

/// Thoát ký tự đặc biệt cho chuỗi cơ bản TOML (`"..."`).
fn toml_basic_string(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04X}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

/// Khối TOML đăng ký MCP `muop-agent` trỏ `<exe> mcp` kèm `PORT = "<port>"`.
fn render_muop_mcp_block(exe: &str, port: u16) -> String {
    format!(
        "[mcp_servers.{name}]\ncommand = {cmd}\nargs = [\"mcp\"]\n\n[mcp_servers.{name}.env]\nPORT = {port_val}\n",
        name = mcp::SERVER_NAME,
        cmd = toml_basic_string(exe),
        port_val = toml_basic_string(&port.to_string()),
    )
}

/// Bỏ chú thích `# ...` nằm ngoài chuỗi `"..."` / `'...'`.
fn strip_toml_comment(line: &str) -> &str {
    let bytes = line.as_bytes();
    let mut i = 0;
    let mut in_basic = false;
    let mut in_literal = false;
    while i < bytes.len() {
        let b = bytes[i];
        if in_basic {
            if b == b'\\' {
                i += 2;
                continue;
            }
            if b == b'"' {
                in_basic = false;
            }
        } else if in_literal {
            if b == b'\'' {
                in_literal = false;
            }
        } else {
            match b {
                b'"' => in_basic = true,
                b'\'' => in_literal = true,
                b'#' => return &line[..i],
                _ => {}
            }
        }
        i += 1;
    }
    line
}

/// Tách đường dẫn khóa dạng `a."b-c".d` thành các đoạn đã bỏ dấu ngoặc.
fn parse_key_path(raw: &str) -> Vec<String> {
    let mut segments = Vec::new();
    let mut chars = raw.trim().chars().peekable();
    while let Some(&ch) = chars.peek() {
        if ch.is_whitespace() || ch == '.' {
            chars.next();
            continue;
        }
        if ch == '"' {
            chars.next();
            let mut seg = String::new();
            while let Some(c) = chars.next() {
                if c == '\\' {
                    if let Some(esc) = chars.next() {
                        seg.push(esc);
                    }
                } else if c == '"' {
                    break;
                } else {
                    seg.push(c);
                }
            }
            segments.push(seg);
        } else if ch == '\'' {
            chars.next();
            let mut seg = String::new();
            for c in chars.by_ref() {
                if c == '\'' {
                    break;
                }
                seg.push(c);
            }
            segments.push(seg);
        } else {
            let mut seg = String::new();
            while let Some(&c) = chars.peek() {
                if c == '.' || c.is_whitespace() {
                    break;
                }
                seg.push(c);
                chars.next();
            }
            if !seg.is_empty() {
                segments.push(seg);
            }
        }
    }
    segments
}

/// Nếu dòng là tiêu đề bảng `[a.b]` hoặc `[[a.b]]`, trả về các đoạn khóa của tiêu đề.
fn parse_table_header(line: &str) -> Option<Vec<String>> {
    let code = strip_toml_comment(line).trim();
    let inner = if let Some(rest) = code.strip_prefix("[[").and_then(|s| s.strip_suffix("]]")) {
        rest
    } else if let Some(rest) = code.strip_prefix('[').and_then(|s| s.strip_suffix(']')) {
        rest
    } else {
        return None;
    };
    let segs = parse_key_path(inner);
    (!segs.is_empty()).then_some(segs)
}

/// Tách dòng `key = value` (dấu `=` đầu tiên nằm ngoài chuỗi) thành `(các đoạn khóa, phần giá trị)`.
fn split_key_value(line: &str) -> Option<(Vec<String>, &str)> {
    let bytes = line.as_bytes();
    let mut i = 0;
    let mut in_basic = false;
    let mut in_literal = false;
    while i < bytes.len() {
        let b = bytes[i];
        if in_basic {
            if b == b'\\' {
                i += 2;
                continue;
            }
            if b == b'"' {
                in_basic = false;
            }
        } else if in_literal {
            if b == b'\'' {
                in_literal = false;
            }
        } else {
            match b {
                b'"' => in_basic = true,
                b'\'' => in_literal = true,
                b'#' => return None,
                b'=' => {
                    let key_part = line[..i].trim();
                    let val_part = &line[i + 1..];
                    let segs = parse_key_path(key_part);
                    return (!segs.is_empty()).then_some((segs, val_part));
                }
                _ => {}
            }
        }
        i += 1;
    }
    None
}

/// Trạng thái phân tích giá trị nhiều dòng (chuỗi ba nháy `"""`/`'''` hoặc ngoặc `[`/`{` chưa đóng).
#[derive(Default)]
struct MultilineState {
    in_triple_basic: bool,
    in_triple_literal: bool,
    bracket_depth: i32,
}

impl MultilineState {
    fn is_open(&self) -> bool {
        self.in_triple_basic || self.in_triple_literal || self.bracket_depth > 0
    }

    fn feed(&mut self, fragment: &str) {
        let bytes = fragment.as_bytes();
        let mut i = 0;
        let mut in_basic = false;
        let mut in_literal = false;
        while i < bytes.len() {
            if self.in_triple_basic {
                if bytes[i] == b'\\' {
                    i += 2;
                    continue;
                }
                if bytes[i..].starts_with(b"\"\"\"") {
                    self.in_triple_basic = false;
                    i += 3;
                    continue;
                }
                i += 1;
                continue;
            }
            if self.in_triple_literal {
                if bytes[i..].starts_with(b"'''") {
                    self.in_triple_literal = false;
                    i += 3;
                    continue;
                }
                i += 1;
                continue;
            }
            if in_basic {
                if bytes[i] == b'\\' {
                    i += 2;
                    continue;
                }
                if bytes[i] == b'"' {
                    in_basic = false;
                }
                i += 1;
                continue;
            }
            if in_literal {
                if bytes[i] == b'\'' {
                    in_literal = false;
                }
                i += 1;
                continue;
            }
            if bytes[i..].starts_with(b"\"\"\"") {
                self.in_triple_basic = true;
                i += 3;
                continue;
            }
            if bytes[i..].starts_with(b"'''") {
                self.in_triple_literal = true;
                i += 3;
                continue;
            }
            match bytes[i] {
                b'"' => in_basic = true,
                b'\'' => in_literal = true,
                b'#' => break,
                b'[' | b'{' => self.bracket_depth += 1,
                b']' | b'}' => {
                    if self.bracket_depth > 0 {
                        self.bracket_depth -= 1;
                    }
                }
                _ => {}
            }
            i += 1;
        }
    }
}

/// Kiểm tra xem một giá trị inline table (`{ ... }`) có chứa khóa bí mật hay không.
fn value_contains_secret_key(value: &str) -> bool {
    value_contains_key(value, is_secret_key)
}

fn value_contains_key(value: &str, matches_key: fn(&str) -> bool) -> bool {
    let bytes = value.as_bytes();
    let mut i = 0;
    let mut brace_depth = 0usize;
    let mut in_basic = false;
    let mut in_literal = false;
    let mut segment_start = 0usize;

    while i < bytes.len() {
        let b = bytes[i];
        if in_basic {
            if b == b'\\' {
                i += 2;
                continue;
            }
            if b == b'"' {
                in_basic = false;
            }
            i += 1;
            continue;
        }
        if in_literal {
            if b == b'\'' {
                in_literal = false;
            }
            i += 1;
            continue;
        }
        match b {
            b'"' => in_basic = true,
            b'\'' => in_literal = true,
            b'#' => {
                // Bỏ phần comment tới hết dòng
                while i < bytes.len() && bytes[i] != b'\n' {
                    i += 1;
                }
                segment_start = i + 1;
            }
            b'{' => {
                brace_depth += 1;
                segment_start = i + 1;
            }
            b'}' => {
                brace_depth = brace_depth.saturating_sub(1);
                segment_start = i + 1;
            }
            b',' | b'\n' if brace_depth > 0 => {
                segment_start = i + 1;
            }
            b'=' if brace_depth > 0 => {
                let raw_key = &value[segment_start..i];
                let segs = parse_key_path(raw_key);
                if segs.iter().any(|s| matches_key(s)) {
                    return true;
                }
                segment_start = i + 1;
            }
            _ => {}
        }
        i += 1;
    }
    false
}

/// Một entry trong một section TOML (`key = value`, có thể kéo dài nhiều dòng).
struct TomlEntry {
    key_path: Vec<String>,
    raw_lines: Vec<String>,
    value_text: String,
}

/// Một section TOML: root (`header = None`) hoặc bảng (`header = Some(segments)`).
struct TomlSection {
    header: Option<Vec<String>>,
    header_line: Option<String>,
    entries: Vec<TomlEntry>,
}

/// Tách nội dung TOML thành danh sách section và entry (bỏ dòng trống/chú thích thừa ngoài entry).
fn parse_toml_sections(text: &str) -> Vec<TomlSection> {
    let mut sections = vec![TomlSection {
        header: None,
        header_line: None,
        entries: Vec::new(),
    }];
    let mut multi = MultilineState::default();

    for raw_line in text.lines() {
        let line = raw_line.trim_end_matches('\r');
        if multi.is_open() {
            if let Some(last) = sections.last_mut().and_then(|s| s.entries.last_mut()) {
                last.raw_lines.push(line.to_string());
                last.value_text.push('\n');
                last.value_text.push_str(line);
            }
            multi.feed(line);
            continue;
        }
        let trimmed = strip_toml_comment(line).trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Some(header) = parse_table_header(line) {
            sections.push(TomlSection {
                header: Some(header),
                header_line: Some(line.trim().to_string()),
                entries: Vec::new(),
            });
            continue;
        }
        if let Some((key_path, val)) = split_key_value(line) {
            multi = MultilineState::default();
            multi.feed(val);
            if let Some(sec) = sections.last_mut() {
                sec.entries.push(TomlEntry {
                    key_path,
                    raw_lines: vec![line.to_string()],
                    value_text: val.to_string(),
                });
            }
        }
    }
    sections
}

/// Tên MCP server nếu section/key thuộc `mcp_servers.<name>[.*]`.
fn mcp_server_name_of_path(path: &[String]) -> Option<&str> {
    if path.first().map(String::as_str) == Some("mcp_servers") {
        path.get(1).map(String::as_str)
    } else {
        None
    }
}

/// Kiểm tra file `config.toml` đã có khóa `cli_auth_credentials_store` ở bảng gốc chưa.
fn has_root_credentials_store(text: &str) -> bool {
    let sections = parse_toml_sections(text);
    sections.first().is_some_and(|root| {
        root.entries
            .iter()
            .any(|e| e.key_path.len() == 1 && e.key_path[0] == CREDENTIALS_STORE_KEY)
    })
}

/// Kiểm tra file `config.toml` đã đăng ký MCP `muop-agent` chưa (bảng hoặc khóa chấm).
fn has_muop_mcp_entry(text: &str) -> bool {
    let sections = parse_toml_sections(text);
    for sec in &sections {
        if let Some(ref header) = sec.header {
            if mcp_server_name_of_path(header) == Some(mcp::SERVER_NAME) {
                return true;
            }
            if header.len() == 1 && header[0] == "mcp_servers" {
                if sec
                    .entries
                    .iter()
                    .any(|e| e.key_path.first().map(String::as_str) == Some(mcp::SERVER_NAME))
                {
                    return true;
                }
            }
        } else if sec
            .entries
            .iter()
            .any(|e| mcp_server_name_of_path(&e.key_path) == Some(mcp::SERVER_NAME))
        {
            return true;
        }
    }
    false
}

fn is_sandbox_policy_key(key: &str) -> bool {
    matches!(
        key,
        "sandbox_mode" | "sandbox_workspace_write" | "approval_policy" | "approvals_reviewer"
    )
}

fn sandbox_policy_path(path: &[String]) -> &[String] {
    match path {
        [profiles, _, rest @ ..] if profiles == "profiles" => rest,
        _ => path,
    }
}

/// Lọc `config.toml` của tài khoản chính để kế thừa MỘT LẦN vào sandbox:
/// - Loại mọi khóa/bảng nhạy cảm (`is_secret_key`), kể cả bên trong inline table.
/// - Loại trọn mọi MCP server có chứa khóa nhạy cảm (cả bảng chính lẫn bảng con `.env`/`.headers`).
/// - Loại `mcp_servers.muop-agent` (sẽ được tạo mới theo `exe`/`port` hiện tại).
/// - Loại `cli_auth_credentials_store` và các khóa quyền/sandbox ở root và các profile.
/// - Loại `profile` ở root vì profile được chọn có thể bị loại sau khi lọc.
fn sanitize_inherited_config(text: &str, notes: &mut Vec<String>) -> (Vec<String>, Vec<String>) {
    let mut sections = parse_toml_sections(text);
    sections.retain_mut(|section| {
        let header = section.header.as_deref().unwrap_or_default();
        if sandbox_policy_path(header)
            .first()
            .is_some_and(|key| is_sandbox_policy_key(key))
        {
            notes.push(format!(
                "Đã loại bỏ [{}] khi kế thừa config.toml",
                header.join(".")
            ));
            return false;
        }
        section.entries.retain(|entry| {
            let path = [header, entry.key_path.as_slice()].concat();
            let is_policy = sandbox_policy_path(&path)
                .first()
                .is_some_and(|key| is_sandbox_policy_key(key));
            let inline_profile = path.first().is_some_and(|key| key == "profiles")
                && path.len() <= 2
                && value_contains_key(&entry.value_text, is_sandbox_policy_key);
            if is_policy || inline_profile {
                notes.push(format!(
                    "Đã loại bỏ {} khi kế thừa config.toml",
                    path.join(".")
                ));
            }
            !is_policy && !inline_profile
        });
        true
    });

    // Bước 1: phát hiện mọi MCP server có chứa khóa nhạy cảm để bỏ trọn cả nhóm bảng của nó
    let mut leaky_mcps: HashSet<String> = HashSet::new();
    for sec in &sections {
        if let Some(ref header) = sec.header {
            if let Some(name) = mcp_server_name_of_path(header) {
                let header_has_secret = header.iter().skip(2).any(|s| is_secret_key(s));
                let entry_has_secret = sec.entries.iter().any(|e| {
                    e.key_path.iter().any(|s| is_secret_key(s))
                        || value_contains_secret_key(&e.value_text)
                });
                if header_has_secret || entry_has_secret {
                    leaky_mcps.insert(name.to_string());
                }
            } else if header.len() == 1 && header[0] == "mcp_servers" {
                for e in &sec.entries {
                    if let Some(name) = e.key_path.first() {
                        if e.key_path.iter().skip(1).any(|s| is_secret_key(s))
                            || value_contains_secret_key(&e.value_text)
                        {
                            leaky_mcps.insert(name.clone());
                        }
                    }
                }
            }
        } else {
            for e in &sec.entries {
                if let Some(name) = mcp_server_name_of_path(&e.key_path) {
                    if e.key_path.iter().skip(2).any(|s| is_secret_key(s))
                        || value_contains_secret_key(&e.value_text)
                    {
                        leaky_mcps.insert(name.to_string());
                    }
                }
            }
        }
    }
    let mut sorted_leaky: Vec<String> = leaky_mcps.iter().cloned().collect();
    sorted_leaky.sort();
    for name in &sorted_leaky {
        if name != mcp::SERVER_NAME {
            notes.push(format!(
                "Không sao chép MCP `{name}`: có khóa nhạy cảm, hãy cấu hình lại trong profile"
            ));
        }
    }

    // Bước 2: tách các dòng root an toàn và các bảng con an toàn
    let mut root_lines: Vec<String> = Vec::new();
    let mut table_blocks: Vec<String> = Vec::new();

    for sec in sections {
        match sec.header {
            None => {
                for entry in sec.entries {
                    if let Some(name) = mcp_server_name_of_path(&entry.key_path) {
                        if name == mcp::SERVER_NAME || leaky_mcps.contains(name) {
                            continue;
                        }
                    }
                    if entry.key_path.len() == 1
                        && matches!(
                            entry.key_path[0].as_str(),
                            CREDENTIALS_STORE_KEY | "profile"
                        )
                    {
                        continue;
                    }
                    if entry.key_path.iter().any(|s| is_secret_key(s))
                        || value_contains_secret_key(&entry.value_text)
                    {
                        notes.push(format!(
                            "Đã lọc khóa nhạy cảm `{}` khi kế thừa config.toml",
                            entry.key_path.join(".")
                        ));
                        continue;
                    }
                    root_lines.extend(entry.raw_lines);
                }
            }
            Some(header) => {
                if let Some(name) = mcp_server_name_of_path(&header) {
                    if name == mcp::SERVER_NAME || leaky_mcps.contains(name) {
                        continue;
                    }
                }
                if header.iter().any(|s| is_secret_key(s)) {
                    notes.push(format!(
                        "Đã lọc bảng nhạy cảm `[{}]` khi kế thừa config.toml",
                        header.join(".")
                    ));
                    continue;
                }
                let mut kept_entries: Vec<String> = Vec::new();
                for entry in sec.entries {
                    if header.len() == 1 && header[0] == "mcp_servers" {
                        if let Some(name) = entry.key_path.first() {
                            if name == mcp::SERVER_NAME || leaky_mcps.contains(name) {
                                continue;
                            }
                        }
                    }
                    if entry.key_path.iter().any(|s| is_secret_key(s))
                        || value_contains_secret_key(&entry.value_text)
                    {
                        notes.push(format!(
                            "Đã lọc khóa nhạy cảm `{}` trong `[{}]`",
                            entry.key_path.join("."),
                            header.join(".")
                        ));
                        continue;
                    }
                    kept_entries.extend(entry.raw_lines);
                }
                if !kept_entries.is_empty() {
                    if let Some(hdr) = sec.header_line {
                        let mut block = String::new();
                        block.push_str(&hdr);
                        block.push('\n');
                        for l in kept_entries {
                            block.push_str(&l);
                            block.push('\n');
                        }
                        table_blocks.push(block);
                    }
                }
            }
        }
    }

    (root_lines, table_blocks)
}

/// Đọc file thường (không theo symlink). Trả `Ok(None)` nếu không tồn tại.
fn read_regular_text(path: &Path) -> Result<Option<String>, String> {
    match std::fs::symlink_metadata(path) {
        Ok(meta) if !meta.file_type().is_file() => {
            return Err(format!("{} không phải file thường", path.display()));
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(format!("không đọc được {} ({e})", path.display())),
        Ok(_) => {}
    }
    std::fs::read_to_string(path)
        .map(Some)
        .map_err(|e| format!("không đọc được {} ({e})", path.display()))
}

/// Gieo cấu hình vào một HOME sandbox Codex cụ thể với cờ [`InheritFromMain`].
/// Hàm thuần (không đọc `HOME` thật, không đọc cổng) để test dùng thư mục tạm.
pub fn seed_profile_home_with_inherit(
    profile_home: &Path,
    main_home: &Path,
    inherit: &InheritFromMain,
    exe: &str,
    port: u16,
) -> Result<SeedReport, String> {
    if same_dir(profile_home, main_home) {
        return Err("HOME của sandbox trùng HOME tài khoản chính, từ chối gieo cấu hình".into());
    }
    let mut rep = SeedReport::default();
    let codex_dir = profile_home.join(".codex");
    ensure_dir_0700(&codex_dir)?;

    let cfg_path = codex_dir.join("config.toml");
    if let Some(existing) = read_regular_text(&cfg_path)? {
        // File đã có sẵn: KHÔNG kế thừa lại từ Main, chỉ bổ sung những phần tối thiểu còn thiếu
        // và tuyệt đối giữ nguyên mọi chỉnh sửa tay hiện có.
        let need_store = !has_root_credentials_store(&existing);
        let need_mcp = !has_muop_mcp_entry(&existing);
        if !need_store && !need_mcp {
            rep.kept.push(CODEX_CONFIG_REL.to_string());
            return Ok(rep);
        }
        let mut updated = String::new();
        if need_store {
            updated.push_str(&format!("{CREDENTIALS_STORE_KEY} = \"file\"\n"));
        }
        updated.push_str(&existing);
        if need_mcp {
            if !updated.is_empty() && !updated.ends_with('\n') {
                updated.push('\n');
            }
            if !updated.is_empty() && !updated.ends_with("\n\n") {
                updated.push('\n');
            }
            updated.push_str(&render_muop_mcp_block(exe, port));
        }
        write_text_atomic_0600(&cfg_path, &updated)?;
        rep.written.push(CODEX_CONFIG_REL.to_string());
        return Ok(rep);
    }

    // File chưa tồn tại: dựng mới (kế thừa một lần có lọc khóa bí mật nếu `inherit.config_toml`)
    let (inherited_root, inherited_tables) = if inherit.config_toml {
        let main_cfg = main_home.join(CODEX_CONFIG_REL);
        match read_regular_text(&main_cfg) {
            Ok(Some(text)) => sanitize_inherited_config(&text, &mut rep.notes),
            Ok(None) => (Vec::new(), Vec::new()),
            Err(e) => {
                rep.notes
                    .push(format!("Bỏ qua config.toml của tài khoản chính: {e}"));
                (Vec::new(), Vec::new())
            }
        }
    } else {
        (Vec::new(), Vec::new())
    };

    let mut content = String::new();
    content.push_str(&format!("{CREDENTIALS_STORE_KEY} = \"file\"\n"));
    for line in inherited_root {
        content.push_str(&line);
        content.push('\n');
    }
    for block in inherited_tables {
        content.push('\n');
        content.push_str(&block);
    }
    content.push('\n');
    content.push_str(&render_muop_mcp_block(exe, port));

    write_text_atomic_0600(&cfg_path, &content)?;
    rep.written.push(CODEX_CONFIG_REL.to_string());
    Ok(rep)
}

/// Gieo cấu hình tối thiểu vào `HOME` sandbox của tài khoản Codex với [`InheritFromMain::default`].
pub fn seed_profile_home(
    profile_home: &Path,
    main_home: &Path,
    exe: &str,
    port: u16,
) -> Result<SeedReport, String> {
    seed_profile_home_with_inherit(
        profile_home,
        main_home,
        &InheritFromMain::default(),
        exe,
        port,
    )
}

/// Gieo cấu hình cho một tài khoản sandbox Codex với binary hiện tại và cổng server đang lắng nghe.
/// Tạo thư mục sandbox trước (quyền `0700`), HOME tài khoản chính lấy từ `profile.host_home()`.
pub fn seed_sandbox(
    profile: &SandboxProfile,
    inherit: &InheritFromMain,
) -> Result<SeedReport, String> {
    profile.ensure_dirs()?;
    let exe: PathBuf = std::env::current_exe()
        .and_then(|p| p.canonicalize())
        .map_err(|e| format!("Không xác định được đường dẫn binary: {e}"))?;
    seed_profile_home_with_inherit(
        &profile.home_dir(),
        profile.host_home(),
        inherit,
        &exe.to_string_lossy(),
        crate::scanner::listen_port(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "muop-codex-seed-{tag}-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write(path: &Path, text: &str) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, text).unwrap();
    }

    fn main_fixture(main: &Path) {
        write(
            &main.join(CODEX_CONFIG_REL),
            r#"
model = "gpt-6.2-sol"
model_reasoning_effort = "high"
sandbox_mode = "workspace-write"
approval_policy = "on-request"
approvals_reviewer = "user"
profile = "inline"
profiles.dotted.sandbox_mode = "read-only"
profiles.inline = { sandbox_mode = "workspace-write" }
cli_auth_credentials_store = "keyring"
openai_api_key = "SECRET-ROOT-KEY"

[sandbox_workspace_write]
network_access = false

[profiles.review]
model_reasoning_effort = "low"
"sandbox_mode" = "read-only"
approval_policy = "never"

[profiles.review.sandbox_workspace_write]
network_access = false

[auth]
access_token = "SECRET-AUTH-SECTION"

[mcp_servers.safe_tool]
command = "/usr/bin/safe-tool"
args = ["--stdio"]

[mcp_servers.safe_tool.env]
LOG_LEVEL = "info"

[mcp_servers.leaky_env]
command = "/usr/bin/leaky"

[mcp_servers.leaky_env.env]
GITHUB_TOKEN = "SECRET-GH"

[mcp_servers.leaky_inline]
command = "/usr/bin/inline"
http_headers = { Authorization = "Bearer SECRET-HDR" }

[mcp_servers.muop-agent]
command = "/old/main/exe"
args = ["mcp"]
"#,
        );
        write(
            &main.join(".codex/auth.json"),
            r#"{"tokens":{"access_token":"SECRET-AUTH-JSON","refresh_token":"SECRET-REFRESH"}}"#,
        );
    }

    fn all_contents(dir: &Path) -> String {
        let mut out = String::new();
        let Ok(entries) = std::fs::read_dir(dir) else {
            return out;
        };
        for e in entries.flatten() {
            let p = e.path();
            if p.is_dir() {
                out.push_str(&all_contents(&p));
            } else if let Ok(t) = std::fs::read_to_string(&p) {
                out.push_str(&t);
            }
        }
        out
    }

    #[test]
    fn default_seed_writes_file_store_and_muop_mcp_without_copying_auth_json() {
        let root = temp_dir("default");
        let (profile, main) = (root.join("profile"), root.join("main"));
        main_fixture(&main);

        let rep = seed_profile_home(&profile, &main, "/srv/muop-agent-server", 9911).unwrap();
        assert_eq!(rep.written, vec![CODEX_CONFIG_REL.to_string()]);
        assert!(rep.kept.is_empty());

        let cfg_path = profile.join(CODEX_CONFIG_REL);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                std::fs::metadata(profile.join(".codex"))
                    .unwrap()
                    .permissions()
                    .mode()
                    & 0o777,
                0o700
            );
            assert_eq!(
                std::fs::metadata(&cfg_path).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }

        let text = std::fs::read_to_string(&cfg_path).unwrap();
        assert!(text.contains("cli_auth_credentials_store = \"file\""));
        assert!(text.contains("[mcp_servers.muop-agent]"));
        assert!(text.contains("command = \"/srv/muop-agent-server\""));
        assert!(text.contains("args = [\"mcp\"]"));
        assert!(text.contains("[mcp_servers.muop-agent.env]"));
        assert!(text.contains("PORT = \"9911\""));
        // Mặc định không kế thừa config của Main
        assert!(!text.contains("safe_tool"));
        assert!(!text.contains("gpt-6.2-sol"));
        assert!(!text.contains("sandbox_mode"));
        assert!(!text.contains("approval_policy"));
        assert!(!profile.join(".codex/auth.json").exists());
        assert!(!all_contents(&profile).contains("SECRET-"));
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn seed_is_idempotent_and_preserves_hand_edits() {
        let root = temp_dir("idem");
        let (profile, main) = (root.join("profile"), root.join("main"));
        main_fixture(&main);

        seed_profile_home(&profile, &main, "/exe/a", 8787).unwrap();
        let cfg_path = profile.join(CODEX_CONFIG_REL);
        let first_bytes = std::fs::read(&cfg_path).unwrap();

        // Chạy lại: giữ nguyên từng byte và báo kept
        let rep2 = seed_profile_home(&profile, &main, "/exe/b", 7777).unwrap();
        assert_eq!(std::fs::read(&cfg_path).unwrap(), first_bytes);
        assert!(rep2.written.is_empty());
        assert_eq!(rep2.kept, vec![CODEX_CONFIG_REL.to_string()]);

        // Người dùng sửa tay trong profile rồi gieo lại: tuyệt đối không ghi đè
        let hand_edited = "cli_auth_credentials_store = \"file\"\nmodel = \"custom\"\n\n[mcp_servers.muop-agent]\ncommand = \"/custom/bin\"\nargs = [\"mcp\", \"--verbose\"]\n";
        write(&cfg_path, hand_edited);
        let rep3 = seed_profile_home(&profile, &main, "/exe/c", 6666).unwrap();
        assert_eq!(std::fs::read_to_string(&cfg_path).unwrap(), hand_edited);
        assert_eq!(rep3.kept, vec![CODEX_CONFIG_REL.to_string()]);

        // File profile có sẵn nhưng thiếu muop-agent và cli_auth_credentials_store: chỉ bổ sung phần thiếu
        let partial = "model = \"gpt-6.1-terra\"\n";
        write(&cfg_path, partial);
        let rep4 = seed_profile_home(&profile, &main, "/exe/d", 8888).unwrap();
        assert_eq!(rep4.written, vec![CODEX_CONFIG_REL.to_string()]);
        let after = std::fs::read_to_string(&cfg_path).unwrap();
        assert!(after.starts_with("cli_auth_credentials_store = \"file\"\n"));
        assert!(after.contains("model = \"gpt-6.1-terra\""));
        assert!(after.contains("[mcp_servers.muop-agent]"));
        assert!(after.contains("command = \"/exe/d\""));
        assert!(after.contains("PORT = \"8888\""));

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn inherit_config_toml_copies_safe_items_once_and_filters_all_credentials() {
        let root = temp_dir("inherit");
        let (profile, main) = (root.join("profile"), root.join("main"));
        main_fixture(&main);

        let inherit = InheritFromMain { config_toml: true };
        let rep = seed_profile_home_with_inherit(
            &profile,
            &main,
            &inherit,
            "/srv/muop-agent-server",
            8787,
        )
        .unwrap();

        let text = std::fs::read_to_string(profile.join(CODEX_CONFIG_REL)).unwrap();
        // Các mục an toàn được kế thừa
        assert!(text.contains("cli_auth_credentials_store = \"file\""));
        assert!(text.contains("model = \"gpt-6.2-sol\""));
        assert!(text.contains("model_reasoning_effort = \"high\""));
        assert!(text.contains("[profiles.review]\nmodel_reasoning_effort = \"low\""));
        assert!(text.contains("[mcp_servers.safe_tool]"));
        assert!(text.contains("command = \"/usr/bin/safe-tool\""));
        assert!(text.contains("LOG_LEVEL = \"info\""));
        // muop-agent của Main được thay bằng bản đúng exe/cổng hiện tại
        assert!(text.contains("command = \"/srv/muop-agent-server\""));
        assert!(text.contains("PORT = \"8787\""));
        assert!(!text.contains("/old/main/exe"));
        // Toàn bộ khóa bí mật, sandbox lồng, MCP rò token và auth.json bị loại bỏ
        assert!(!text.contains("sandbox_mode"));
        assert!(!text.contains("sandbox_workspace_write"));
        assert!(!text.contains("approval_policy"));
        assert!(!text.contains("approvals_reviewer"));
        assert!(!text.contains("profile = \"inline\""));
        assert!(!text.contains("keyring"));
        assert!(!text.contains("openai_api_key"));
        assert!(!text.contains("[auth]"));
        assert!(!text.contains("leaky_env"));
        assert!(!text.contains("leaky_inline"));
        assert!(!profile.join(".codex/auth.json").exists());
        assert!(
            !all_contents(&profile).contains("SECRET-"),
            "không được lọt credential nào: {text}"
        );
        assert!(rep.notes.iter().any(|n| n.contains("leaky_env")));
        assert!(rep.notes.iter().any(|n| n.contains("leaky_inline")));
        assert!(rep.notes.iter().any(|n| n.contains("sandbox_mode")));

        // Kế thừa chỉ diễn ra MỘT LẦN: Main đổi sau đó không làm đổi profile
        write(&main.join(CODEX_CONFIG_REL), "model = \"changed-later\"\n");
        let rep2 = seed_profile_home_with_inherit(
            &profile,
            &main,
            &inherit,
            "/srv/muop-agent-server",
            8787,
        )
        .unwrap();
        assert_eq!(rep2.kept, vec![CODEX_CONFIG_REL.to_string()]);
        let after = std::fs::read_to_string(profile.join(CODEX_CONFIG_REL)).unwrap();
        assert!(!after.contains("changed-later"));
        assert!(after.contains("model = \"gpt-6.2-sol\""));

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn refuses_same_home_and_ignores_symlink_in_main_home() {
        let root = temp_dir("safety");
        let (profile, main) = (root.join("profile"), root.join("main"));
        std::fs::create_dir_all(&main).unwrap();

        // Từ chối khi HOME sandbox trùng HOME tài khoản chính
        assert!(seed_profile_home(&main, &main, "/exe", 8787).is_err());
        assert!(!main.join(CODEX_CONFIG_REL).exists());

        // Không theo symlink ở HOME tài khoản chính
        #[cfg(unix)]
        {
            write(&root.join("outside.toml"), "model = \"SECRET-OUTSIDE\"\n");
            std::fs::create_dir_all(main.join(".codex")).unwrap();
            std::os::unix::fs::symlink(root.join("outside.toml"), main.join(CODEX_CONFIG_REL))
                .unwrap();

            let rep = seed_profile_home_with_inherit(
                &profile,
                &main,
                &InheritFromMain { config_toml: true },
                "/exe",
                8787,
            )
            .unwrap();
            assert!(!all_contents(&profile).contains("SECRET-OUTSIDE"));
            assert!(rep
                .notes
                .iter()
                .any(|n| n.contains("không phải file thường")));
        }

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn escapes_special_characters_in_exe_path() {
        let root = temp_dir("escape");
        let (profile, main) = (root.join("profile"), root.join("main"));
        std::fs::create_dir_all(&main).unwrap();

        seed_profile_home(&profile, &main, r#"/opt/a"b\c/muop-agent-server"#, 8787).unwrap();
        let text = std::fs::read_to_string(profile.join(CODEX_CONFIG_REL)).unwrap();
        assert!(text.contains(r#"command = "/opt/a\"b\\c/muop-agent-server""#));

        let _ = std::fs::remove_dir_all(&root);
    }
}
