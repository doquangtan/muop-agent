//! Gieo cấu hình tối thiểu vào `HOME` của tài khoản sandbox `agy` để agy đủ tính năng như bên ngoài.
//!
//! Việc gieo gồm:
//! - `.gemini/config/mcp_config.json`: đăng ký MCP `muop-agent` (`<exe> mcp`, kèm `env.PORT` của cổng
//!   đang lắng nghe). Có thể sao chép một lần các MCP khác của tài khoản chính (mục bị có khóa nhạy cảm
//!   thì bỏ qua).
//! - `.gemini/GEMINI.md`, `.gemini/config/config.json`, `.gemini/config/skills/`: theo cờ
//!   [`InheritFromMain`], sao chép MỘT LẦN, không liên kết. `config.json` được lọc khóa nhạy cảm.
//!
//! Quy tắc: hàm idempotent; file đã có trong profile (kể cả do người dùng sửa tay) không bao giờ bị ghi đè.
//! Không sao chép token hoặc credential (`oauth_creds.json`, `jetski-*-token`, ...) của tài khoản chính.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use super::profile::SandboxProfile;
use crate::mcp::{self, AgyHomeRegistration};

/// Các mục cấu hình có thể sao chép MỘT LẦN từ tài khoản chính vào profile sandbox.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct InheritFromMain {
    /// Sao chép `GEMINI.md` (mặc định bật)
    pub gemini_md: bool,
    /// Sao chép các mục MCP của `mcp_config.json` trừ `muop-agent` (mặc định bật)
    pub mcp_config: bool,
    /// Sao chép `config.json` sau khi lọc khóa nhạy cảm (mặc định tắt)
    pub config_json: bool,
    /// Sao chép thư mục `skills` (mặc định tắt)
    pub skills: bool,
}

impl Default for InheritFromMain {
    fn default() -> Self {
        Self {
            gemini_md: true,
            mcp_config: true,
            config_json: false,
            skills: false,
        }
    }
}

/// Kết quả một lần gieo cấu hình (đường dẫn tương đối trong HOME sandbox).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SeedReport {
    /// File vừa được tạo hoặc cập nhật
    pub written: Vec<String>,
    /// File đã có sẵn nên giữ nguyên
    pub kept: Vec<String>,
    /// Ghi chú: mục bị bỏ vì có khóa nhạy cảm, nguồn không đọc được, ...
    pub notes: Vec<String>,
}

const MCP_REL: &str = ".gemini/config/mcp_config.json";
const GEMINI_MD_REL: &str = ".gemini/GEMINI.md";
const CONFIG_JSON_REL: &str = ".gemini/config/config.json";
const SKILLS_REL: &str = ".gemini/config/skills";

/// Từ khóa (chữ thường) đánh dấu khóa nhạy cảm; khớp một phần tên khóa JSON.
const SECRET_KEY_MARKERS: &[&str] = &[
    "token",
    "secret",
    "password",
    "passwd",
    "apikey",
    "api_key",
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

/// Bỏ mọi khóa nhạy cảm ở mọi độ sâu (dùng cho `config.json`).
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

/// Đọc JSON: `Ok(None)` nếu file không tồn tại.
fn read_json(path: &Path) -> Result<Option<Value>, String> {
    match std::fs::read_to_string(path) {
        Ok(text) => serde_json::from_str(&text)
            .map(Some)
            .map_err(|e| format!("{} không phải JSON hợp lệ ({e})", path.display())),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(format!("không đọc được {} ({e})", path.display())),
    }
}

fn write_json(path: &Path, value: &Value) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| format!("Không tạo được thư mục: {e}"))?;
    }
    let text =
        serde_json::to_string_pretty(value).map_err(|e| format!("Không chuyển được JSON: {e}"))?;
    std::fs::write(path, format!("{text}\n"))
        .map_err(|e| format!("Không ghi được {} ({e})", path.display()))
}

/// Tồn tại (kể cả symlink hỏng) thì coi như đã có, không ghi đè.
fn exists_entry(path: &Path) -> bool {
    std::fs::symlink_metadata(path).is_ok()
}

/// Các mục MCP của tài khoản chính để sao chép: bỏ `muop-agent` và mục có khóa nhạy cảm.
/// Trả về `None` nếu không có gì để sao chép hoặc file chính không đọc được (ghi chú lý do).
fn inherited_mcp_servers(main_home: &Path, notes: &mut Vec<String>) -> Option<Map<String, Value>> {
    let root = match read_json(&mcp::agy_mcp_config_in_home(main_home)) {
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

/// Sao chép `config.json` một lần sau khi lọc khóa nhạy cảm.
fn copy_json_once(src: &Path, dst: &Path, rel: &str, rep: &mut SeedReport) -> Result<(), String> {
    if exists_entry(dst) {
        rep.kept.push(rel.to_string());
        return Ok(());
    }
    let mut value = match read_json(src) {
        Ok(Some(v)) => v,
        Ok(None) => return Ok(()),
        Err(e) => {
            rep.notes.push(format!("Bỏ qua {rel}: {e}"));
            return Ok(());
        }
    };
    redact(&mut value);
    write_json(dst, &value)?;
    rep.written.push(rel.to_string());
    Ok(())
}

/// Sao chép đệ quy thư mục một lần (chỉ file thường; symlink bị bỏ qua).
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
    if !meta.is_dir() {
        return Ok(());
    }
    copy_tree(src, dst, rel, rep)?;
    rep.written.push(rel.to_string());
    Ok(())
}

fn same_dir(a: &Path, b: &Path) -> bool {
    match (a.canonicalize(), b.canonicalize()) {
        (Ok(x), Ok(y)) => x == y,
        _ => a == b,
    }
}

/// Gieo cấu hình vào một HOME sandbox cụ thể. Hàm thuần (không đọc `HOME` thật, không đọc cổng),
/// để test dùng thư mục tạm.
///
/// - `profile_home`: HOME của sandbox (sẽ là `~` bên trong sandbox).
/// - `main_home`: HOME của tài khoản chính, nguồn cho các mục `inherit`.
/// - `exe`: đường dẫn binary `muop-agent-server` dùng cho MCP (`<exe> mcp`).
/// - `port`: cổng server hiện tại, ghi vào `env.PORT` của mục MCP.
pub fn seed_profile_home(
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
    let gemini = profile_home.join(".gemini");
    std::fs::create_dir_all(gemini.join("config"))
        .map_err(|e| format!("Không tạo được thư mục cấu hình sandbox: {e}"))?;

    // 1) mcp_config.json: sao chép MCP của tài khoản chính một lần (chỉ khi chưa có file), rồi thêm muop-agent
    let mcp_path = mcp::agy_mcp_config_in_home(profile_home);
    if inherit.mcp_config && !exists_entry(&mcp_path) {
        if let Some(servers) = inherited_mcp_servers(main_home, &mut rep.notes) {
            let mut root = Map::new();
            root.insert("mcpServers".to_string(), Value::Object(servers));
            write_json(&mcp_path, &Value::Object(root))?;
            rep.written.push(MCP_REL.to_string());
        }
    }
    match mcp::register_agy_in_home(profile_home, exe, port)? {
        AgyHomeRegistration::Added => {
            if !rep.written.iter().any(|w| w == MCP_REL) {
                rep.written.push(MCP_REL.to_string());
            }
        }
        AgyHomeRegistration::AlreadyPresent => rep.kept.push(MCP_REL.to_string()),
    }

    // 2) Các mục sao chép một lần theo cờ
    if inherit.gemini_md {
        copy_file_once(
            &main_home.join(GEMINI_MD_REL),
            &profile_home.join(GEMINI_MD_REL),
            GEMINI_MD_REL,
            &mut rep,
        )?;
    }
    if inherit.config_json {
        copy_json_once(
            &main_home.join(CONFIG_JSON_REL),
            &profile_home.join(CONFIG_JSON_REL),
            CONFIG_JSON_REL,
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
    Ok(rep)
}

/// Gieo cấu hình cho một tài khoản sandbox với binary hiện tại và cổng server đang lắng nghe.
/// Tạo thư mục sandbox trước (quyền `0700`), HOME tài khoản chính lấy từ `profile.host_home()`.
pub fn seed_sandbox(
    profile: &SandboxProfile,
    inherit: &InheritFromMain,
) -> Result<SeedReport, String> {
    profile.ensure_dirs()?;
    let exe: PathBuf = std::env::current_exe()
        .and_then(|p| p.canonicalize())
        .map_err(|e| format!("Không xác định được đường dẫn binary: {e}"))?;
    seed_profile_home(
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
        let dir =
            std::env::temp_dir().join(format!("muop-seed-{tag}-{}-{nanos}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write(path: &Path, text: &str) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, text).unwrap();
    }

    /// HOME giả của tài khoản chính: có MCP kèm credential, config.json có token, OAuth và skill.
    fn main_fixture(main: &Path) {
        write(
            &main.join(".gemini/config/mcp_config.json"),
            r#"{"mcpServers":{
                "other":{"command":"/bin/other","args":["x"]},
                "leaky":{"command":"/bin/leaky","env":{"GITHUB_TOKEN":"SECRET-GH"}},
                "muop-agent":{"command":"/main/exe","args":["mcp"],"disabled":false}
            }}"#,
        );
        write(&main.join(".gemini/GEMINI.md"), "# Quy tắc chung\n");
        write(
            &main.join(".gemini/config/config.json"),
            r#"{"userSettings":{"permissionPreset":"x"},"auth":{"token":"SECRET-TOKEN"}}"#,
        );
        write(
            &main.join(".gemini/config/skills/demo/SKILL.md"),
            "# skill\n",
        );
        write(
            &main.join(".gemini/oauth_creds.json"),
            r#"{"refresh_token":"SECRET-REFRESH"}"#,
        );
    }

    fn read_mcp(home: &Path) -> Value {
        let text = std::fs::read_to_string(mcp::agy_mcp_config_in_home(home)).unwrap();
        serde_json::from_str(&text).unwrap()
    }

    /// Đọc mọi file trong cây thư mục, nối nội dung để kiểm tra không lọt chuỗi bí mật.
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
    fn profile_gets_muop_agent_with_current_port_and_inherited_safe_items() {
        let root = temp_dir("basic");
        let (profile, main) = (root.join("profile"), root.join("main"));
        main_fixture(&main);

        let rep = seed_profile_home(
            &profile,
            &main,
            &InheritFromMain::default(),
            "/srv/muop-agent-server",
            9911,
        )
        .unwrap();

        let v = read_mcp(&profile);
        let me = &v["mcpServers"][mcp::SERVER_NAME];
        assert_eq!(me["command"], "/srv/muop-agent-server");
        assert_eq!(me["args"], serde_json::json!(["mcp"]));
        assert_eq!(me["env"]["PORT"], "9911");
        assert_eq!(v["mcpServers"]["other"]["command"], "/bin/other");
        assert!(
            v["mcpServers"].get("leaky").is_none(),
            "MCP có token không được sao chép"
        );

        assert_eq!(
            std::fs::read_to_string(profile.join(GEMINI_MD_REL)).unwrap(),
            "# Quy tắc chung\n"
        );
        assert!(
            !profile.join(CONFIG_JSON_REL).exists(),
            "config.json tắt mặc định"
        );
        assert!(!profile.join(SKILLS_REL).exists(), "skills tắt mặc định");
        assert!(!profile.join(".gemini/oauth_creds.json").exists());
        assert!(rep.written.contains(&MCP_REL.to_string()));
        assert!(rep.written.contains(&GEMINI_MD_REL.to_string()));
        assert!(rep.notes.iter().any(|n| n.contains("leaky")));
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn seed_is_idempotent_and_never_overwrites_hand_edits() {
        let root = temp_dir("idem");
        let (profile, main) = (root.join("profile"), root.join("main"));
        main_fixture(&main);
        let inherit = InheritFromMain::default();

        seed_profile_home(&profile, &main, &inherit, "/exe/a", 8787).unwrap();
        let mcp_before = std::fs::read(mcp::agy_mcp_config_in_home(&profile)).unwrap();

        // Chạy lại: không đổi file, báo đã có sẵn
        let rep2 = seed_profile_home(&profile, &main, &inherit, "/exe/a", 8787).unwrap();
        assert_eq!(
            std::fs::read(mcp::agy_mcp_config_in_home(&profile)).unwrap(),
            mcp_before
        );
        assert!(!rep2.written.contains(&MCP_REL.to_string()));
        assert!(rep2.kept.contains(&MCP_REL.to_string()));

        // Người dùng sửa tay trong profile, rồi gieo lại với exe/cổng khác: giữ nguyên bản sửa
        let edited = r#"{"mcpServers":{"mine":{"command":"/mine"},"muop-agent":{"command":"/custom/exe","args":["mcp","--debug"]}}}"#;
        write(&mcp::agy_mcp_config_in_home(&profile), edited);
        write(&profile.join(GEMINI_MD_REL), "# sửa tay\n");
        seed_profile_home(&profile, &main, &inherit, "/exe/b", 7777).unwrap();
        seed_profile_home(&profile, &main, &inherit, "/exe/b", 7777).unwrap();
        let after = std::fs::read_to_string(mcp::agy_mcp_config_in_home(&profile)).unwrap();
        assert_eq!(after.trim(), edited);
        assert_eq!(
            std::fs::read_to_string(profile.join(GEMINI_MD_REL)).unwrap(),
            "# sửa tay\n"
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn no_credentials_copied_even_with_all_flags_on() {
        let root = temp_dir("creds");
        let (profile, main) = (root.join("profile"), root.join("main"));
        main_fixture(&main);
        let inherit = InheritFromMain {
            gemini_md: true,
            mcp_config: true,
            config_json: true,
            skills: true,
        };

        seed_profile_home(&profile, &main, &inherit, "/exe", 8787).unwrap();

        let cfg: Value =
            serde_json::from_str(&std::fs::read_to_string(profile.join(CONFIG_JSON_REL)).unwrap())
                .unwrap();
        assert_eq!(cfg["userSettings"]["permissionPreset"], "x");
        assert!(cfg.get("auth").is_none(), "khóa auth phải bị lọc");
        assert!(profile.join(SKILLS_REL).join("demo/SKILL.md").exists());
        assert!(!profile.join(".gemini/oauth_creds.json").exists());

        let everything = all_contents(&profile);
        assert!(
            !everything.contains("SECRET-"),
            "không được lọt token/credential"
        );
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn flags_off_writes_only_muop_agent() {
        let root = temp_dir("off");
        let (profile, main) = (root.join("profile"), root.join("main"));
        main_fixture(&main);
        let inherit = InheritFromMain {
            gemini_md: false,
            mcp_config: false,
            config_json: false,
            skills: false,
        };

        seed_profile_home(&profile, &main, &inherit, "/exe", 8787).unwrap();

        let v = read_mcp(&profile);
        let servers = v["mcpServers"].as_object().unwrap();
        assert_eq!(servers.len(), 1);
        assert!(servers.contains_key(mcp::SERVER_NAME));
        assert!(!profile.join(GEMINI_MD_REL).exists());
        assert!(!profile.join(CONFIG_JSON_REL).exists());
        assert!(!profile.join(SKILLS_REL).exists());
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn inherited_copies_are_one_time_and_not_linked() {
        let root = temp_dir("once");
        let (profile, main) = (root.join("profile"), root.join("main"));
        main_fixture(&main);
        let inherit = InheritFromMain {
            gemini_md: true,
            mcp_config: true,
            config_json: true,
            skills: true,
        };
        seed_profile_home(&profile, &main, &inherit, "/exe", 8787).unwrap();

        // Tài khoản chính đổi sau khi gieo: profile không được theo
        write(&main.join(GEMINI_MD_REL), "# đổi sau\n");
        write(&main.join(SKILLS_REL).join("demo/SKILL.md"), "# đổi sau\n");
        let rep = seed_profile_home(&profile, &main, &inherit, "/exe", 8787).unwrap();

        assert_eq!(
            std::fs::read_to_string(profile.join(GEMINI_MD_REL)).unwrap(),
            "# Quy tắc chung\n"
        );
        assert_eq!(
            std::fs::read_to_string(profile.join(SKILLS_REL).join("demo/SKILL.md")).unwrap(),
            "# skill\n"
        );
        assert!(rep.kept.contains(&GEMINI_MD_REL.to_string()));
        assert!(rep.kept.contains(&SKILLS_REL.to_string()));
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn broken_main_mcp_config_does_not_block_muop_agent() {
        let root = temp_dir("broken-main");
        let (profile, main) = (root.join("profile"), root.join("main"));
        write(&main.join(MCP_REL), "{ hỏng");

        let rep =
            seed_profile_home(&profile, &main, &InheritFromMain::default(), "/exe", 8787).unwrap();

        assert!(read_mcp(&profile)["mcpServers"][mcp::SERVER_NAME].is_object());
        assert!(rep.notes.iter().any(|n| n.contains("Bỏ qua MCP")));
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn refuses_to_seed_into_main_home() {
        let root = temp_dir("same");
        let main = root.join("main");
        std::fs::create_dir_all(&main).unwrap();
        assert!(
            seed_profile_home(&main, &main, &InheritFromMain::default(), "/exe", 8787).is_err()
        );
        assert!(!mcp::agy_mcp_config_in_home(&main).exists());
        let _ = std::fs::remove_dir_all(&root);
    }

    #[cfg(unix)]
    #[test]
    fn symlinks_in_main_home_are_not_followed() {
        let root = temp_dir("symlink");
        let (profile, main) = (root.join("profile"), root.join("main"));
        write(&root.join("outside.txt"), "SECRET-OUTSIDE");
        std::fs::create_dir_all(main.join(".gemini")).unwrap();
        std::os::unix::fs::symlink(root.join("outside.txt"), main.join(GEMINI_MD_REL)).unwrap();

        seed_profile_home(&profile, &main, &InheritFromMain::default(), "/exe", 8787).unwrap();

        assert!(!profile.join(GEMINI_MD_REL).exists());
        assert!(!all_contents(&profile).contains("SECRET-OUTSIDE"));
        let _ = std::fs::remove_dir_all(&root);
    }
}
