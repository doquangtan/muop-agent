//! Bọc lệnh Claude Code và Codex trong sandbox `bwrap` theo tài khoản.
//!
//! Tái dùng [`crate::agy_sandbox::bwrap`] (`BindSpec`, `build_argv`, `build_env`, `bwrap_bin`)
//! với cấu hình riêng theo khuyến nghị spike `S1-claude.md` và `S2-codex.md`:
//! - Không D-Bus/keyring (`use_keyring = false`, `--tmpfs /run/user/<uid>`).
//! - Không kế thừa `AGY_*`, `ANTIGRAVITY_*`, `OPENAI_*`, `CODEX_*`, `ANTHROPIC_*`, `CLAUDE_*`,
//!   `DBUS_*`, `DISPLAY`, `WAYLAND_DISPLAY` từ môi trường host (`inherit_agy_env = false`).
//! - Đặt marker `MUOP_CLI_HOST=1` ở cả `Command::env` lẫn `--setenv` (không bí mật) và đặt
//!   `MUOP_CLI_PROVIDER`, `MUOP_CLI_ACCOUNT` ở `Command::env`. Không truyền token của host.
//! - Đặt `process_group(0)` để dọn cả cây tiến trình con qua `killpg`.
//! - Đọc cờ `share_git`/`share_ssh` theo `(provider, account_id)` từ `infra::store`.
//!
//! ### Quyết định `--die-with-parent` theo vòng đời tiến trình
//! - **Claude chat sống nhiều lượt** ([`spec_for_claude_chat`]): `die_with_parent = false`.
//!   Khớp hành vi hiện tại của tài khoản chính (`systemd-run --user --scope` / `KillMode=process`)
//!   để lượt đang chạy sống qua restart server và được `chat/recovery.rs` nhận lại, đồng thời tránh
//!   `PR_SET_PDEATHSIG` giết tiến trình khi luồng worker tokio thoát.
//! - **Truy vấn ngắn control/auth/login** ([`spec_for_short_query`], [`spec_for_claude_login`]):
//!   `die_with_parent = true` và `chdir = host_home` (không dùng `app_data_dir()` vì bị HOME riêng che).
//! - **Codex `app-server`** ([`spec_for_codex_app_server`]): `die_with_parent = false` theo đặc tả
//!   tiến trình sống dài và tránh `PR_SET_PDEATHSIG` bắn nhầm khi luồng `spawn_blocking` thoát.
//!   *Lưu ý từ spike S2 §6.2*: `inner bwrap` là PID 1 của PID namespace nên bỏ qua `SIGTERM`; khi
//!   dừng `codex app-server` của sandbox, lớp quản lý phiên (XC1) cần gửi `SIGTERM` rồi escalate
//!   `SIGKILL` qua `killpg(pgid, SIGKILL)`.

use super::profile::profile_for;
use super::CliKind;
use crate::agy_sandbox::bwrap::{
    self, build_argv, build_env, bwrap_bin, current_uid, host_uploads_dir, is_safe_overlay_path,
    BindSpec,
};
use crate::agy_sandbox::SandboxProfile;
use std::ffi::OsStr;
use std::path::{Path, PathBuf};
use std::process::Command;

/// Biến môi trường đánh dấu tiến trình CLI do server mở (đặt ở cả `Command::env` lẫn `--setenv`).
pub const CLI_MARK_ENV: &str = "MUOP_CLI_HOST";
/// Biến môi trường ghi provider (`claude-cli` / `codex`) trong `Command::env` (đọc qua `/proc/<pid>/environ`).
pub const CLI_PROVIDER_ENV: &str = "MUOP_CLI_PROVIDER";
/// Biến môi trường ghi `account_id` trong `Command::env` (đọc qua `/proc/<pid>/environ`).
pub const CLI_ACCOUNT_ENV: &str = "MUOP_CLI_ACCOUNT";

/// Cờ `(share_git, share_ssh)` của tài khoản CLI sandbox trong store; thiếu hoặc lỗi DB thì `(false, false)`.
fn account_sharing_flags(kind: CliKind, account_id: &str) -> (bool, bool) {
    match crate::infra::store::get_cli_sandbox_account(kind.provider_key(), account_id) {
        Ok(Some(row)) => (row.share_git, row.share_ssh),
        _ => (false, false),
    }
}

/// Dựng [`BindSpec`] nền cho một CLI (`Claude` hoặc `Codex`) từ môi trường host.
///
/// - `use_keyring = false`, `inherit_agy_env = false`.
/// - Gắn toolchain mặc định dưới `HOME`, `PATH` của server (kèm thư mục chứa binary CLI nếu dò được
///   qua `infra::tools`, theo khuyến nghị S1 §A khi server chạy daemon PATH tối giản), binary MCP
///   `muop-agent-server`, `~/.gitconfig` và thư mục `uploads`.
pub fn base_spec(kind: CliKind, profile: &SandboxProfile, project_dirs: Vec<PathBuf>) -> BindSpec {
    let cli = crate::infra::tools::resolve(kind.binary_name());
    BindSpec {
        die_with_parent: true,
        uid: current_uid(),
        project_dirs,
        agy_bin: None,
        cli_bin: None,
        mcp_server_bin: std::env::current_exe().ok(),
        bind_gitconfig: true,
        extra_ro_binds: Vec::new(),
        extra_env: Vec::new(),
        setenv_markers: Vec::new(),
        inherit_agy_env: false,
        use_keyring: false,
        dbus_session_socket: None,
        uploads_dir: Some(host_uploads_dir()),
        ..BindSpec::default()
    }
    .with_host_tools(profile, cli.as_deref())
}

/// Dựng [`BindSpec`] cho tiến trình Claude Code sống nhiều lượt (chat `stream-json`).
///
/// - `die_with_parent = false` để lượt đang chạy sống qua restart server (giống `systemd-run --scope`
///   / `KillMode=process` ở tài khoản chính) và không bị `PR_SET_PDEATHSIG` giết khi luồng worker thoát.
/// - Gắn đọc-ghi `project_dirs` (mặc định thêm `workspace_root` nếu rỗng) và `cwd` an toàn.
/// - Đặt `CLAUDE_CODE_ENABLE_TODO_TOOLS=1`, `BASH_DEFAULT_TIMEOUT_MS`, `BASH_MAX_TIMEOUT_MS` giống
///   tài khoản chính (`chat/start.rs`, khuyến nghị S1 §B).
pub fn spec_for_claude_chat(
    profile: &SandboxProfile,
    mut project_dirs: Vec<PathBuf>,
    cwd: Option<&Path>,
) -> BindSpec {
    if project_dirs.is_empty() {
        if let Some(ws) = crate::setup::workspace_root() {
            project_dirs.push(ws);
        }
    }
    if let Some(dir) = cwd {
        if is_safe_overlay_path(dir, profile) && !project_dirs.iter().any(|p| dir.starts_with(p)) {
            project_dirs.push(dir.to_path_buf());
        }
    }

    let mut spec = base_spec(CliKind::Claude, profile, project_dirs);
    spec.die_with_parent = false;
    spec.chdir = cwd
        .filter(|c| !c.as_os_str().is_empty() && c.is_absolute())
        .map(Path::to_path_buf)
        .or_else(|| Some(profile.host_home().to_path_buf()));

    let bash_ms = crate::chat::claude_bash_timeout_ms().to_string();
    spec.extra_env
        .push(("CLAUDE_CODE_ENABLE_TODO_TOOLS".to_string(), "1".to_string()));
    spec.extra_env
        .push(("BASH_DEFAULT_TIMEOUT_MS".to_string(), bash_ms.clone()));
    spec.extra_env
        .push(("BASH_MAX_TIMEOUT_MS".to_string(), bash_ms));
    spec
}

/// Dựng [`BindSpec`] cho truy vấn ngắn (control `initialize`/`get_usage`/`get_context_usage`,
/// `claude auth status`, `--help`, kiểm tra phiên bản): bật `--die-with-parent`, `chdir = host_home`
/// (không dùng `app_data_dir()` vì thư mục đó bị HOME riêng che bên trong sandbox — S1 §2).
pub fn spec_for_short_query(kind: CliKind, profile: &SandboxProfile) -> BindSpec {
    let mut spec = base_spec(kind, profile, Vec::new());
    spec.die_with_parent = true;
    spec.chdir = Some(profile.host_home().to_path_buf());
    spec
}

/// Dựng [`BindSpec`] cho luồng đăng nhập PTY `claude auth login` (khuyến nghị S1 §4 & §B):
/// bật `--die-with-parent`, đặt `TERM=xterm-256color` và `BROWSER=echo`, không X11/Wayland/D-Bus.
pub fn spec_for_claude_login(profile: &SandboxProfile) -> BindSpec {
    let mut spec = spec_for_short_query(CliKind::Claude, profile);
    spec.extra_env
        .push(("TERM".to_string(), "xterm-256color".to_string()));
    spec.extra_env
        .push(("BROWSER".to_string(), "echo".to_string()));
    spec
}

/// Dựng [`BindSpec`] cho tiến trình dài hạn `codex app-server` của tài khoản sandbox.
///
/// - `die_with_parent = false` (tránh `PR_SET_PDEATHSIG` bắn nhầm khi luồng `spawn_blocking` thoát;
///   lớp quản lý phiên XC1 cần escalate `SIGTERM` → `SIGKILL` qua `killpg` theo phát hiện S2 §6.2).
/// - `use_keyring = false`, không `--unshare-net` (cần callback `127.0.0.1:1455` và MCP `127.0.0.1:8787`).
pub fn spec_for_codex_app_server(
    profile: &SandboxProfile,
    mut project_dirs: Vec<PathBuf>,
) -> BindSpec {
    if project_dirs.is_empty() {
        if let Some(ws) = crate::setup::workspace_root() {
            project_dirs.push(ws);
        }
    }
    let mut spec = base_spec(CliKind::Codex, profile, project_dirs);
    spec.die_with_parent = false;
    spec.chdir = Some(profile.host_home().to_path_buf());
    spec
}

fn upsert_pair(list: &mut Vec<(String, String)>, key: &str, value: &str) {
    if let Some((_, v)) = list.iter_mut().find(|(k, _)| k == key) {
        *v = value.to_string();
    } else {
        list.push((key.to_string(), value.to_string()));
    }
}

/// Hàm thuần chuẩn bị `(effective_program, effective_spec)` trước khi dựng `argv`/`env` cho `bwrap`.
///
/// - Ép tắt keyring/D-Bus (`use_keyring = false`, `dbus_session_socket = None`) và `inherit_agy_env = false`.
/// - Gắn marker `MUOP_CLI_HOST=1` vào cả `extra_env` (`Command::env`) lẫn `setenv_markers` (`--setenv`),
///   cùng `MUOP_CLI_PROVIDER` và `MUOP_CLI_ACCOUNT` vào `extra_env`.
/// - **Codex** (S2 §0 & §9.1): `canonicalize` binary (nếu tồn tại trên đĩa) để tránh symlink hai tầng
///   đi qua `~/.codex/packages/standalone/current` bị HOME riêng che; bind trực tiếp binary thật bằng
///   `cli_bin` (`--ro-bind`) và trả binary thật làm `effective_program`.
/// - **Claude** (S1 §1 & §A): bind `program` bằng `cli_bin` (`--ro-bind`), thêm đích `canonicalize`
///   vào `extra_ro_binds` nếu là symlink (ví dụ `~/.local/bin/claude -> ~/.local/share/claude/versions/<v>`),
///   và bảo đảm `program.parent()` nằm trong `path_dirs` (và `extra_ro_binds` nếu nằm dưới `host_home`).
pub fn prepare_cli_spec(
    kind: CliKind,
    profile: &SandboxProfile,
    program: &Path,
    spec: &BindSpec,
) -> (PathBuf, BindSpec) {
    let mut effective = spec.clone();
    effective.use_keyring = false;
    effective.dbus_session_socket = None;
    effective.inherit_agy_env = false;
    if effective.uid.is_none() {
        effective.uid = current_uid();
    }
    if effective.uploads_dir.is_none() {
        effective.uploads_dir = Some(host_uploads_dir());
    }
    if effective.chdir.is_none() {
        effective.chdir = Some(profile.host_home().to_path_buf());
    }

    let effective_program = match kind {
        CliKind::Codex => {
            if program.is_absolute() {
                let real = std::fs::canonicalize(program).unwrap_or_else(|_| program.to_path_buf());
                effective.cli_bin = Some(real.clone());
                real
            } else {
                program.to_path_buf()
            }
        }
        CliKind::Claude => {
            if program.is_absolute() {
                effective.cli_bin = Some(program.to_path_buf());
                if let Ok(real) = std::fs::canonicalize(program) {
                    if real != program
                        && !effective.ro_binds.contains(&real)
                        && !effective.extra_ro_binds.contains(&real)
                    {
                        effective.extra_ro_binds.push(real);
                    }
                }
                if let Some(parent) = program.parent() {
                    if parent.is_absolute() && !parent.as_os_str().is_empty() {
                        if !effective.path_dirs.iter().any(|d| d == parent) {
                            effective.path_dirs.insert(0, parent.to_path_buf());
                        }
                        let host_home = profile.host_home();
                        let covered = effective
                            .ro_binds
                            .iter()
                            .chain(effective.extra_ro_binds.iter())
                            .chain(effective.extra_rw_binds.iter())
                            .any(|existing| parent.starts_with(existing));
                        if bwrap::safe_home_tool(parent, host_home) && !covered {
                            effective.extra_ro_binds.push(parent.to_path_buf());
                        }
                    }
                }
            }
            program.to_path_buf()
        }
    };

    // Marker không bí mật: đặt ở cả Command::env và --setenv (theo yêu cầu N1 và spike S1)
    upsert_pair(&mut effective.setenv_markers, CLI_MARK_ENV, "1");
    upsert_pair(&mut effective.extra_env, CLI_MARK_ENV, "1");
    upsert_pair(
        &mut effective.extra_env,
        CLI_PROVIDER_ENV,
        kind.provider_key(),
    );
    upsert_pair(&mut effective.extra_env, CLI_ACCOUNT_ENV, profile.id());

    (effective_program, effective)
}

/// Dựng `std::process::Command` bọc `bwrap` cho một [`SandboxProfile`] và `host_env` chỉ định
/// (không đụng DB hay thư mục toàn cục, dùng được trực tiếp trong test đơn vị/tích hợp).
#[cfg(target_os = "linux")]
pub fn wrap_cli_command_for_profile<S, I>(
    kind: CliKind,
    profile: &SandboxProfile,
    program: impl AsRef<OsStr>,
    args: I,
    spec: &BindSpec,
    host_env: &[(String, String)],
) -> Result<Command, String>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    use std::os::unix::process::CommandExt;

    let program_os = program.as_ref();
    if program_os.is_empty() {
        return Err("Lệnh cần chạy trong sandbox không được để trống".to_string());
    }
    let bwrap = bwrap_bin()?;
    let (effective_program, effective_spec) =
        prepare_cli_spec(kind, profile, Path::new(program_os), spec);
    let argv = build_argv(profile, &effective_spec);
    let env_map = build_env(
        profile,
        &effective_spec,
        host_env,
        std::iter::empty::<(&str, &str)>(),
    );

    let mut cmd = Command::new(&bwrap);
    cmd.env_clear();
    cmd.envs(env_map);
    cmd.args(&argv);
    cmd.arg("--");
    cmd.arg(&effective_program);
    cmd.args(args);
    // Nhóm tiến trình riêng (pgid = pid của bwrap ngoài) để dừng sạch cả cây con bằng killpg
    cmd.process_group(0);
    Ok(cmd)
}

#[cfg(not(target_os = "linux"))]
pub fn wrap_cli_command_for_profile<S, I>(
    _kind: CliKind,
    _profile: &SandboxProfile,
    _program: impl AsRef<OsStr>,
    _args: I,
    _spec: &BindSpec,
    _host_env: &[(String, String)],
) -> Result<Command, String>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    Err(crate::agy_sandbox::LINUX_ONLY_ERR.to_string())
}

/// Bọc lệnh Claude Code / Codex trong `bwrap` cho tài khoản `account_id`, trả [`std::process::Command`].
///
/// Tự tạo/đảm bảo quyền `0700` cho thư mục profile, đọc cờ `share_git`/`share_ssh` từ `infra::store`
/// theo `(kind.provider_key(), account_id)` và áp dụng `apply_sharing`, đặt `env_clear()` +
/// `build_env`, marker `MUOP_CLI_HOST=1` ở cả `Command::env` và `--setenv`, và `process_group(0)`.
#[cfg(target_os = "linux")]
pub fn wrap_cli_command<S, I>(
    kind: CliKind,
    account_id: &str,
    program: impl AsRef<OsStr>,
    args: I,
    spec: &BindSpec,
) -> Result<Command, String>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    let profile = profile_for(kind, account_id)?;
    profile.ensure_dirs()?;
    let mut effective_spec = spec.clone();
    let (share_git, share_ssh) = account_sharing_flags(kind, account_id);
    effective_spec.apply_sharing(
        share_git,
        share_ssh,
        std::env::var_os("SSH_AUTH_SOCK").map(PathBuf::from),
    );
    let host_env: Vec<(String, String)> = std::env::vars().collect();
    wrap_cli_command_for_profile(kind, &profile, program, args, &effective_spec, &host_env)
}

#[cfg(not(target_os = "linux"))]
pub fn wrap_cli_command<S, I>(
    _kind: CliKind,
    _account_id: &str,
    _program: impl AsRef<OsStr>,
    _args: I,
    _spec: &BindSpec,
) -> Result<Command, String>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    Err(crate::agy_sandbox::LINUX_ONLY_ERR.to_string())
}

/// Phiên bản bất đồng bộ trả [`tokio::process::Command`] từ [`wrap_cli_command`]
/// (giữ nguyên toàn bộ `argv`, `env_clear`, `envs` và `process_group(0)`).
pub fn wrap_cli_command_tokio<S, I>(
    kind: CliKind,
    account_id: &str,
    program: impl AsRef<OsStr>,
    args: I,
    spec: &BindSpec,
) -> Result<tokio::process::Command, String>
where
    I: IntoIterator<Item = S>,
    S: AsRef<OsStr>,
{
    let std_cmd = wrap_cli_command(kind, account_id, program, args, spec)?;
    Ok(tokio::process::Command::from(std_cmd))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cli_sandbox::profile::profile_with_base_dir;

    fn test_profile(kind: CliKind) -> SandboxProfile {
        profile_with_base_dir(
            kind,
            "sb-0123456789ab",
            Path::new("/home/tester/.local/share/muop-agent"),
            PathBuf::from("/home/tester"),
        )
        .expect("profile hợp lệ")
    }

    fn find_seq(argv: &[String], needle: &[&str]) -> Option<usize> {
        argv.windows(needle.len())
            .position(|w| w.iter().zip(needle.iter()).all(|(a, b)| a == b))
    }

    #[test]
    fn claude_chat_argv_and_env_isolate_home_no_net_unshare_no_dbus_and_keep_markers() {
        let profile = test_profile(CliKind::Claude);
        let project = PathBuf::from("/home/tester/work/repo");
        let mut spec = spec_for_claude_chat(&profile, vec![project.clone()], Some(&project));
        spec.uid = Some(1000);

        let (eff_prog, eff_spec) = prepare_cli_spec(
            CliKind::Claude,
            &profile,
            Path::new("/home/tester/.nvm/versions/node/v22/bin/claude"),
            &spec,
        );
        assert_eq!(
            eff_prog,
            PathBuf::from("/home/tester/.nvm/versions/node/v22/bin/claude")
        );
        // Tiến trình Claude chat nhiều lượt không bật --die-with-parent
        assert!(!eff_spec.die_with_parent);
        assert!(!eff_spec.use_keyring);
        assert!(eff_spec.dbus_session_socket.is_none());

        let argv = build_argv(&profile, &eff_spec);
        let home_src = profile.home_dir().to_string_lossy().into_owned();
        assert!(find_seq(&argv, &["--bind", &home_src, "/home/tester"]).is_some());
        assert!(find_seq(&argv, &["--tmpfs", "/run/user/1000"]).is_some());
        assert!(find_seq(
            &argv,
            &["--bind", "/home/tester/work/repo", "/home/tester/work/repo"]
        )
        .is_some());
        assert!(find_seq(
            &argv,
            &[
                "--ro-bind",
                "/home/tester/.nvm/versions/node/v22/bin/claude",
                "/home/tester/.nvm/versions/node/v22/bin/claude"
            ]
        )
        .is_some());
        assert!(find_seq(&argv, &["--setenv", "HOME", "/home/tester"]).is_some());
        assert!(find_seq(&argv, &["--setenv", "MUOP_CLI_HOST", "1"]).is_some());
        assert!(!argv.iter().any(|a| a == "--die-with-parent"));
        assert!(!argv.iter().any(|a| a == "--unshare-net"));
        assert!(!argv.iter().any(|a| a == "--new-session"));
        assert!(!argv.iter().any(|a| a.contains("/run/user/1000/bus")));

        let env = build_env(&profile, &eff_spec, &[], std::iter::empty::<(&str, &str)>());
        assert_eq!(env.get("HOME").map(String::as_str), Some("/home/tester"));
        assert_eq!(env.get(CLI_MARK_ENV).map(String::as_str), Some("1"));
        assert_eq!(
            env.get(CLI_PROVIDER_ENV).map(String::as_str),
            Some("claude-cli")
        );
        assert_eq!(
            env.get(CLI_ACCOUNT_ENV).map(String::as_str),
            Some("sb-0123456789ab")
        );
        assert_eq!(
            env.get("CLAUDE_CODE_ENABLE_TODO_TOOLS").map(String::as_str),
            Some("1")
        );
        assert!(env.contains_key("BASH_DEFAULT_TIMEOUT_MS"));
        assert!(env.contains_key("BASH_MAX_TIMEOUT_MS"));
        assert!(env
            .get("PATH")
            .is_some_and(|p| !p.contains("/home/tester/.nvm/versions/node/v22/bin")));
    }

    #[test]
    fn claude_symlink_binary_binds_canonical_target_and_parent_dir() {
        let base = std::env::temp_dir().join(format!(
            "muop-cli-claude-sym-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        let host_home = base.join("host_home");
        let bin_dir = host_home.join(".local/bin");
        let target_dir = host_home.join(".local/share/claude/versions");
        std::fs::create_dir_all(&bin_dir).unwrap();
        std::fs::create_dir_all(&target_dir).unwrap();
        let real_bin = target_dir.join("2.1.327");
        std::fs::write(&real_bin, b"elf").unwrap();
        let sym_bin = bin_dir.join("claude");
        std::os::unix::fs::symlink(&real_bin, &sym_bin).unwrap();

        let real_home = std::fs::canonicalize(&host_home).unwrap();
        let real_target = std::fs::canonicalize(&real_bin).unwrap();
        let sym_in_real_home = real_home.join(".local/bin/claude");
        let profile =
            profile_with_base_dir(CliKind::Claude, "sb-abcdef012345", &base, real_home.clone())
                .unwrap();

        let spec = BindSpec {
            uid: Some(1000),
            use_keyring: false,
            inherit_agy_env: false,
            ..BindSpec::default()
        };
        let (eff_prog, eff_spec) =
            prepare_cli_spec(CliKind::Claude, &profile, &sym_in_real_home, &spec);
        assert_eq!(eff_prog, sym_in_real_home);
        let argv = build_argv(&profile, &eff_spec);
        let sym_s = sym_in_real_home.to_string_lossy().into_owned();
        let real_s = real_target.to_string_lossy().into_owned();
        let bin_dir_s = real_home.join(".local/bin").to_string_lossy().into_owned();
        assert!(find_seq(&argv, &["--ro-bind", &sym_s, &sym_s]).is_some());
        assert!(find_seq(&argv, &["--ro-bind-try", &real_s, &real_s]).is_some());
        assert!(find_seq(&argv, &["--ro-bind-try", &bin_dir_s, &bin_dir_s]).is_some());

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn all_cli_specs_share_toolchain_rw_without_read_only_node_overlay() {
        let base = std::env::temp_dir().join(format!("muop-cli-tools-{}", uuid::Uuid::new_v4()));
        let home = base.join("home");
        let bin = home.join(".nvm/versions/node/v22/bin");
        std::fs::create_dir_all(&bin).unwrap();
        let claude =
            profile_with_base_dir(CliKind::Claude, "sb-abcdef012345", &base, home.clone()).unwrap();
        let codex =
            profile_with_base_dir(CliKind::Codex, "sb-abcdef012345", &base, home.clone()).unwrap();
        let project = vec![base.join("project")];
        for (profile, spec) in [
            (
                &claude,
                spec_for_claude_chat(&claude, project.clone(), None),
            ),
            (&claude, spec_for_short_query(CliKind::Claude, &claude)),
            (&codex, spec_for_codex_app_server(&codex, project)),
        ] {
            let spec = if profile.root_dir() == claude.root_dir() {
                prepare_cli_spec(CliKind::Claude, profile, &bin.join("claude"), &spec).1
            } else {
                spec
            };
            let argv = build_argv(profile, &spec);
            let nvm = home.join(".nvm");
            let root = nvm.to_str().unwrap();
            assert!(find_seq(&argv, &["--bind-try", root, root]).is_some());
            for path in [&nvm, &bin] {
                let dir = path.to_str().unwrap();
                assert!(find_seq(&argv, &["--ro-bind-try", dir, dir]).is_none());
            }
            let host = [
                ("NVM_DIR".to_string(), root.to_string()),
                ("GITHUB_TOKEN".into(), "private".into()),
            ];
            let env = build_env(profile, &spec, &host, std::iter::empty::<(&str, &str)>());
            assert_eq!(env["NVM_DIR"], root);
            assert!(!env.contains_key("GITHUB_TOKEN"));
        }
        std::fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn short_query_and_claude_login_specs_set_die_with_parent_and_safe_chdir() {
        let profile = test_profile(CliKind::Claude);
        let short = spec_for_short_query(CliKind::Claude, &profile);
        assert!(short.die_with_parent);
        assert_eq!(short.chdir.as_deref(), Some(profile.host_home()));
        assert!(!short.use_keyring);

        let login = spec_for_claude_login(&profile);
        assert!(login.die_with_parent);
        assert_eq!(login.chdir.as_deref(), Some(profile.host_home()));
        assert!(login.x11.is_none());
        assert!(login.wayland.is_none());
        let env = build_env(&profile, &login, &[], std::iter::empty::<(&str, &str)>());
        assert_eq!(env.get("TERM").map(String::as_str), Some("xterm-256color"));
        assert_eq!(env.get("BROWSER").map(String::as_str), Some("echo"));
    }

    #[test]
    fn codex_app_server_canonicalizes_two_level_symlink_and_omits_die_with_parent() {
        let base = std::env::temp_dir().join(format!(
            "muop-cli-codex-sym-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        let host_home = base.join("host_home");
        let local_bin = host_home.join(".local/bin");
        let release_bin_dir = host_home.join(".codex/packages/standalone/releases/0.179.0/bin");
        std::fs::create_dir_all(&local_bin).unwrap();
        std::fs::create_dir_all(&release_bin_dir).unwrap();
        let release_bin = release_bin_dir.join("codex");
        std::fs::write(&release_bin, b"elf").unwrap();
        // Mô phỏng symlink 2 tầng qua ~/.codex/packages/standalone/current (như spike S2 §0)
        let current_link = host_home.join(".codex/packages/standalone/current");
        std::os::unix::fs::symlink(
            host_home.join(".codex/packages/standalone/releases/0.179.0"),
            &current_link,
        )
        .unwrap();
        let codex_link = local_bin.join("codex");
        std::os::unix::fs::symlink(current_link.join("bin/codex"), &codex_link).unwrap();

        let real_home = std::fs::canonicalize(&host_home).unwrap();
        let real_codex = std::fs::canonicalize(&release_bin).unwrap();
        let profile =
            profile_with_base_dir(CliKind::Codex, "sb-fedcba987654", &base, real_home.clone())
                .unwrap();

        let mut spec = spec_for_codex_app_server(&profile, vec![base.join("proj")]);
        spec.uid = Some(1000);
        let (eff_prog, eff_spec) = prepare_cli_spec(CliKind::Codex, &profile, &codex_link, &spec);

        // Chương trình chạy và đường dẫn --ro-bind phải là binary thật sau canonicalize
        assert_eq!(eff_prog, real_codex);
        assert!(!eff_spec.die_with_parent);
        assert!(!eff_spec.use_keyring);

        let argv = build_argv(&profile, &eff_spec);
        let real_s = real_codex.to_string_lossy().into_owned();
        let home_src = profile.home_dir().to_string_lossy().into_owned();
        let home_dst = real_home.to_string_lossy().into_owned();
        assert!(find_seq(&argv, &["--bind", &home_src, &home_dst]).is_some());
        assert!(find_seq(&argv, &["--tmpfs", "/run/user/1000"]).is_some());
        assert!(find_seq(&argv, &["--ro-bind", &real_s, &real_s]).is_some());
        assert!(find_seq(&argv, &["--setenv", "MUOP_CLI_HOST", "1"]).is_some());
        assert!(!argv.iter().any(|a| a == "--die-with-parent"));
        assert!(!argv.iter().any(|a| a == "--unshare-net"));
        assert!(!argv.iter().any(|a| a.contains("/run/user/1000/bus")));

        let env = build_env(&profile, &eff_spec, &[], std::iter::empty::<(&str, &str)>());
        assert_eq!(env.get(CLI_MARK_ENV).map(String::as_str), Some("1"));
        assert_eq!(env.get(CLI_PROVIDER_ENV).map(String::as_str), Some("codex"));
        assert_eq!(
            env.get(CLI_ACCOUNT_ENV).map(String::as_str),
            Some("sb-fedcba987654")
        );

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn env_blocks_host_leaks_and_secrets_never_appear_in_argv() {
        let profile = test_profile(CliKind::Codex);
        let mut spec = spec_for_codex_app_server(&profile, Vec::new());
        spec.uid = Some(1000);
        // Chặn cả biến bí mật được thêm nhầm vào extra_env.
        spec.extra_env
            .push(("OPENAI_API_KEY".into(), "sk-live-super-secret-999".into()));
        spec.extra_env
            .push(("ANTHROPIC_API_KEY".into(), "sk-ant-secret-888".into()));

        let (_, eff_spec) =
            prepare_cli_spec(CliKind::Codex, &profile, Path::new("/usr/bin/codex"), &spec);

        let host_env = vec![
            (
                "DBUS_SESSION_BUS_ADDRESS".into(),
                "unix:path=/run/user/1000/bus".into(),
            ),
            ("DISPLAY".into(), ":0".into()),
            ("WAYLAND_DISPLAY".into(), "wayland-0".into()),
            ("XAUTHORITY".into(), "/run/user/1000/Xauth".into()),
            ("XDG_SESSION_TYPE".into(), "wayland".into()),
            ("MUOP_AGY_HOST".into(), "1".into()),
            ("AGY_ENABLE_HUB".into(), "1".into()),
            ("ANTIGRAVITY_SERVER_CSRF_TOKEN".into(), "csrf-host".into()),
            ("CODEX_HOME".into(), "/home/tester/.codex-host".into()),
            ("CLAUDE_CODE_OAUTH_TOKEN".into(), "claude-host-tok".into()),
            ("AWS_SECRET_ACCESS_KEY".into(), "aws-host-secret".into()),
            ("LANG".into(), "vi_VN.UTF-8".into()),
        ];

        let argv = build_argv(&profile, &eff_spec);
        for secret in [
            "sk-live-super-secret-999",
            "sk-ant-secret-888",
            "csrf-host",
            "claude-host-tok",
            "aws-host-secret",
        ] {
            assert!(
                !argv.iter().any(|a| a.contains(secret)),
                "bí mật rò lên argv: {secret}"
            );
        }

        let env = build_env(
            &profile,
            &eff_spec,
            &host_env,
            std::iter::empty::<(&str, &str)>(),
        );
        assert_eq!(env.get("LANG").map(String::as_str), Some("vi_VN.UTF-8"));
        assert_eq!(env.get(CLI_MARK_ENV).map(String::as_str), Some("1"));
        assert!(!env.contains_key("OPENAI_API_KEY"));
        assert!(!env.contains_key("ANTHROPIC_API_KEY"));
        for leaked in [
            "DBUS_SESSION_BUS_ADDRESS",
            "DISPLAY",
            "WAYLAND_DISPLAY",
            "XAUTHORITY",
            "XDG_SESSION_TYPE",
            "MUOP_AGY_HOST",
            "AGY_ENABLE_HUB",
            "ANTIGRAVITY_SERVER_CSRF_TOKEN",
            "CODEX_HOME",
            "CLAUDE_CODE_OAUTH_TOKEN",
            "AWS_SECRET_ACCESS_KEY",
        ] {
            assert!(
                !env.contains_key(leaked),
                "biến host bị rò vào sandbox: {leaked}"
            );
        }
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn integration_wrap_cli_command_isolates_home_sets_marker_and_process_group() {
        if bwrap_bin().is_err() {
            eprintln!("bỏ qua test tích hợp: không có bwrap trên máy");
            return;
        }
        let tmp = std::env::temp_dir().join(format!(
            "muop-cli-wrap-it-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        let project = tmp.join("project");
        std::fs::create_dir_all(&project).unwrap();
        let host_home = crate::infra::paths::home_dir();
        let profile =
            profile_with_base_dir(CliKind::Claude, "sb-998877665544", &tmp, host_home.clone())
                .unwrap();
        profile.ensure_dirs().unwrap();

        let uid = current_uid().unwrap();
        let spec = BindSpec {
            die_with_parent: true,
            uid: Some(uid),
            project_dirs: vec![project.clone()],
            bind_gitconfig: false,
            use_keyring: false,
            inherit_agy_env: false,
            chdir: Some(project.clone()),
            extra_env: vec![("TEST_SECRET_TOK".into(), "tok-hidden-42".into())],
            ..BindSpec::default()
        };

        let script = format!(
            concat!(
                "set -eu\n",
                "printf '%s' \"$HOME\" > \"$HOME/seen-home.txt\"\n",
                "if [ -e '/run/user/{uid}/bus' ]; then echo 'DBUS_LEAKED'; exit 9; fi\n",
                "printf '%s|%s|%s|%s|%s' ",
                "\"${{MUOP_CLI_HOST:-}}\" ",
                "\"${{MUOP_CLI_PROVIDER:-}}\" ",
                "\"${{MUOP_CLI_ACCOUNT:-}}\" ",
                "\"${{TEST_SECRET_TOK:-}}\" ",
                "\"${{LEAKED_HOST_VAR:-}}\"\n",
            ),
            uid = uid,
        );
        let host_env = vec![
            ("LEAKED_HOST_VAR".into(), "should-not-pass".into()),
            (
                "DBUS_SESSION_BUS_ADDRESS".into(),
                format!("unix:path=/run/user/{uid}/bus"),
            ),
        ];

        let mut cmd = wrap_cli_command_for_profile(
            CliKind::Claude,
            &profile,
            "/bin/sh",
            ["-c", script.as_str()],
            &spec,
            &host_env,
        )
        .expect("dựng lệnh bwrap");

        let argv: Vec<String> = cmd
            .get_args()
            .map(|a| a.to_string_lossy().into_owned())
            .collect();
        assert!(find_seq(&argv, &["--setenv", "MUOP_CLI_HOST", "1"]).is_some());
        assert!(!argv.iter().any(|a| a.contains("tok-hidden-42")));
        assert!(cmd
            .get_envs()
            .any(|(k, v)| k == "MUOP_CLI_HOST" && v == Some(OsStr::new("1"))));
        assert!(cmd.get_envs().all(|(k, _)| k != "LEAKED_HOST_VAR"));

        // Kiểm chứng process_group(0) thực tế trên tiến trình con
        let child = cmd
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .spawn()
            .expect("spawn bwrap");
        let child_pid = child.id() as libc::pid_t;
        // SAFETY: getpgid chỉ truy vấn pgid của tiến trình con vừa spawn.
        let pgid = unsafe { libc::getpgid(child_pid) };
        let output = child.wait_with_output().expect("đợi bwrap");
        assert!(
            output.status.success(),
            "bwrap lỗi: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        // Nếu tiến trình còn sống lúc gọi getpgid thì pgid phải bằng chính pid của nó
        if pgid > 0 {
            assert_eq!(pgid, child_pid, "process_group(0) phải đặt pgid == pid");
        }
        assert_eq!(
            String::from_utf8_lossy(&output.stdout),
            "1|claude-cli|sb-998877665544||"
        );
        let seen_home = std::fs::read_to_string(profile.home_dir().join("seen-home.txt")).unwrap();
        assert_eq!(seen_home, host_home.to_string_lossy());

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
