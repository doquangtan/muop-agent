//! Các thao tác desktop chỉ nhận dữ liệu. Không chạy trực tiếp Exec của tệp
//! desktop, không dùng tên chương trình hay phương thức D-Bus do client gửi.

use crate::infra::{paths, tools};
use serde::Serialize;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;
use tokio::io::AsyncReadExt;
use tokio::process::{Child, Command};
use tokio::time::timeout;
use zbus::zvariant::OwnedValue;

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LaunchResult {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pid: Option<u32>,
}

#[derive(Debug)]
struct DesktopFile {
    id: String,
    name: String,
    path: PathBuf,
}

fn desktop_name(contents: &str) -> Option<String> {
    let mut name = None;
    let mut application = false;
    for line in contents
        .lines()
        .map(str::trim)
        .skip_while(|line| *line != "[Desktop Entry]")
        .skip(1)
        .take_while(|line| !line.starts_with('['))
    {
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        match (key.trim(), value.trim()) {
            ("Hidden", "true") => return None,
            ("Type", "Application") => application = true,
            ("Name", value) if !value.is_empty() => name = Some(value.to_owned()),
            _ => {}
        }
    }
    name.filter(|_| application)
}

fn desktop_files() -> Vec<DesktopFile> {
    use std::{env, fs};
    let home = env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .unwrap_or_else(|| paths::home_dir().join(".local/share"));
    // Giá trị mặc định của XDG Base Directory khi phiên không đặt XDG_DATA_DIRS.
    let dirs = env::var_os("XDG_DATA_DIRS")
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "/usr/local/share:/usr/share".into());
    let mut seen = HashSet::new();
    let mut files = Vec::new();
    for base in std::iter::once(home)
        .chain(env::split_paths(&dirs))
        .filter(|p| p.is_absolute())
    {
        let root = base.join("applications");
        let mut pending = vec![root.clone()];
        while let Some(dir) = pending.pop() {
            let Ok(entries) = fs::read_dir(dir) else {
                continue;
            };
            for entry in entries.flatten() {
                let path = entry.path();
                if entry.file_type().is_ok_and(|t| t.is_dir()) {
                    pending.push(path);
                    continue;
                }
                if path.extension().is_none_or(|ext| ext != "desktop") || !path.is_file() {
                    continue;
                }
                let Some(relative) = path.strip_prefix(&root).ok().and_then(Path::to_str) else {
                    continue;
                };
                let id = relative.replace('/', "-");
                // Tệp Hidden trong thư mục ưu tiên cũng che bản cùng ID ở dưới.
                if !seen.insert(id.clone()) {
                    continue;
                }
                if let Some(name) = fs::read_to_string(&path)
                    .ok()
                    .and_then(|s| desktop_name(&s))
                {
                    files.push(DesktopFile { id, name, path });
                }
            }
        }
    }
    files
}

fn distance(a: &str, b: &str) -> usize {
    if b.contains(a) {
        return 0;
    }
    let mut row: Vec<_> = (0..=b.chars().count()).collect();
    for (i, x) in a.chars().enumerate() {
        let mut previous = row[0];
        row[0] = i + 1;
        for (j, y) in b.chars().enumerate() {
            let next = (row[j].min(row[j + 1]) + 1).min(previous + usize::from(x != y));
            previous = std::mem::replace(&mut row[j + 1], next);
        }
    }
    row[row.len() - 1]
}

fn choose_desktop<'a>(query: &str, files: &'a [DesktopFile]) -> Result<&'a DesktopFile, String> {
    let key = query.to_lowercase();
    let stem = key.strip_suffix(".desktop").unwrap_or(&key);
    let id = format!("{stem}.desktop");
    if let Some(found) = files
        .iter()
        .find(|f| f.id.to_lowercase() == id)
        .or_else(|| files.iter().find(|f| f.name.to_lowercase() == key))
    {
        return Ok(found);
    }
    let mut suggestions: Vec<_> = files
        .iter()
        .map(|f| {
            let score = distance(stem, &f.name.to_lowercase()).min(distance(
                stem,
                &f.id.trim_end_matches(".desktop").to_lowercase(),
            ));
            (score, f.id.as_str())
        })
        .collect();
    suggestions.sort_unstable();
    let ids = suggestions
        .iter()
        .take(5)
        .map(|(_, id)| *id)
        .collect::<Vec<_>>();
    if ids.is_empty() {
        Err("Không tìm thấy ứng dụng nào trong thư mục XDG.".into())
    } else {
        Err(format!(
            "Không tìm thấy ứng dụng “{query}”. Gợi ý: {}",
            ids.join(", ")
        ))
    }
}

fn validate_launch(query: &str, args: &[String]) -> Result<(), String> {
    if query.trim().is_empty()
        || query.len() > 255
        || query.contains('/')
        || query.contains(char::is_control)
    {
        return Err("Cần tên hoặc ID ứng dụng desktop hợp lệ.".into());
    }
    if args
        .iter()
        .any(|s| s.starts_with('-') || s.contains(char::is_control))
    {
        return Err("Đối số mở ứng dụng không được là cờ lệnh hoặc chứa ký tự điều khiển.".into());
    }
    Ok(())
}

async fn run_opener(mut command: Command) -> Result<(), String> {
    // Ứng dụng có thể kế thừa các descriptor và sống lâu hơn launcher.
    let status = timeout(
        Duration::from_secs(15),
        command
            .kill_on_drop(true)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status(),
    )
    .await
    .map_err(|_| "Quá thời gian chờ mở ứng dụng.")?
    .map_err(|e| format!("Không chạy được trình mở ứng dụng: {e}"))?;
    if !status.success() {
        return Err(format!("Không mở được ứng dụng ({status})."));
    }
    Ok(())
}

pub async fn launch(id_or_name: &str, args: &[String]) -> Result<LaunchResult, String> {
    validate_launch(id_or_name, args)?;
    let query = id_or_name.trim().to_owned();
    let mut command = tokio::task::spawn_blocking(move || {
        if crate::infra::platform::IS_MACOS {
            // macOS không có tệp .desktop; `open -g -a` mở app mà không kéo ra trước.
            let mut cmd = Command::new(tools::require("open")?);
            cmd.arg("-g").arg("-a").arg(&query);
            return Ok::<_, String>(cmd);
        }
        let files = desktop_files();
        let file = choose_desktop(&query, &files)?;
        if let Some(gio) = tools::resolve("gio") {
            let mut cmd = Command::new(gio);
            cmd.arg("launch").arg(&file.path);
            Ok::<_, String>(cmd)
        } else {
            let mut cmd = Command::new(tools::require("gtk-launch")?);
            cmd.arg("--").arg(&file.id);
            Ok(cmd)
        }
    })
    .await
    .map_err(|e| format!("Không tra được ứng dụng: {e}"))??;
    if crate::infra::platform::IS_MACOS && !args.is_empty() {
        command.arg("--args");
    }
    command.args(args);
    run_opener(command).await?;
    // PID của gio/gtk-launch không phải PID của ứng dụng.
    Ok(LaunchResult { pid: None })
}

fn validate_target(target: &str, exists: impl FnOnce(&Path) -> bool) -> Result<(), String> {
    if target.contains(char::is_control) || target.is_empty() {
        return Err("Đích mở trống hoặc chứa ký tự điều khiển.".into());
    }
    let path = Path::new(target);
    if path.is_absolute() {
        return if exists(path) {
            Ok(())
        } else {
            Err("Đường dẫn không tồn tại.".into())
        };
    }
    let valid = reqwest::Url::parse(target).is_ok_and(|url| {
        let Some((scheme, rest)) = target.split_once(':') else {
            return false;
        };
        if !scheme.eq_ignore_ascii_case(url.scheme()) || rest.trim().is_empty() {
            return false;
        }
        match url.scheme() {
            "http" | "https" => {
                rest.strip_prefix("//")
                    .is_some_and(|s| !s.starts_with(['/', '\\']))
                    && url.has_host()
            }
            "file" => rest.starts_with("//") && rest.len() > 2,
            "mailto" => true,
            _ => false,
        }
    });
    if valid {
        Ok(())
    } else {
        Err("Chỉ mở URL http(s)://, file://, mailto: hoặc đường dẫn tuyệt đối tồn tại.".into())
    }
}

pub async fn open(target: &str) -> Result<(), String> {
    let target = target.to_owned();
    let command = tokio::task::spawn_blocking(move || {
        validate_target(&target, Path::exists)?;
        let mut cmd = if crate::infra::platform::IS_MACOS {
            let mut cmd = Command::new(tools::require("open")?);
            cmd.arg("-g");
            cmd
        } else if let Some(gio) = tools::resolve("gio") {
            let mut cmd = Command::new(gio);
            cmd.arg("open");
            cmd
        } else {
            Command::new(tools::require("xdg-open")?)
        };
        cmd.arg(target);
        Ok::<_, String>(cmd)
    })
    .await
    .map_err(|e| format!("Không kiểm tra được đích mở: {e}"))??;
    run_opener(command).await
}

fn notification_args(title: &str, body: &str, urgency: &str) -> Result<[String; 4], String> {
    if !matches!(urgency, "low" | "normal" | "critical") {
        return Err("Mức thông báo phải là low, normal hoặc critical.".into());
    }
    if title.trim().is_empty() || title.contains('\0') || body.contains('\0') {
        return Err("Thông báo thiếu tiêu đề hoặc chứa ký tự NUL.".into());
    }
    Ok([
        format!("--urgency={urgency}"),
        "--".into(),
        title.chars().take(128).collect(),
        body.chars().take(2048).collect(),
    ])
}

// tools::require có thể đọc SQLite và chạy which khi chưa có cache.
async fn required_tool(name: &'static str) -> Result<String, String> {
    tokio::task::spawn_blocking(move || tools::require(name))
        .await
        .map_err(|e| format!("Không tra được công cụ {name}: {e}"))?
}

pub async fn notify(title: &str, body: &str, urgency: &str) -> Result<Option<u32>, String> {
    let args = notification_args(title, body, urgency)?;
    let tool = required_tool("notify-send").await?;
    let mut print_id = true;
    loop {
        let mut cmd = Command::new(&tool);
        if print_id {
            cmd.arg("--print-id");
        }
        let out = timeout(
            Duration::from_secs(5),
            cmd.args(&args).kill_on_drop(true).output(),
        )
        .await
        .map_err(|_| "Quá thời gian gửi thông báo.")?
        .map_err(|e| format!("Không gửi được thông báo: {e}"))?;
        if out.status.success() {
            return Ok(String::from_utf8_lossy(&out.stdout).trim().parse().ok());
        }
        let error = String::from_utf8_lossy(&out.stderr);
        // notify-send đời cũ không hiểu --print-id, chỉ thử lại ở lỗi phân tích cờ.
        if !print_id || !error.contains("--print-id") {
            return Err(format!("Không gửi được thông báo: {}", error.trim()));
        }
        print_id = false;
    }
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DialogResult {
    pub button: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub answer: Option<String>,
}

fn zenity_args(
    kind: &str,
    title: &str,
    text: &str,
    default: Option<&str>,
    options: &[String],
) -> Result<Vec<String>, String> {
    let mut args = vec![format!("--title={title}"), format!("--text={text}")];
    match kind {
        "info" => args.extend(["--info".into(), "--no-markup".into()]),
        "question" => {
            args.extend(["--question".into(), "--no-markup".into()]);
            if default == Some("cancel") {
                args.push("--default-cancel".into());
            }
        }
        "entry" => {
            args.push("--entry".into());
            if let Some(value) = default {
                args.push(format!("--entry-text={value}"));
            }
        }
        "list" => {
            if options.is_empty() {
                return Err("Danh sách cần ít nhất một lựa chọn.".into());
            }
            args.extend(["--list".into(), "--column=Lựa chọn".into(), "--".into()]);
            args.extend_from_slice(options);
        }
        _ => return Err("Loại hộp thoại phải là info, question, entry hoặc list.".into()),
    }
    if args.iter().any(|s| s.contains('\0')) {
        return Err("Nội dung hộp thoại chứa ký tự NUL.".into());
    }
    Ok(args)
}

fn dialog_result(
    kind: &str,
    code: Option<i32>,
    stdout: &[u8],
    stderr: &[u8],
) -> Result<DialogResult, String> {
    let button = match code {
        Some(0) => "ok",
        Some(1) => "cancel",
        Some(5) => "timeout",
        _ => {
            return Err(format!(
                "Zenity gặp lỗi ({code:?}): {}",
                String::from_utf8_lossy(stderr).trim()
            ))
        }
    };
    let answer = (button == "ok" && matches!(kind, "entry" | "list")).then(|| {
        let line = String::from_utf8_lossy(stdout);
        line.strip_suffix('\n').unwrap_or(&line).to_owned()
    });
    Ok(DialogResult { button, answer })
}

/// Chỉ gửi tín hiệu tới nhóm riêng của Zenity
/// khi tiến trình con vẫn chưa được thu hồi, tránh dùng lại PID cũ.
async fn stop_zenity(child: &mut Child) -> Result<(), String> {
    let Some(pid) = child.id() else { return Ok(()) };
    // SAFETY: process_group(0) đặt PGID bằng PID của tiến trình vừa tạo.
    let signal = |sig| unsafe { libc::killpg(pid as libc::pid_t, sig) };
    signal(libc::SIGTERM);
    let result = match timeout(Duration::from_millis(500), child.wait()).await {
        Ok(result) => result,
        Err(_) => {
            signal(libc::SIGKILL);
            child.wait().await
        }
    };
    result
        .map(|_| ())
        .map_err(|e| format!("Không thu hồi được Zenity: {e}"))
}

/// Thời hạn tính bằng giây, tối đa 120 giây.
pub async fn dialog(
    kind: &str,
    title: &str,
    text: &str,
    default: Option<&str>,
    options: &[String],
    timeout_secs: u64,
) -> Result<DialogResult, String> {
    let args = zenity_args(kind, title, text, default, options)?;
    let tool = required_tool("zenity")
        .await
        .map_err(|e| format!("{e} Cài bằng sudo apt install zenity."))?;
    let mut child = Command::new(tool)
        .args(args)
        .process_group(0)
        .kill_on_drop(true)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("Không chạy được Zenity: {e}"))?;
    let mut stdout = child.stdout.take().unwrap();
    let mut stderr = child.stderr.take().unwrap();
    let mut output = Vec::new();
    let mut errors = Vec::new();
    let wait = async {
        tokio::try_join!(
            child.wait(),
            stdout.read_to_end(&mut output),
            stderr.read_to_end(&mut errors)
        )
    };
    match timeout(Duration::from_secs(timeout_secs.min(120)), wait).await {
        Ok(result) => {
            let (status, _, _) =
                result.map_err(|e| format!("Không đọc được kết quả Zenity: {e}"))?;
            dialog_result(kind, status.code(), &output, &errors)
        }
        Err(_) => {
            stop_zenity(&mut child).await?;
            dialog_result(kind, Some(5), &[], &[])
        }
    }
}

/// Mọi trường hợp ngoài xác nhận chủ động đều từ chối cấp quyền.
pub async fn confirm(title: &str, text: &str, timeout_secs: u64) -> bool {
    dialog("question", title, text, Some("cancel"), &[], timeout_secs)
        .await
        .is_ok_and(|result| result.button == "ok")
}

const MPRIS_PREFIX: &str = "org.mpris.MediaPlayer2.";

#[zbus::proxy(
    interface = "org.mpris.MediaPlayer2.Player",
    default_path = "/org/mpris/MediaPlayer2",
    gen_blocking = false
)]
trait Player {
    #[zbus(property)]
    fn playback_status(&self) -> zbus::Result<String>;
    #[zbus(property)]
    fn metadata(&self) -> zbus::Result<HashMap<String, OwnedValue>>;
    #[zbus(property)]
    fn position(&self) -> zbus::Result<i64>;
    fn play(&self) -> zbus::Result<()>;
    fn pause(&self) -> zbus::Result<()>;
    fn play_pause(&self) -> zbus::Result<()>;
    fn next(&self) -> zbus::Result<()>;
    fn previous(&self) -> zbus::Result<()>;
}

#[derive(Debug, PartialEq)]
enum MediaOp {
    List,
    Status,
    Play,
    Pause,
    Toggle,
    Next,
    Previous,
}

fn media_op(op: &str) -> Result<MediaOp, String> {
    match op {
        "list" => Ok(MediaOp::List),
        "status" => Ok(MediaOp::Status),
        "play" => Ok(MediaOp::Play),
        "pause" => Ok(MediaOp::Pause),
        "toggle" => Ok(MediaOp::Toggle),
        "next" => Ok(MediaOp::Next),
        "previous" => Ok(MediaOp::Previous),
        _ => Err("Thao tác phát nhạc không được hỗ trợ.".into()),
    }
}

fn choose_player(
    names: &[String],
    statuses: &[Option<String>],
    requested: Option<&str>,
) -> Result<usize, String> {
    if let Some(name) = requested {
        let key = name
            .strip_prefix(MPRIS_PREFIX)
            .unwrap_or(name)
            .trim()
            .to_lowercase();
        if key.is_empty() {
            return Err("Tên trình phát trống.".into());
        }
        return names
            .iter()
            .position(|s| s.to_lowercase() == key)
            .or_else(|| names.iter().position(|s| s.to_lowercase().contains(&key)))
            .ok_or_else(|| format!("Không tìm thấy trình phát “{name}”."));
    }
    names
        .iter()
        .enumerate()
        .position(|(i, _)| statuses.get(i).and_then(Option::as_deref) == Some("Playing"))
        .or_else(|| (!names.is_empty()).then_some(0))
        .ok_or_else(|| "Không có trình phát MPRIS nào đang chạy.".into())
}

fn bus_error(error: zbus::Error) -> String {
    format!("Không giao tiếp được với MPRIS trên D-Bus phiên: {error}")
}

async fn media_request(player: Option<&str>, op: MediaOp) -> Result<Value, String> {
    let connection = zbus::Connection::session().await.map_err(bus_error)?;
    let bus = zbus::fdo::DBusProxy::new(&connection)
        .await
        .map_err(bus_error)?;
    let names: Vec<String> = bus
        .list_names()
        .await
        .map_err(|e| format!("Không liệt kê được trình phát: {e}"))?
        .iter()
        .filter_map(|name| name.as_str().strip_prefix(MPRIS_PREFIX).map(str::to_owned))
        .collect();
    if op == MediaOp::List {
        return Ok(json!({ "players": names }));
    }

    let mut proxies = Vec::new();
    for name in &names {
        let proxy = PlayerProxy::builder(&connection)
            .destination(format!("{MPRIS_PREFIX}{name}"))
            .map_err(bus_error)?
            .cache_properties(zbus::proxy::CacheProperties::No)
            .build()
            .await
            .map_err(bus_error)?;
        proxies.push(proxy);
    }
    let statuses = if player.is_none() && proxies.len() > 1 {
        futures_util::future::join_all(proxies.iter().map(|proxy| async move {
            timeout(Duration::from_secs(1), proxy.playback_status())
                .await
                .ok()?
                .ok()
        }))
        .await
    } else {
        Vec::new()
    };
    let index = choose_player(&names, &statuses, player)?;
    let proxy = &proxies[index];
    let name = &names[index];
    match op {
        MediaOp::Status => {
            let (status, metadata, position) =
                tokio::join!(proxy.playback_status(), proxy.metadata(), proxy.position());
            let title = metadata
                .ok()
                .and_then(|mut data| data.remove("xesam:title"))
                .and_then(|v| String::try_from(v).ok());
            return Ok(json!({
                "player": name, "status": status.map_err(bus_error)?,
                "title": title, "positionUs": position.ok()
            }));
        }
        MediaOp::Play => proxy.play().await,
        MediaOp::Pause => proxy.pause().await,
        MediaOp::Toggle => proxy.play_pause().await,
        MediaOp::Next => proxy.next().await,
        MediaOp::Previous => proxy.previous().await,
        MediaOp::List => unreachable!(),
    }
    .map_err(bus_error)?;
    Ok(json!({ "player": name, "ok": true }))
}

pub async fn media(player: Option<&str>, op: &str) -> Result<Value, String> {
    timeout(Duration::from_secs(6), media_request(player, media_op(op)?))
        .await
        .map_err(|_| "Quá thời gian chờ trình phát MPRIS.")?
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_applications_in_the_main_section_are_visible() {
        let input =
            "[Desktop Entry]\nType=Application\nName=Máy tính\n[Desktop Action New]\nName=Khác";
        assert_eq!(desktop_name(input).as_deref(), Some("Máy tính"));
        assert!(desktop_name(&input.replace("Application", "Link")).is_none());
        assert!(desktop_name(&input.replace("Type=", "Hidden=true\nType=")).is_none());
        assert!(desktop_name("[Desktop Action New]\nType=Application\nName=Test").is_none());
    }

    #[test]
    fn desktop_lookup_requires_exact_match_and_limits_hints() {
        let files: Vec<_> = [
            "Camera",
            "Maps",
            "Clock",
            "Music",
            "Files",
            "Editor",
            "Calculator",
        ]
        .into_iter()
        .map(|name| DesktopFile {
            id: format!("org.gnome.{name}.desktop"),
            name: name.into(),
            path: PathBuf::new(),
        })
        .collect();
        for query in [
            "calculator",
            "org.gnome.Calculator",
            "org.gnome.Calculator.desktop",
        ] {
            assert_eq!(choose_desktop(query, &files).unwrap().name, "Calculator");
        }
        let err = choose_desktop("Calculatr", &files).unwrap_err();
        assert!(err.contains("Gợi ý: org.gnome.Calculator.desktop"));
        assert_eq!(err.matches(".desktop").count(), 5);
        assert!(choose_desktop("Calc", &files).is_err());
    }

    #[test]
    fn launch_rejects_paths_options_and_control_characters() {
        for query in ["", "/tmp/test.desktop", "../foo", "a\nb"] {
            assert!(validate_launch(query, &[]).is_err());
        }
        for arg in ["--help", "-c", "a\0b", "a\nb", "a\rb", "a\u{85}b"] {
            assert!(validate_launch("Editor", &[arg.into()]).is_err());
        }
        assert!(validate_launch("Editor", &["file with spaces.txt".into()]).is_ok());
    }

    #[test]
    fn open_checks_scheme_syntax_and_absolute_path_existence() {
        for target in [
            "https://example.org",
            "http://localhost:8000",
            "file:///tmp/a",
            "mailto:a@example.org",
        ] {
            assert!(validate_target(target, |_| false).is_ok(), "{target}");
        }
        assert!(validate_target("/tmp/a b", |path| path == Path::new("/tmp/a b")).is_ok());
        assert!(validate_target("/missing", |_| false).is_err());
        for target in [
            "",
            "relative",
            "~/a",
            "--help",
            "file:foo",
            "file://",
            "http:example.org",
            "https://",
            "https:///example.org",
            "mailto:",
            "javascript:alert(1)",
            "data:text/plain,foo",
            "ftp://example.org",
            "ssh://host",
            "https://a\nfile:///b",
            "/a\0b",
        ] {
            assert!(validate_target(target, |_| true).is_err(), "{target}");
        }
    }

    #[test]
    fn notifications_bound_unicode_text_and_keep_flags_as_data() {
        let args = notification_args(&"ế".repeat(150), &"🎵".repeat(3000), "normal").unwrap();
        assert_eq!(args[2].chars().count(), 128);
        assert_eq!(args[3].chars().count(), 2048);
        assert_eq!(
            notification_args("--wait", "--action=x", "low").unwrap(),
            ["--urgency=low", "--", "--wait", "--action=x"]
        );
        assert!(notification_args("title", "body", "--wait").is_err());
    }

    #[test]
    fn zenity_allows_only_known_dialogs_and_keeps_options_as_data() {
        for kind in ["", "file-selection", "password", "--info", "list"] {
            assert!(zenity_args(kind, "", "", None, &[]).is_err());
        }
        let args = zenity_args(
            "entry",
            "--help",
            "--file-selection",
            Some("--password"),
            &[],
        )
        .unwrap();
        assert_eq!(
            args,
            [
                "--title=--help",
                "--text=--file-selection",
                "--entry",
                "--entry-text=--password"
            ]
        );
        let list =
            zenity_args("list", "", "", None, &["--auto-kill".into(), "A B".into()]).unwrap();
        assert!(list.ends_with(&["--".into(), "--auto-kill".into(), "A B".into()]));
        let question = zenity_args("question", "", "", Some("cancel"), &[]).unwrap();
        assert!(question.contains(&"--default-cancel".into()));
        assert!(question.contains(&"--no-markup".into()));
    }

    #[test]
    fn dialog_answers_only_for_successful_input() {
        let entry = dialog_result("entry", Some(0), " a b \n".as_bytes(), &[]).unwrap();
        assert_eq!(entry.button, "ok");
        assert_eq!(entry.answer.as_deref(), Some(" a b "));
        for (code, button) in [(1, "cancel"), (5, "timeout")] {
            let result = dialog_result("list", Some(code), b"old", &[]).unwrap();
            assert_eq!(
                serde_json::to_value(result).unwrap(),
                json!({"button":button})
            );
        }
        assert!(dialog_result("question", None, &[], &[]).is_err());
        assert!(dialog_result("question", Some(255), &[], &[]).is_err());
    }

    #[test]
    fn player_selection_prefers_requested_name_then_first_playing() {
        let names = ["vlc.instance1".into(), "spotify".into(), "vlc".into()];
        let states = [
            Some("Paused".into()),
            Some("Playing".into()),
            Some("Playing".into()),
        ];
        assert_eq!(choose_player(&names, &states, None), Ok(1));
        assert_eq!(choose_player(&names, &states, Some("instance")), Ok(0));
        assert_eq!(choose_player(&names, &states, Some("VLC")), Ok(2));
        assert_eq!(choose_player(&names, &[], None), Ok(0));
        assert!(choose_player(&names, &states, Some("org.freedesktop.DBus")).is_err());
        assert!(choose_player(&[], &[], None).is_err());
    }

    #[test]
    fn media_only_accepts_the_seven_operations() {
        for op in [
            "list", "status", "play", "pause", "toggle", "next", "previous",
        ] {
            assert!(media_op(op).is_ok());
        }
        for op in [
            "Quit",
            "raise",
            "Stop",
            "OpenUri",
            "SetPosition",
            "org.freedesktop.DBus.ListNames",
        ] {
            assert!(media_op(op).is_err());
        }
    }

    #[tokio::test]
    #[ignore = "Cần phiên desktop thật và Zenity"]
    async fn real_dialog_times_out() {
        let result = dialog(
            "question",
            "Kiểm thử",
            "Tự đóng sau một giây",
            Some("cancel"),
            &[],
            1,
        )
        .await
        .unwrap();
        assert_eq!(result.button, "timeout");
    }

    #[tokio::test]
    #[ignore = "Cần session bus thật"]
    async fn real_list_players() {
        assert!(media(None, "list").await.unwrap()["players"].is_array());
    }
}
