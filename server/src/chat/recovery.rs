//! Nhận lại các lượt chat còn đang chạy sau khi máy chủ khởi động lại.
//!
//! Trạng thái lượt (`active_streams`, `running_pids`) chỉ nằm trong bộ nhớ. Khi server restart,
//! trạng thái này mất hết, nhưng tiến trình `agy` / `claude` do server sinh ra có thể vẫn chạy.
//!
//! Mỗi lượt được ghi vào bảng `running_turns` ngay khi có init (kèm pid và thời điểm bắt đầu của
//! tiến trình). Khi khởi động, server nhận lại các tiến trình còn sống đúng pid + thời điểm bắt đầu,
//! đưa vào `active_streams` để client thấy lượt đang stream (và nút dừng hoạt động), rồi đóng lại
//! khi tiến trình kết thúc. Cách này không cần `--conversation` / `--resume` trong argv, nên
//! cả lượt đầu tiên của conversation mới cũng được nhận lại. Quét argv vẫn giữ làm phương án dự phòng.
//!
//! Đầu ra stdout của lượt cũ đã mất nên phần văn bản đang stream không khôi phục được;
//! nội dung đầy đủ vẫn hiện qua transcript khi session được quét lại.

use super::AppState;
use crate::infra::store::{self, RunningTurnRow};
use crate::models::ChatTurnStreamState;
use chrono::Utc;
use std::fs;

/// Một tiến trình lượt chat đang chạy, tìm thấy trong `/proc` hoặc trong bảng `running_turns`
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LiveTurn {
    pub conversation_id: String,
    pub pid: u32,
    pub start_ticks: u64,
    pub cwd: String,
    /// Provider của tiến trình (`"claude-cli"`, `"agy"`, `"codex"`) nếu xác định được.
    pub provider: Option<String>,
    /// Mã tài khoản sandbox (từ `MUOP_CLI_ACCOUNT` hoặc argv `bwrap`) nếu là lượt sandbox.
    pub account_id: Option<String>,
}

/// Thời điểm bắt đầu của tiến trình (jiffies kể từ lúc boot, trường `starttime` của `/proc/<pid>/stat`).
/// Cùng pid nhưng khác thời điểm bắt đầu nghĩa là pid đã được tái sử dụng. Tiến trình zombie trả về None.
pub fn process_start_ticks(pid: u32) -> Option<u64> {
    let stat = fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    // Tên tiến trình nằm trong ngoặc đơn và có thể chứa khoảng trắng: tách sau dấu ')' cuối cùng
    let after = stat.rsplit_once(')')?.1;
    let fields: Vec<&str> = after.split_whitespace().collect();
    // fields[0] là trạng thái (trường 3), starttime là trường 22 → chỉ số 19
    if matches!(fields.first(), Some(&"Z") | Some(&"X") | None) {
        return None;
    }
    fields.get(19)?.parse().ok()
}

/// Lấy tên file từ đường dẫn (phần sau dấu `/` cuối cùng)
fn basename(path: &str) -> &str {
    path.rsplit('/').next().unwrap_or(path)
}

/// Giá trị của một cờ, dạng `--flag value` hoặc `--flag=value`
fn flag_value(argv: &[&str], flag: &str) -> Option<String> {
    let prefix = format!("{flag}=");
    for (i, arg) in argv.iter().enumerate() {
        if *arg == flag {
            return argv
                .get(i + 1)
                .map(|v| v.trim().to_string())
                .filter(|v| !v.is_empty());
        }
        if let Some(rest) = arg.strip_prefix(&prefix) {
            let v = rest.trim();
            return (!v.is_empty()).then(|| v.to_string());
        }
    }
    None
}

fn is_claude_binary(arg: &str) -> bool {
    matches!(basename(arg), "claude" | "claude.exe")
}

/// Kiểm tra tiến trình có phải lệnh `claude` (hoặc `node .../claude`) hay không.
/// Chỉ xét vị trí lệnh (sau khi đã bóc `bwrap ... --`) để tránh nhầm đường dẫn cờ như `--add-dir /work/claude`.
fn is_claude_command(argv: &[&str]) -> bool {
    let Some(first) = argv.first() else {
        return false;
    };
    if is_claude_binary(first) {
        return true;
    }
    matches!(basename(first), "node" | "nodejs")
        && argv.get(1).is_some_and(|second| is_claude_binary(second))
}

/// Phần cờ của `bwrap` (trước `--`) có mang `--setenv MUOP_CLI_HOST 1` không.
fn bwrap_has_cli_mark(bwrap_opts: &[&str]) -> bool {
    bwrap_opts
        .windows(3)
        .any(|w| w[0] == "--setenv" && w[1] == crate::cli_sandbox::CLI_MARK_ENV && w[2] == "1")
}

/// Lấy đường dẫn `--chdir <dir>` trong phần cờ `bwrap` trước `--` (nếu có).
fn bwrap_chdir(argv: &[&str]) -> Option<String> {
    let first = argv.first()?;
    if basename(first) != "bwrap" {
        return None;
    }
    let sep = argv.iter().position(|a| *a == "--")?;
    flag_value(&argv[1..sep], "--chdir")
}

/// Suy ra `(provider, account_id)` từ phần cờ `bwrap` trước `--`:
/// đọc `--bind <...>/<claude|codex>-sandboxes/<id>/home <dst>` (chỉ xét trước `--`).
pub(crate) fn account_from_bwrap_argv(argv: &[&str]) -> Option<(String, String)> {
    let first = argv.first()?;
    if basename(first) != "bwrap" {
        return None;
    }
    let sep = argv.iter().position(|a| *a == "--")?;
    let opts = &argv[1..sep];
    for w in opts.windows(3) {
        if w[0] != "--bind" {
            continue;
        }
        let src = w[1];
        for kind in [
            crate::cli_sandbox::CliKind::Claude,
            crate::cli_sandbox::CliKind::Codex,
        ] {
            let needle = format!("/{}/", kind.dir_name());
            if let Some((_, tail)) = src.rsplit_once(&needle) {
                let mut parts = tail.split('/');
                let id = parts.next().unwrap_or("");
                let leaf = parts.next().unwrap_or("");
                if leaf == "home"
                    && parts.next().is_none()
                    && crate::cli_sandbox::validate_id(id).is_ok()
                {
                    return Some((kind.provider_key().to_string(), id.to_string()));
                }
            }
        }
    }
    None
}

/// Suy ra provider từ lệnh CLI (sau khi đã bóc `bwrap ... --` nếu có).
fn provider_from_argv(argv: &[&str]) -> Option<String> {
    let first = argv.first()?;
    if basename(first) == "bwrap" {
        let sep = argv.iter().position(|a| *a == "--")?;
        return provider_from_argv(argv.get(sep + 1..)?);
    }
    if is_claude_command(argv) {
        return Some(
            crate::cli_sandbox::CliKind::Claude
                .provider_key()
                .to_string(),
        );
    }
    if argv.iter().any(|a| basename(a) == "agy") {
        return Some("agy".to_string());
    }
    None
}

/// Đọc bộ marker CLI (`MUOP_CLI_HOST`, `MUOP_CLI_PROVIDER`, `MUOP_CLI_ACCOUNT`) từ byte `/proc/<pid>/environ`.
pub(crate) fn parse_cli_environ(raw: &[u8]) -> (bool, Option<String>, Option<String>) {
    let mark_entry = format!("{}=1", crate::cli_sandbox::CLI_MARK_ENV);
    let prov_prefix = format!("{}=", crate::cli_sandbox::CLI_PROVIDER_ENV);
    let acc_prefix = format!("{}=", crate::cli_sandbox::CLI_ACCOUNT_ENV);
    let mut has_mark = false;
    let mut provider: Option<String> = None;
    let mut account: Option<String> = None;
    for chunk in raw.split(|b| *b == 0) {
        let Ok(entry) = std::str::from_utf8(chunk) else {
            continue;
        };
        if entry == mark_entry {
            has_mark = true;
        } else if let Some(val) = entry.strip_prefix(&prov_prefix) {
            let v = val.trim();
            if !v.is_empty() {
                provider = Some(v.to_string());
            }
        } else if let Some(val) = entry.strip_prefix(&acc_prefix) {
            let v = val.trim();
            if crate::cli_sandbox::validate_id(v).is_ok() {
                account = Some(v.to_string());
            }
        }
    }
    (has_mark, provider, account)
}

fn read_cli_environ(pid: u32) -> (bool, Option<String>, Option<String>) {
    match fs::read(format!("/proc/{pid}/environ")) {
        Ok(raw) => parse_cli_environ(&raw),
        Err(_) => (false, None, None),
    }
}

/// Nhận diện một dòng lệnh (argv) là lượt chat do server sinh ra, trả về conversation id.
///
/// - `agy`: `... --conversation <cid> -p <prompt>` (chỉ có khi resume)
/// - `claude` chạy trực tiếp (không `bwrap`, không marker `MUOP_CLI_HOST`): `-p <prompt> --output-format
///   stream-json ... --resume <cid>` (loại trừ extension VSCode dùng `--input-format stream-json`).
/// - `claude` trong sandbox `bwrap ... -- claude ...` (hoặc có marker env `MUOP_CLI_HOST=1`): nhận cả
///   phiên sống `--input-format stream-json --output-format stream-json ... --resume <cid>` lẫn dạng `-p`,
///   loại trừ truy vấn control có `--no-session-persistence`.
/// - Tiến trình `systemd-run` bọc ngoài bị bỏ qua để chỉ lấy đúng tiến trình CLI.
pub fn conversation_from_argv(argv: &[&str]) -> Option<String> {
    conversation_from_argv_inner(argv, false, false)
}

/// Giống [`conversation_from_argv`] nhưng biết tiến trình có mang marker `MUOP_CLI_HOST=1` trong `/proc/<pid>/environ`.
pub(crate) fn conversation_from_argv_with_mark(
    argv: &[&str],
    has_cli_mark: bool,
) -> Option<String> {
    conversation_from_argv_inner(argv, false, has_cli_mark)
}

fn conversation_from_argv_inner(
    argv: &[&str],
    in_bwrap: bool,
    has_cli_mark: bool,
) -> Option<String> {
    let first = argv.first()?;
    if basename(first) == "systemd-run" {
        return None;
    }
    // Lượt trong sandbox: `bwrap <cờ bind...> -- <cli> ...`. Chỉ xét phần sau `--` để đường dẫn bind
    // (ví dụ project tên `agy` hoặc `claude`) không bị nhận nhầm là lệnh CLI.
    if basename(first) == "bwrap" {
        let sep = argv.iter().position(|a| *a == "--")?;
        let marked_in_argv = bwrap_has_cli_mark(&argv[1..sep]);
        return conversation_from_argv_inner(
            argv.get(sep + 1..)?,
            true,
            has_cli_mark || marked_in_argv,
        );
    }
    if argv.iter().any(|a| basename(a) == "agy") {
        return flag_value(argv, "--conversation");
    }
    if is_claude_command(argv)
        && flag_value(argv, "--output-format").as_deref() == Some("stream-json")
        && !argv.contains(&"--no-session-persistence")
    {
        let is_print_turn = argv.contains(&"-p") && !argv.contains(&"--input-format");
        let is_live_session = (in_bwrap || has_cli_mark)
            && flag_value(argv, "--input-format").as_deref() == Some("stream-json");
        if is_print_turn || is_live_session {
            return flag_value(argv, "--resume");
        }
    }
    None
}

/// Đọc dòng lệnh của tiến trình từ `/proc/<pid>/cmdline`. Tiến trình zombie không có dòng lệnh.
fn read_argv(pid: u32) -> Option<Vec<String>> {
    let bytes = fs::read(format!("/proc/{pid}/cmdline")).ok()?;
    let argv: Vec<String> = bytes
        .split(|b| *b == 0)
        .filter(|s| !s.is_empty())
        .map(|s| String::from_utf8_lossy(s).into_owned())
        .collect();
    (!argv.is_empty()).then_some(argv)
}

/// Tiến trình `pid` vẫn là đúng tiến trình đã nhận lại (cùng thời điểm bắt đầu)
fn still_running(pid: u32, start_ticks: u64) -> bool {
    process_start_ticks(pid) == Some(start_ticks)
}

/// Quét toàn bộ `/proc` tìm các lượt chat đang chạy theo argv (phương án dự phòng)
pub fn scan_live_turns() -> Vec<LiveTurn> {
    let Ok(dir) = fs::read_dir("/proc") else {
        return Vec::new();
    };
    let mut turns = Vec::new();
    for entry in dir.flatten() {
        let Some(pid) = entry
            .file_name()
            .to_str()
            .and_then(|s| s.parse::<u32>().ok())
        else {
            continue;
        };
        let Some(argv) = read_argv(pid) else {
            continue;
        };
        let refs: Vec<&str> = argv.iter().map(String::as_str).collect();
        let (has_mark, env_provider, env_account) = read_cli_environ(pid);
        let Some(cid) = conversation_from_argv_with_mark(&refs, has_mark) else {
            continue;
        };
        let Some(start_ticks) = process_start_ticks(pid) else {
            continue;
        };
        let bwrap_acc = account_from_bwrap_argv(&refs);
        let provider = env_provider
            .or_else(|| bwrap_acc.as_ref().map(|(p, _)| p.clone()))
            .or_else(|| provider_from_argv(&refs));
        let account_id = env_account.or_else(|| bwrap_acc.map(|(_, a)| a));
        let cwd = bwrap_chdir(&refs).unwrap_or_else(|| {
            fs::read_link(format!("/proc/{pid}/cwd"))
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_default()
        });
        turns.push(LiveTurn {
            conversation_id: cid,
            pid,
            start_ticks,
            cwd,
            provider,
            account_id,
        });
    }
    dedupe_outermost(turns)
}

/// Mỗi conversation chỉ giữ một tiến trình: cái bắt đầu sớm nhất (cùng tick thì giữ pid nhỏ nhất).
/// Lượt trong sandbox gồm nhiều tiến trình cùng mang `--conversation`/`--resume` (bwrap ngoài, bwrap
/// trong namespace, CLI); bwrap ngoài là gốc nhóm tiến trình (`killpg`) nên phải là pid được nhận lại.
fn dedupe_outermost(turns: Vec<LiveTurn>) -> Vec<LiveTurn> {
    let mut out: Vec<LiveTurn> = Vec::with_capacity(turns.len());
    for turn in turns {
        match out
            .iter_mut()
            .find(|t| t.conversation_id == turn.conversation_id)
        {
            Some(existing) => {
                if (turn.start_ticks, turn.pid) < (existing.start_ticks, existing.pid) {
                    let prev_provider = existing.provider.take();
                    let prev_account = existing.account_id.take();
                    *existing = turn;
                    if existing.provider.is_none() {
                        existing.provider = prev_provider;
                    }
                    if existing.account_id.is_none() {
                        existing.account_id = prev_account;
                    }
                } else {
                    if existing.provider.is_none() {
                        existing.provider = turn.provider;
                    }
                    if existing.account_id.is_none() {
                        existing.account_id = turn.account_id;
                    }
                }
            }
            None => out.push(turn),
        }
    }
    out
}

/// Nhận lại các lượt đang chạy khi server vừa khởi động: đọc bảng `running_turns`, rồi quét argv
/// để bắt các tiến trình còn lại. Trả về số lượt nhận lại.
pub fn adopt_live_turns(state: &AppState) -> usize {
    let mut found: Vec<LiveTurn> = Vec::new();
    for row in store::list_running_turns() {
        match process_start_ticks(row.pid) {
            Some(ticks) if ticks == row.start_ticks => {
                let (_, env_provider, env_account) = read_cli_environ(row.pid);
                let bwrap_acc = read_argv(row.pid).and_then(|argv| {
                    let refs: Vec<&str> = argv.iter().map(String::as_str).collect();
                    account_from_bwrap_argv(&refs)
                });
                let account_id = env_account.or_else(|| bwrap_acc.as_ref().map(|(_, a)| a.clone()));
                let provider = if !row.provider.is_empty() {
                    Some(row.provider)
                } else {
                    env_provider.or_else(|| bwrap_acc.map(|(p, _)| p))
                };
                found.push(LiveTurn {
                    conversation_id: row.conversation_id,
                    pid: row.pid,
                    start_ticks: ticks,
                    cwd: row.cwd,
                    provider,
                    account_id,
                });
            }
            // Tiến trình đã kết thúc (khi server đang tắt) hoặc pid bị tái sử dụng.
            // Với agy, nếu transcript chưa có phản hồi thì scanner sẽ hiện lượt là gián đoạn.
            _ => {
                store::delete_running_turn(&row.conversation_id);
                if row.provider == "agy" {
                    store::mark_cut_short_turn(&row.conversation_id);
                }
            }
        }
    }
    found.extend(scan_live_turns());
    adopt_found(state, found)
}

/// Đưa các lượt tìm thấy vào trạng thái stream. Lượt đã có trạng thái trong bộ nhớ thì bỏ qua.
fn adopt_found(state: &AppState, found: Vec<LiveTurn>) -> usize {
    let mut adopted = 0;
    for turn in found {
        let cid = turn.conversation_id.clone();
        let busy_pid = state
            .running_pids
            .lock()
            .map(|m| m.contains_key(&cid))
            .unwrap_or(true);
        let busy_stream = state
            .active_streams
            .lock()
            .map(|m| m.get(&cid).is_some_and(|s| s.is_running))
            .unwrap_or(true);
        if busy_pid || busy_stream {
            continue;
        }
        // Gắn lại tài khoản CLI sandbox cho conversation nếu tiến trình mang marker tài khoản
        // và bảng liên kết chưa có (ví dụ server restart ngay sau init trước khi kịp ghi DB).
        if let (Some(prov), Some(acc)) = (turn.provider.as_deref(), turn.account_id.as_deref()) {
            if crate::cli_sandbox::CliKind::from_provider_key(prov).is_some()
                && store::get_conversation_cli_account(&cid).is_none()
            {
                let _ = store::set_conversation_cli_account(&cid, prov, acc);
            }
        }
        if let Ok(mut pids) = state.running_pids.lock() {
            pids.insert(cid.clone(), turn.pid);
        }
        if let Ok(mut adopted_map) = state.adopted_turns.lock() {
            adopted_map.insert(cid.clone(), (turn.pid, turn.start_ticks));
        }
        if let Ok(mut streams) = state.active_streams.lock() {
            streams.insert(
                cid.clone(),
                ChatTurnStreamState {
                    conversation_id: cid.clone(),
                    project_path: turn.cwd.clone(),
                    user_prompt: String::new(),
                    streaming_text: String::new(),
                    is_running: true,
                    active_step_type: "recovered".to_string(),
                    started_at: Utc::now().to_rfc3339(),
                    error: String::new(),
                    thinking_text: String::new(),
                    thinking_tokens: 0,
                    awaiting_answer: false,
                    verification_url: String::new(),
                    permission_request: None,
                    background_tasks: Vec::new(),
                    provider: turn.provider.clone().unwrap_or_default(),
                    ..Default::default()
                },
            );
        }
        tracing::info!(
            "Nhận lại lượt chat đang chạy: conversation={} pid={}",
            cid,
            turn.pid
        );
        adopted += 1;
    }
    adopted
}

/// Đóng các lượt đã nhận lại khi tiến trình của chúng kết thúc.
/// Trả về các conversation id vừa được đóng để caller phát session update.
pub fn reconcile_adopted_turns(state: &AppState) -> Vec<String> {
    let adopted: Vec<(String, (u32, u64))> = match state.adopted_turns.lock() {
        Ok(m) => m.iter().map(|(k, v)| (k.clone(), *v)).collect(),
        Err(_) => return Vec::new(),
    };
    let mut closed = Vec::new();
    for (cid, (pid, start_ticks)) in adopted {
        if still_running(pid, start_ticks) {
            continue;
        }
        let owned = match state.adopted_turns.lock() {
            Ok(mut m) if m.get(&cid) == Some(&(pid, start_ticks)) => {
                m.remove(&cid);
                true
            }
            _ => false,
        };
        if !owned {
            // Lượt đã được thay thế bằng lượt khác của server, không đụng tới
            continue;
        }
        store::delete_running_turn(&cid);
        if let Ok(mut pids) = state.running_pids.lock() {
            if pids.get(&cid) == Some(&pid) {
                pids.remove(&cid);
            }
        }
        if let Ok(mut streams) = state.active_streams.lock() {
            if streams.get(&cid).is_some_and(|s| s.is_running) {
                streams.remove(&cid);
            }
        }
        tracing::info!("Lượt chat đã nhận lại đã kết thúc: conversation={}", cid);
        closed.push(cid);
    }
    closed
}

/// Bản ghi lượt đang chạy cho tiến trình hiện tại của server (ghi khi có init)
pub fn running_turn_row(
    conversation_id: &str,
    provider: &str,
    pid: u32,
    cwd: &str,
    started_at: &str,
) -> Option<RunningTurnRow> {
    let start_ticks = process_start_ticks(pid)?;
    Some(RunningTurnRow {
        conversation_id: conversation_id.to_string(),
        provider: provider.to_string(),
        pid,
        start_ticks,
        cwd: cwd.to_string(),
        started_at: started_at.to_string(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn agy_conversation_is_recognized() {
        let argv = [
            "/home/john/.local/bin/agy",
            "--app_data_dir=antigravity",
            "--output-format=stream-json",
            "--conversation",
            "abc-123",
            "-p",
            "hello",
        ];
        assert_eq!(conversation_from_argv(&argv).as_deref(), Some("abc-123"));
    }

    #[test]
    fn agy_inside_bwrap_is_recognized() {
        let argv = [
            "/usr/bin/bwrap",
            "--unshare-pid",
            "--bind",
            "/work/agy",
            "/work/agy",
            "--ro-bind",
            "/home/u/.local/bin/agy",
            "/home/u/.local/bin/agy",
            "--",
            "/home/u/.local/bin/agy",
            "-p",
            "hi",
            "--conversation",
            "abc-123",
        ];
        assert_eq!(conversation_from_argv(&argv).as_deref(), Some("abc-123"));
    }

    #[test]
    fn bwrap_bind_paths_alone_are_not_a_turn() {
        // Đường dẫn bind có tên `agy` và `--conversation` ở phần bind: không phải lệnh agy
        let argv = [
            "bwrap",
            "--bind",
            "/work/agy",
            "/work/agy",
            "--conversation",
            "fake",
            "--",
            "/usr/bin/true",
        ];
        assert_eq!(conversation_from_argv(&argv), None);
        // Hub agy trong bwrap (không `--conversation`) cũng không phải lượt chat
        let hub = ["bwrap", "--", "/tmp/agy", "--hub", "--hub-port=1234"];
        assert_eq!(conversation_from_argv(&hub), None);
        // bwrap không có `--`
        assert_eq!(conversation_from_argv(&["bwrap", "--version"]), None);
    }

    #[test]
    fn dedupe_keeps_outermost_process_per_conversation() {
        let turn = |cid: &str, pid: u32, ticks: u64| LiveTurn {
            conversation_id: cid.to_string(),
            pid,
            start_ticks: ticks,
            cwd: String::new(),
            provider: None,
            account_id: None,
        };
        let kept = dedupe_outermost(vec![
            turn("c1", 30, 300),
            turn("c1", 10, 100),
            turn("c2", 20, 200),
            turn("c1", 20, 200),
        ]);
        assert_eq!(kept.len(), 2);
        assert_eq!(
            kept.iter().find(|t| t.conversation_id == "c1").unwrap().pid,
            10
        );
    }

    #[test]
    fn claude_live_session_inside_bwrap_is_recognized() {
        // Phiên Claude sống nhiều lượt trong bwrap (khớp đúng argv thực tế đo ở spike S1 §7)
        let live_argv = [
            "/usr/bin/bwrap",
            "--unshare-pid",
            "--unshare-ipc",
            "--unshare-uts",
            "--bind",
            "/home/u/.local/share/muop-agent/claude-sandboxes/sb-0123456789ab/home",
            "/home/u",
            "--bind",
            "/work/proj",
            "/work/proj",
            "--ro-bind",
            "/home/u/.nvm/versions/node/v22/bin/claude",
            "/home/u/.nvm/versions/node/v22/bin/claude",
            "--setenv",
            "HOME",
            "/home/u",
            "--setenv",
            "MUOP_CLI_HOST",
            "1",
            "--chdir",
            "/work/proj",
            "--",
            "/home/u/.nvm/versions/node/v22/bin/claude",
            "--input-format",
            "stream-json",
            "--output-format",
            "stream-json",
            "--verbose",
            "--include-partial-messages",
            "--resume",
            "11111111-2222-3333-4444-555555555555",
            "--add-dir",
            "/work/proj",
        ];
        assert_eq!(
            conversation_from_argv(&live_argv).as_deref(),
            Some("11111111-2222-3333-4444-555555555555")
        );
        assert_eq!(
            account_from_bwrap_argv(&live_argv),
            Some(("claude-cli".to_string(), "sb-0123456789ab".to_string()))
        );
        assert_eq!(bwrap_chdir(&live_argv).as_deref(), Some("/work/proj"));

        // Dạng -p trong bwrap cũng được nhận diện
        let print_argv = [
            "bwrap",
            "--unshare-pid",
            "--",
            "/home/u/.local/bin/claude",
            "-p",
            "hi",
            "--output-format",
            "stream-json",
            "--resume",
            "sess-p",
        ];
        assert_eq!(
            conversation_from_argv(&print_argv).as_deref(),
            Some("sess-p")
        );
    }

    #[test]
    fn bwrap_claude_bind_paths_and_control_queries_are_not_turns() {
        // Đường dẫn bind có tên `claude` và `--resume` nằm trước `--`: không phải lượt
        let fake_bind = [
            "bwrap",
            "--bind",
            "/work/claude",
            "/work/claude",
            "--resume",
            "fake",
            "--output-format",
            "stream-json",
            "--input-format",
            "stream-json",
            "--",
            "/usr/bin/true",
        ];
        assert_eq!(conversation_from_argv(&fake_bind), None);

        // Lệnh sau `--` không phải `claude`, dù đối số có đường dẫn tên `claude`
        let other_cmd = [
            "bwrap",
            "--setenv",
            "MUOP_CLI_HOST",
            "1",
            "--",
            "/usr/bin/true",
            "--add-dir",
            "/work/claude",
            "--input-format",
            "stream-json",
            "--output-format",
            "stream-json",
            "--resume",
            "fake",
        ];
        assert_eq!(conversation_from_argv(&other_cmd), None);

        // Truy vấn control (`--no-session-persistence`) trong bwrap KHÔNG phải lượt chat
        let control_query = [
            "/usr/bin/bwrap",
            "--die-with-parent",
            "--setenv",
            "MUOP_CLI_HOST",
            "1",
            "--",
            "/home/u/.local/bin/claude",
            "--output-format",
            "stream-json",
            "--verbose",
            "--input-format",
            "stream-json",
            "--no-session-persistence",
            "--resume",
            "sess-ctrl",
        ];
        assert_eq!(conversation_from_argv(&control_query), None);

        // `claude auth login` trong bwrap cũng không phải lượt
        let auth_login = [
            "bwrap",
            "--setenv",
            "MUOP_CLI_HOST",
            "1",
            "--",
            "/home/u/.local/bin/claude",
            "auth",
            "login",
        ];
        assert_eq!(conversation_from_argv(&auth_login), None);
    }

    #[test]
    fn direct_claude_live_session_requires_cli_mark_to_exclude_vscode() {
        let argv = [
            "/home/john/.local/bin/claude",
            "--output-format",
            "stream-json",
            "--verbose",
            "--input-format",
            "stream-json",
            "--resume",
            "sess-live",
        ];
        // Không marker env → bỏ qua (giữ loại trừ VSCode extension)
        assert_eq!(conversation_from_argv_with_mark(&argv, false), None);
        // Có marker `MUOP_CLI_HOST=1` → nhận ra phiên sống của server
        assert_eq!(
            conversation_from_argv_with_mark(&argv, true).as_deref(),
            Some("sess-live")
        );
    }

    #[test]
    fn parse_cli_environ_reads_mark_provider_and_valid_account() {
        let raw = b"HOME=/home/u\0MUOP_CLI_HOST=1\0MUOP_CLI_PROVIDER=claude-cli\0MUOP_CLI_ACCOUNT=sb-abcdef012345\0";
        assert_eq!(
            parse_cli_environ(raw),
            (
                true,
                Some("claude-cli".to_string()),
                Some("sb-abcdef012345".to_string())
            )
        );
        // Giá trị account không hợp lệ bị bỏ qua
        let bad = b"MUOP_CLI_HOST=1\0MUOP_CLI_ACCOUNT=../escape\0";
        assert_eq!(parse_cli_environ(bad), (true, None, None));
        // Thiếu marker
        let plain = b"HOME=/home/u\0PATH=/usr/bin\0";
        assert_eq!(parse_cli_environ(plain), (false, None, None));
    }

    #[test]
    fn dedupe_outermost_breaks_same_tick_tie_by_pid_and_preserves_account() {
        let kept = dedupe_outermost(vec![
            LiveTurn {
                conversation_id: "c1".into(),
                pid: 102,
                start_ticks: 500,
                cwd: "/p".into(),
                provider: Some("claude-cli".into()),
                account_id: Some("sb-111111111111".into()),
            },
            LiveTurn {
                conversation_id: "c1".into(),
                pid: 100,
                start_ticks: 500,
                cwd: "/p".into(),
                provider: None,
                account_id: None,
            },
        ]);
        assert_eq!(kept.len(), 1);
        assert_eq!(kept[0].pid, 100);
        assert_eq!(kept[0].provider.as_deref(), Some("claude-cli"));
        assert_eq!(kept[0].account_id.as_deref(), Some("sb-111111111111"));
    }

    #[test]
    fn agy_equals_form_is_recognized() {
        let argv = ["agy", "--conversation=xyz", "-p", "hi"];
        assert_eq!(conversation_from_argv(&argv).as_deref(), Some("xyz"));
    }

    #[test]
    fn systemd_run_wrapper_is_ignored() {
        let argv = [
            "systemd-run",
            "--user",
            "--scope",
            "--quiet",
            "/home/john/.local/bin/agy",
            "--conversation",
            "abc",
            "-p",
            "hi",
        ];
        assert_eq!(conversation_from_argv(&argv), None);
    }

    #[test]
    fn agy_without_conversation_is_ignored() {
        let argv = ["/home/john/.local/bin/agy", "-p", "hi"];
        assert_eq!(conversation_from_argv(&argv), None);
    }

    #[test]
    fn claude_resume_is_recognized() {
        let argv = [
            "/home/john/.local/bin/claude",
            "-p",
            "hi",
            "--output-format",
            "stream-json",
            "--verbose",
            "--include-partial-messages",
            "--model",
            "sonnet",
            "--resume",
            "sess-1",
            "--add-dir",
            "/home/john/project",
        ];
        assert_eq!(conversation_from_argv(&argv).as_deref(), Some("sess-1"));
    }

    #[test]
    fn claude_new_session_without_resume_is_ignored() {
        let argv = [
            "claude",
            "-p",
            "hi",
            "--output-format",
            "stream-json",
            "--add-dir",
            "/p",
        ];
        assert_eq!(conversation_from_argv(&argv), None);
    }

    #[test]
    fn vscode_claude_extension_is_ignored() {
        let argv = [
            "/home/john/.vscode/extensions/anthropic.claude-code/resources/native-binary/claude",
            "--output-format",
            "stream-json",
            "--verbose",
            "--input-format",
            "stream-json",
            "--resume",
            "sess-2",
        ];
        assert_eq!(conversation_from_argv(&argv), None);
    }

    #[cfg_attr(not(target_os = "linux"), ignore = "cần /proc của Linux")]
    #[test]
    fn own_process_has_start_ticks() {
        let ticks = process_start_ticks(std::process::id());
        assert!(ticks.is_some_and(|t| t > 0));
        assert_eq!(process_start_ticks(u32::MAX), None);
    }

    /// Tiến trình thật có argv giống lượt agy (có `--conversation`): được nhận lại khi đang chạy,
    /// đóng lại khi kết thúc. Dùng hàm quét argv để không phụ thuộc bảng SQLite.
    #[cfg_attr(not(target_os = "linux"), ignore = "cần /proc của Linux")]
    #[test]
    fn adopts_live_process_and_releases_it_after_exit() {
        use std::os::unix::process::CommandExt;
        use std::time::Duration;

        let (_layer, io) = socketioxide::SocketIo::builder().build_layer();
        let state = AppState::new(io);
        let cid = format!("recovery-test-{}", std::process::id());

        let mut child = std::process::Command::new("sh")
            .arg0("/nonexistent/agy")
            .args(["-c", "sleep 20; true", "--conversation", &cid, "-p", "hi"])
            .spawn()
            .expect("không khởi chạy được tiến trình giả lập");
        std::thread::sleep(Duration::from_millis(200));

        let found: Vec<LiveTurn> = scan_live_turns()
            .into_iter()
            .filter(|t| t.conversation_id == cid)
            .collect();
        assert_eq!(found.len(), 1);
        adopt_found(&state, found);

        assert_eq!(
            state
                .adopted_turns
                .lock()
                .unwrap()
                .get(&cid)
                .map(|(p, _)| *p),
            Some(child.id())
        );
        assert!(state
            .active_streams
            .lock()
            .unwrap()
            .get(&cid)
            .is_some_and(|s| s.is_running));
        assert!(reconcile_adopted_turns(&state).is_empty());

        child.kill().unwrap();
        child.wait().unwrap();

        assert_eq!(reconcile_adopted_turns(&state), vec![cid.clone()]);
        assert!(!state.adopted_turns.lock().unwrap().contains_key(&cid));
        assert!(!state.running_pids.lock().unwrap().contains_key(&cid));
        assert!(!state.active_streams.lock().unwrap().contains_key(&cid));
    }
}
