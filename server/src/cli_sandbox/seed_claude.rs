//! Gieo cấu hình tối thiểu vào `HOME` của tài khoản sandbox Claude Code.
//!
//! Việc gieo gồm:
//! - `<profile_home>/.claude.json` (mode `0600`): đặt `hasCompletedOnboarding: true`, `theme: "dark"`,
//!   `autoUpdates: false`, và `mcpServers.muop-agent` (`type: "stdio"`, `command: <exe>`,
//!   `args: ["mcp"]`, `env: { "PORT": "<port>" }`). Không bao giờ ghi `oauthAccount`, `userID`,
//!   `machineID` hoặc credential.
//! - `<profile_home>/.claude/` (mode `0700`): theo cờ [`InheritFromMain`], sao chép MỘT LẦN (không
//!   theo symlink, không liên kết): `CLAUDE.md`, các mục MCP an toàn trong `.claude.json`,
//!   `settings.json` (tắt mặc định; khi bật thì lọc khóa nhạy cảm và loại `sandbox.enabled`),
//!   `skills/`, `agents/`, `commands/`.
//!
//! Quy tắc: hàm idempotent; mục đã có trong profile (kể cả do người dùng sửa tay) không bị ghi đè;
//! `.claude.json` của profile bị hỏng thì báo lỗi và KHÔNG ghi đè; từ chối nếu HOME sandbox trùng
//! HOME tài khoản chính. Không bao giờ sao chép `.credentials.json` hoặc token.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};

pub use crate::agy_sandbox::seed::SeedReport;
use crate::agy_sandbox::SandboxProfile;
use crate::mcp;

/// Các mục cấu hình có thể sao chép MỘT LẦN từ tài khoản chính vào profile sandbox Claude Code.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct InheritFromMain {
    /// Sao chép `~/.claude/CLAUDE.md` (mặc định bật)
    pub claude_md: bool,
    /// Sao chép các mục MCP của `~/.claude.json` trừ `muop-agent` và mục nhạy cảm (mặc định bật)
    pub mcp: bool,
    /// Sao chép `~/.claude/settings.json` sau khi lọc khóa nhạy cảm và loại `sandbox.enabled` (mặc định tắt)
    pub settings: bool,
    /// Sao chép thư mục `~/.claude/skills` (mặc định tắt)
    pub skills: bool,
    /// Sao chép thư mục `~/.claude/agents` (mặc định tắt)
    pub agents: bool,
    /// Sao chép thư mục `~/.claude/commands` (mặc định tắt)
    pub commands: bool,
}

impl Default for InheritFromMain {
    fn default() -> Self {
        Self {
            claude_md: true,
            mcp: true,
            settings: false,
            skills: false,
            agents: false,
            commands: false,
        }
    }
}

const CLAUDE_JSON_REL: &str = ".claude.json";
const CLAUDE_MD_REL: &str = ".claude/CLAUDE.md";
const SETTINGS_REL: &str = ".claude/settings.json";
const SKILLS_REL: &str = ".claude/skills";
const AGENTS_REL: &str = ".claude/agents";
const COMMANDS_REL: &str = ".claude/commands";

/// Từ khóa (chữ thường) đánh dấu khóa nhạy cảm; khớp một phần tên khóa JSON.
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
];

fn is_secret_key(key: &str) -> bool {
    let k = key.to_ascii_lowercase();
    SECRET_KEY_MARKERS.iter().any(|m| k.contains(m))
}

/// Có khóa nhạy cảm ở bất kỳ độ sâu nào (mục MCP có credential thì không sao chép cả mục).
fn contains_secret(v: &Value) -> bool {
    match v {
        Value::Object(map) => map
            .iter()
            .any(|(k, x)| is_secret_key(k) || contains_secret(x)),
        Value::Array(items) => items.iter().any(contains_secret),
        _ => false,
    }
}

/// Bỏ mọi khóa nhạy cảm ở mọi độ sâu (dùng cho `settings.json`).
fn redact(v: &mut Value) {
    match v {
        Value::Object(map) => {
            map.retain(|k, _| !is_secret_key(k));
            map.values_mut().for_each(redact);
        }
        Value::Array(items) => items.iter_mut().for_each(redact),
        _ => {}
    }
}

/// Loại bỏ `sandbox.enabled` để tránh Claude Code tự dựng `bwrap` lồng (lỗi AppArmor `unpriv_bwrap`).
/// Trả về `true` nếu đã gỡ khóa `sandbox.enabled`.
fn strip_sandbox_enabled(v: &mut Value) -> bool {
    let Some(root) = v.as_object_mut() else {
        return false;
    };
    let mut removed = false;
    let drop_empty = if let Some(sandbox) = root.get_mut("sandbox").and_then(Value::as_object_mut) {
        removed = sandbox.remove("enabled").is_some();
        sandbox.is_empty()
    } else {
        false
    };
    if removed && drop_empty {
        root.remove("sandbox");
    }
    removed
}

/// Tồn tại (kể cả symlink hỏng) thì coi như đã có, không ghi đè.
fn exists_entry(path: &Path) -> bool {
    std::fs::symlink_metadata(path).is_ok()
}

/// Đọc JSON từ file thường (từ chối symlink). `Ok(None)` nếu file không tồn tại.
fn read_json_regular(path: &Path) -> Result<Option<Value>, String> {
    match std::fs::symlink_metadata(path) {
        Ok(meta) if !meta.file_type().is_file() => {
            return Err(format!("{} không phải file thường", path.display()));
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(format!("không đọc được {} ({e})", path.display())),
        Ok(_) => {}
    }
    let text = std::fs::read_to_string(path)
        .map_err(|e| format!("không đọc được {} ({e})", path.display()))?;
    serde_json::from_str(&text)
        .map(Some)
        .map_err(|e| format!("{} không phải JSON hợp lệ ({e})", path.display()))
}

/// Các mục MCP của tài khoản chính để sao chép: bỏ `muop-agent` và mục có khóa nhạy cảm.
/// Không theo symlink; file chính hỏng thì ghi chú và bỏ qua.
fn inherited_mcp_servers(main_home: &Path, notes: &mut Vec<String>) -> Option<Map<String, Value>> {
    let path = mcp::claude_config_in_home(main_home);
    let root = match read_json_regular(&path) {
        Ok(Some(v)) => v,
        Ok(None) => return None,
        Err(e) => {
            notes.push(format!("Bỏ qua MCP của tài khoản chính: {e}"));
            return None;
        }
    };
    let servers = root.get("mcpServers").and_then(Value::as_object)?;
    let mut out = Map::new();
    for (name, entry) in servers {
        if name.as_str() == mcp::SERVER_NAME {
            continue;
        }
        if contains_secret(entry) {
            notes.push(format!(
                "Không sao chép MCP `{name}`: có khóa nhạy cảm, hãy cấu hình lại trong profile"
            ));
            continue;
        }
        out.insert(name.clone(), entry.clone());
    }
    Some(out)
}

/// Sao chép một file thường một lần. Symlink và thư mục nguồn bị bỏ qua để không kéo file ngoài HOME vào.
fn copy_file_once(src: &Path, dst: &Path, rel: &str, rep: &mut SeedReport) -> Result<(), String> {
    if exists_entry(dst) {
        rep.kept.push(rel.to_string());
        return Ok(());
    }
    let Ok(meta) = std::fs::symlink_metadata(src) else {
        return Ok(());
    };
    if !meta.file_type().is_file() {
        rep.notes
            .push(format!("Bỏ qua {rel}: nguồn không phải file thường"));
        return Ok(());
    }
    if let Some(parent) = dst.parent() {
        std::fs::create_dir_all(parent).map_err(|e| format!("Không tạo được thư mục: {e}"))?;
    }
    std::fs::copy(src, dst).map_err(|e| format!("Không sao chép được {rel} ({e})"))?;
    rep.written.push(rel.to_string());
    Ok(())
}

/// Sao chép `settings.json` một lần sau khi lọc khóa nhạy cảm và loại `sandbox.enabled`.
fn copy_settings_once(
    src: &Path,
    dst: &Path,
    rel: &str,
    rep: &mut SeedReport,
) -> Result<(), String> {
    if exists_entry(dst) {
        rep.kept.push(rel.to_string());
        return Ok(());
    }
    let mut value = match read_json_regular(src) {
        Ok(Some(v)) => v,
        Ok(None) => return Ok(()),
        Err(e) => {
            rep.notes.push(format!("Bỏ qua {rel}: {e}"));
            return Ok(());
        }
    };
    redact(&mut value);
    if strip_sandbox_enabled(&mut value) {
        rep.notes
            .push("Đã loại bỏ sandbox.enabled khi sao chép settings.json vào sandbox".to_string());
    }
    mcp::write_json_atomic_0600(dst, &value)?;
    rep.written.push(rel.to_string());
    Ok(())
}

/// Sao chép đệ quy thư mục một lần (chỉ file và thư mục thường; symlink bị bỏ qua).
fn copy_tree(src: &Path, dst: &Path, rel: &str, rep: &mut SeedReport) -> Result<(), String> {
    std::fs::create_dir_all(dst).map_err(|e| format!("Không tạo được thư mục: {e}"))?;
    let entries = std::fs::read_dir(src).map_err(|e| format!("Không đọc được {rel} ({e})"))?;
    for entry in entries.flatten() {
        let name = entry.file_name();
        let child_rel = format!("{rel}/{}", name.to_string_lossy());
        let child_src = entry.path();
        let child_dst = dst.join(&name);
        let Ok(meta) = std::fs::symlink_metadata(&child_src) else {
            continue;
        };
        if meta.file_type().is_dir() {
            copy_tree(&child_src, &child_dst, &child_rel, rep)?;
        } else if meta.file_type().is_file() {
            std::fs::copy(&child_src, &child_dst)
                .map_err(|e| format!("Không sao chép được {child_rel} ({e})"))?;
            rep.written.push(child_rel);
        } else {
            rep.notes.push(format!(
                "Bỏ qua {child_rel}: không phải file hoặc thư mục thường"
            ));
        }
    }
    Ok(())
}

fn copy_dir_once(src: &Path, dst: &Path, rel: &str, rep: &mut SeedReport) -> Result<(), String> {
    if exists_entry(dst) {
        rep.kept.push(rel.to_string());
        return Ok(());
    }
    let Ok(meta) = std::fs::symlink_metadata(src) else {
        return Ok(());
    };
    if !meta.file_type().is_dir() {
        rep.notes
            .push(format!("Bỏ qua {rel}: nguồn không phải thư mục thường"));
        return Ok(());
    }
    copy_tree(src, dst, rel, rep)?;
    rep.written.push(rel.to_string());
    Ok(())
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

fn ensure_claude_dir_0700(dir: &Path) -> Result<(), String> {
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

/// Gieo cấu hình vào một HOME sandbox Claude cụ thể với đầy đủ cờ [`InheritFromMain`].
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
    ensure_claude_dir_0700(&profile_home.join(".claude"))?;

    // 1) .claude.json: onboarding tắt, theme dark, autoUpdates false, MCP muop-agent (+ MCP an toàn nếu file chưa tồn tại)
    let claude_json = mcp::claude_config_in_home(profile_home);
    let existed = exists_entry(&claude_json);
    let mut root = match read_json_regular(&claude_json)? {
        Some(v) => v,
        None => json!({}),
    };
    let mut changed = !existed;

    let top = root
        .as_object_mut()
        .ok_or_else(|| ".claude.json không phải object JSON (không ghi đè)".to_string())?;
    for (k, default_val) in [
        ("hasCompletedOnboarding", json!(true)),
        ("theme", json!("dark")),
        ("autoUpdates", json!(false)),
    ] {
        if !top.contains_key(k) {
            top.insert(k.to_string(), default_val);
            changed = true;
        }
    }

    let had_servers = top.contains_key("mcpServers");
    let servers = top
        .entry("mcpServers")
        .or_insert_with(|| json!({}))
        .as_object_mut()
        .ok_or_else(|| "mcpServers không phải object (không ghi đè)".to_string())?;
    if !had_servers {
        changed = true;
    }

    if inherit.mcp && !existed {
        if let Some(inherited) = inherited_mcp_servers(main_home, &mut rep.notes) {
            for (name, entry) in inherited {
                servers.entry(name).or_insert(entry);
            }
            changed = true;
        }
    }

    if !servers.contains_key(mcp::SERVER_NAME) {
        servers.insert(
            mcp::SERVER_NAME.to_string(),
            mcp::claude_mcp_entry(exe, port),
        );
        changed = true;
    }

    if changed {
        mcp::write_json_atomic_0600(&claude_json, &root)?;
        rep.written.push(CLAUDE_JSON_REL.to_string());
    } else {
        rep.kept.push(CLAUDE_JSON_REL.to_string());
    }

    // 2) Các mục sao chép một lần theo cờ
    if inherit.claude_md {
        copy_file_once(
            &main_home.join(CLAUDE_MD_REL),
            &profile_home.join(CLAUDE_MD_REL),
            CLAUDE_MD_REL,
            &mut rep,
        )?;
    }
    if inherit.settings {
        copy_settings_once(
            &main_home.join(SETTINGS_REL),
            &profile_home.join(SETTINGS_REL),
            SETTINGS_REL,
            &mut rep,
        )?;
    }
    if inherit.skills {
        copy_dir_once(
            &main_home.join(SKILLS_REL),
            &profile_home.join(SKILLS_REL),
            SKILLS_REL,
            &mut rep,
        )?;
    }
    if inherit.agents {
        copy_dir_once(
            &main_home.join(AGENTS_REL),
            &profile_home.join(AGENTS_REL),
            AGENTS_REL,
            &mut rep,
        )?;
    }
    if inherit.commands {
        copy_dir_once(
            &main_home.join(COMMANDS_REL),
            &profile_home.join(COMMANDS_REL),
            COMMANDS_REL,
            &mut rep,
        )?;
    }
    Ok(rep)
}

/// Gieo cấu hình tối thiểu vào `HOME` sandbox của tài khoản Claude Code với [`InheritFromMain::default`].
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

/// Gieo cấu hình cho một tài khoản sandbox Claude với binary hiện tại và cổng server đang lắng nghe.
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
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!(
            "muop-claude-seed-{tag}-{}-{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write(path: &Path, text: &str) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, text).unwrap();
    }

    /// HOME giả của tài khoản chính: có oauthAccount, MCP rò khóa bí mật, settings có sandbox.enabled và auth token.
    fn main_fixture(main: &Path) {
        write(
            &main.join(CLAUDE_JSON_REL),
            r#"{
                "oauthAccount": {"email": "SECRET-EMAIL"},
                "userID": "SECRET-UID",
                "machineID": "SECRET-MID",
                "mcpServers": {
                    "other": {"type": "stdio", "command": "/bin/other", "args": ["x"]},
                    "leaky_env": {"command": "/bin/leaky", "env": {"GITHUB_TOKEN": "SECRET-GH"}},
                    "leaky_hdr": {"type": "http", "url": "https://x", "headers": {"X-API-Key": "SECRET-HDR"}},
                    "leaky_auth": {"type": "http", "url": "https://x", "headers": {"Authorization": "SECRET-AUTH"}},
                    "leaky_oauth": {"command": "/bin/o", "oauth": {"client": "SECRET-OAUTH"}},
                    "muop-agent": {"command": "/main/exe", "args": ["mcp"]}
                }
            }"#,
        );
        write(&main.join(CLAUDE_MD_REL), "# Quy tắc Claude\n");
        write(
            &main.join(SETTINGS_REL),
            r#"{
                "model": "sonnet",
                "permissions": {
                    "allow": ["Bash(cargo test *)"],
                    "deny": ["Read(./.env)"],
                    "defaultMode": "acceptEdits"
                },
                "sandbox": {"enabled": true, "allowUnsandboxedCommands": false},
                "auth": {"token": "SECRET-SETTINGS-TOKEN"},
                "env": {"ANTHROPIC_API_KEY": "SECRET-ANTHROPIC"}
            }"#,
        );
        write(
            &main.join(SKILLS_REL).join("demo/SKILL.md"),
            "# skill demo\n",
        );
        write(&main.join(AGENTS_REL).join("helper.md"), "# agent helper\n");
        write(&main.join(COMMANDS_REL).join("cmd.md"), "# command cmd\n");
        write(
            &main.join(".claude/.credentials.json"),
            r#"{"claudeAiOauth":{"accessToken":"SECRET-ACCESS","refreshToken":"SECRET-REFRESH"}}"#,
        );
    }

    fn read_claude_json(home: &Path) -> Value {
        let text = std::fs::read_to_string(mcp::claude_config_in_home(home)).unwrap();
        serde_json::from_str(&text).unwrap()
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
    fn profile_gets_onboarding_defaults_muop_agent_and_safe_inherited_items() {
        let root = temp_dir("basic");
        let (profile, main) = (root.join("profile"), root.join("main"));
        main_fixture(&main);

        let rep = seed_profile_home_with_inherit(
            &profile,
            &main,
            &InheritFromMain::default(),
            "/srv/muop-agent-server",
            9911,
        )
        .unwrap();

        let cfg_path = mcp::claude_config_in_home(&profile);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                std::fs::metadata(&cfg_path).unwrap().permissions().mode() & 0o777,
                0o600
            );
            assert_eq!(
                std::fs::metadata(profile.join(".claude"))
                    .unwrap()
                    .permissions()
                    .mode()
                    & 0o777,
                0o700
            );
        }

        let v = read_claude_json(&profile);
        assert_eq!(v["hasCompletedOnboarding"], true);
        assert_eq!(v["theme"], "dark");
        assert_eq!(v["autoUpdates"], false);
        assert!(v.get("permissions").is_none());
        assert!(v.get("sandbox").is_none());
        assert!(!profile.join(SETTINGS_REL).exists());
        assert!(v.get("oauthAccount").is_none());
        assert!(v.get("userID").is_none());
        assert!(v.get("machineID").is_none());

        let me = &v["mcpServers"][mcp::SERVER_NAME];
        assert_eq!(me["type"], "stdio");
        assert_eq!(me["command"], "/srv/muop-agent-server");
        assert_eq!(me["args"], json!(["mcp"]));
        assert_eq!(me["env"]["PORT"], "9911");
        assert_eq!(v["mcpServers"]["other"]["command"], "/bin/other");
        for leaky in ["leaky_env", "leaky_hdr", "leaky_auth", "leaky_oauth"] {
            assert!(
                v["mcpServers"].get(leaky).is_none(),
                "MCP có khóa nhạy cảm không được sao chép: {leaky}"
            );
            assert!(rep.notes.iter().any(|n| n.contains(leaky)));
        }

        assert_eq!(
            std::fs::read_to_string(profile.join(CLAUDE_MD_REL)).unwrap(),
            "# Quy tắc Claude\n"
        );
        assert!(
            !profile.join(SETTINGS_REL).exists(),
            "settings.json tắt mặc định"
        );
        assert!(!profile.join(SKILLS_REL).exists(), "skills tắt mặc định");
        assert!(!profile.join(AGENTS_REL).exists(), "agents tắt mặc định");
        assert!(
            !profile.join(COMMANDS_REL).exists(),
            "commands tắt mặc định"
        );
        assert!(!profile.join(".claude/.credentials.json").exists());
        assert!(rep.written.contains(&CLAUDE_JSON_REL.to_string()));
        assert!(rep.written.contains(&CLAUDE_MD_REL.to_string()));
        assert!(!all_contents(&profile).contains("SECRET-"));
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn inherit_from_main_defaults_and_camel_case_match_contract() {
        let def = InheritFromMain::default();
        let v = serde_json::to_value(def).unwrap();
        assert_eq!(
            v,
            json!({
                "claudeMd": true,
                "mcp": true,
                "settings": false,
                "skills": false,
                "agents": false,
                "commands": false,
            })
        );
        let parsed: InheritFromMain = serde_json::from_value(json!({"settings": true})).unwrap();
        assert!(parsed.claude_md);
        assert!(parsed.mcp);
        assert!(parsed.settings);
        assert!(!parsed.skills);
        assert!(!parsed.agents);
        assert!(!parsed.commands);
    }

    #[test]
    fn seed_is_idempotent_and_never_overwrites_hand_edits() {
        let root = temp_dir("idem");
        let (profile, main) = (root.join("profile"), root.join("main"));
        main_fixture(&main);
        let inherit = InheritFromMain::default();

        seed_profile_home_with_inherit(&profile, &main, &inherit, "/exe/a", 8787).unwrap();
        let before = std::fs::read(mcp::claude_config_in_home(&profile)).unwrap();

        let rep2 =
            seed_profile_home_with_inherit(&profile, &main, &inherit, "/exe/a", 8787).unwrap();
        assert_eq!(
            std::fs::read(mcp::claude_config_in_home(&profile)).unwrap(),
            before
        );
        assert!(!rep2.written.contains(&CLAUDE_JSON_REL.to_string()));
        assert!(rep2.kept.contains(&CLAUDE_JSON_REL.to_string()));

        // Người dùng sửa tay trong profile rồi gieo lại với exe/cổng khác: giữ nguyên
        let edited = r#"{"hasCompletedOnboarding":false,"theme":"light","autoUpdates":true,"mcpServers":{"mine":{"command":"/mine"},"muop-agent":{"command":"/custom/exe","args":["mcp","--debug"]}}}"#;
        write(&mcp::claude_config_in_home(&profile), edited);
        write(&profile.join(CLAUDE_MD_REL), "# sửa tay\n");
        let rep3 =
            seed_profile_home_with_inherit(&profile, &main, &inherit, "/exe/b", 7777).unwrap();
        assert_eq!(
            std::fs::read_to_string(mcp::claude_config_in_home(&profile))
                .unwrap()
                .trim(),
            edited
        );
        assert_eq!(
            std::fs::read_to_string(profile.join(CLAUDE_MD_REL)).unwrap(),
            "# sửa tay\n"
        );
        assert!(rep3.kept.contains(&CLAUDE_JSON_REL.to_string()));
        assert!(rep3.kept.contains(&CLAUDE_MD_REL.to_string()));
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn no_credentials_or_sandbox_enabled_leaked_even_with_all_flags_on() {
        let root = temp_dir("creds");
        let (profile, main) = (root.join("profile"), root.join("main"));
        main_fixture(&main);
        let inherit = InheritFromMain {
            claude_md: true,
            mcp: true,
            settings: true,
            skills: true,
            agents: true,
            commands: true,
        };

        let rep = seed_profile_home_with_inherit(&profile, &main, &inherit, "/exe", 8787).unwrap();

        let settings: Value =
            serde_json::from_str(&std::fs::read_to_string(profile.join(SETTINGS_REL)).unwrap())
                .unwrap();
        assert_eq!(settings["model"], "sonnet");
        assert_eq!(
            settings["permissions"],
            json!({
                "allow": ["Bash(cargo test *)"],
                "deny": ["Read(./.env)"],
                "defaultMode": "acceptEdits"
            })
        );
        assert!(settings.get("auth").is_none(), "khóa auth phải bị lọc");
        assert!(
            settings.pointer("/env/ANTHROPIC_API_KEY").is_none(),
            "API key phải bị lọc"
        );
        assert!(
            settings.pointer("/sandbox/enabled").is_none(),
            "sandbox.enabled phải bị loại"
        );
        assert_eq!(
            settings.pointer("/sandbox/allowUnsandboxedCommands"),
            Some(&json!(false))
        );
        assert!(rep.notes.iter().any(|n| n.contains("sandbox.enabled")));

        assert!(profile.join(SKILLS_REL).join("demo/SKILL.md").exists());
        assert!(profile.join(AGENTS_REL).join("helper.md").exists());
        assert!(profile.join(COMMANDS_REL).join("cmd.md").exists());
        assert!(!profile.join(".claude/.credentials.json").exists());

        let everything = all_contents(&profile);
        assert!(
            !everything.contains("SECRET-"),
            "không được lọt token/credential: {everything}"
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn flags_off_writes_only_defaults_and_muop_agent() {
        let root = temp_dir("off");
        let (profile, main) = (root.join("profile"), root.join("main"));
        main_fixture(&main);
        let inherit = InheritFromMain {
            claude_md: false,
            mcp: false,
            settings: false,
            skills: false,
            agents: false,
            commands: false,
        };

        seed_profile_home_with_inherit(&profile, &main, &inherit, "/exe", 8787).unwrap();

        let v = read_claude_json(&profile);
        assert_eq!(v["hasCompletedOnboarding"], true);
        assert_eq!(v["theme"], "dark");
        assert_eq!(v["autoUpdates"], false);
        let servers = v["mcpServers"].as_object().unwrap();
        assert_eq!(servers.len(), 1);
        assert!(servers.contains_key(mcp::SERVER_NAME));
        assert!(!profile.join(CLAUDE_MD_REL).exists());
        assert!(!profile.join(SETTINGS_REL).exists());
        assert!(!profile.join(SKILLS_REL).exists());
        assert!(!profile.join(AGENTS_REL).exists());
        assert!(!profile.join(COMMANDS_REL).exists());
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn inherited_copies_are_one_time_and_not_linked() {
        let root = temp_dir("once");
        let (profile, main) = (root.join("profile"), root.join("main"));
        main_fixture(&main);
        let inherit = InheritFromMain {
            claude_md: true,
            mcp: true,
            settings: true,
            skills: true,
            agents: true,
            commands: true,
        };
        seed_profile_home_with_inherit(&profile, &main, &inherit, "/exe", 8787).unwrap();

        // Tài khoản chính đổi sau khi gieo: profile không được đổi theo
        write(&main.join(CLAUDE_MD_REL), "# đổi sau\n");
        write(&main.join(SETTINGS_REL), r#"{"model":"opus"}"#);
        write(&main.join(SKILLS_REL).join("demo/SKILL.md"), "# đổi sau\n");
        write(&main.join(AGENTS_REL).join("helper.md"), "# đổi sau\n");
        write(&main.join(COMMANDS_REL).join("cmd.md"), "# đổi sau\n");
        let rep = seed_profile_home_with_inherit(&profile, &main, &inherit, "/exe", 8787).unwrap();

        assert_eq!(
            std::fs::read_to_string(profile.join(CLAUDE_MD_REL)).unwrap(),
            "# Quy tắc Claude\n"
        );
        let settings: Value =
            serde_json::from_str(&std::fs::read_to_string(profile.join(SETTINGS_REL)).unwrap())
                .unwrap();
        assert_eq!(settings["model"], "sonnet");
        assert_eq!(
            std::fs::read_to_string(profile.join(SKILLS_REL).join("demo/SKILL.md")).unwrap(),
            "# skill demo\n"
        );
        assert_eq!(
            std::fs::read_to_string(profile.join(AGENTS_REL).join("helper.md")).unwrap(),
            "# agent helper\n"
        );
        assert_eq!(
            std::fs::read_to_string(profile.join(COMMANDS_REL).join("cmd.md")).unwrap(),
            "# command cmd\n"
        );
        assert!(rep.kept.contains(&CLAUDE_MD_REL.to_string()));
        assert!(rep.kept.contains(&SETTINGS_REL.to_string()));
        assert!(rep.kept.contains(&SKILLS_REL.to_string()));
        assert!(rep.kept.contains(&AGENTS_REL.to_string()));
        assert!(rep.kept.contains(&COMMANDS_REL.to_string()));
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn broken_profile_json_errors_and_broken_main_json_does_not_block() {
        let root = temp_dir("broken");
        let (profile, main) = (root.join("profile"), root.join("main"));
        write(&main.join(CLAUDE_JSON_REL), "{ hỏng");

        // Nguồn chính hỏng: vẫn gieo được muop-agent + onboarding
        let rep = seed_profile_home(&profile, &main, "/exe", 8787).unwrap();
        let v = read_claude_json(&profile);
        assert!(v["mcpServers"][mcp::SERVER_NAME].is_object());
        assert_eq!(v["hasCompletedOnboarding"], true);
        assert!(rep.notes.iter().any(|n| n.contains("Bỏ qua MCP")));

        // File của profile hỏng: báo lỗi và KHÔNG ghi đè
        let profile2 = root.join("profile2");
        write(&profile2.join(CLAUDE_JSON_REL), "{ broken");
        assert!(seed_profile_home(&profile2, &main, "/exe", 8787).is_err());
        assert_eq!(
            std::fs::read_to_string(profile2.join(CLAUDE_JSON_REL)).unwrap(),
            "{ broken"
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn refuses_to_seed_into_main_home() {
        let root = temp_dir("same");
        let main = root.join("main");
        std::fs::create_dir_all(&main).unwrap();
        assert!(seed_profile_home(&main, &main, "/exe", 8787).is_err());
        assert!(!mcp::claude_config_in_home(&main).exists());
        let _ = std::fs::remove_dir_all(&root);
    }

    #[cfg(unix)]
    #[test]
    fn symlinks_in_main_home_are_not_followed() {
        let root = temp_dir("symlink");
        let (profile, main) = (root.join("profile"), root.join("main"));
        write(&root.join("outside.txt"), "SECRET-OUTSIDE");
        write(
            &root.join("outside.json"),
            r#"{"mcpServers":{"leak":{"command":"/bin/leak"}}}"#,
        );
        let outside_dir = root.join("outside_skills");
        write(&outside_dir.join("s/SKILL.md"), "SECRET-SKILL");
        std::fs::create_dir_all(main.join(".claude")).unwrap();
        std::os::unix::fs::symlink(root.join("outside.txt"), main.join(CLAUDE_MD_REL)).unwrap();
        std::os::unix::fs::symlink(root.join("outside.json"), main.join(CLAUDE_JSON_REL)).unwrap();
        std::os::unix::fs::symlink(&outside_dir, main.join(SKILLS_REL)).unwrap();

        let inherit = InheritFromMain {
            skills: true,
            ..InheritFromMain::default()
        };
        seed_profile_home_with_inherit(&profile, &main, &inherit, "/exe", 8787).unwrap();

        assert!(!profile.join(CLAUDE_MD_REL).exists());
        assert!(!profile.join(SKILLS_REL).exists());
        let v = read_claude_json(&profile);
        assert!(v["mcpServers"].get("leak").is_none());
        assert!(!all_contents(&profile).contains("SECRET-"));
        let _ = std::fs::remove_dir_all(&root);
    }
}
