use super::*;

/// Lượt agy do server chạy đã bị cắt (tiến trình kết thúc khi server đang tắt) mà transcript
/// chưa có phản hồi của agent. Nếu đã có `PLANNER_RESPONSE` cuối thì lượt đã hoàn tất.
pub(super) fn agy_turn_cut_short(
    parsed: &ParsedTranscript,
    cut: &std::collections::HashSet<String>,
) -> bool {
    cut.contains(&parsed.id)
        && parsed
            .last_step_type
            .as_deref()
            .is_some_and(|t| t != "PLANNER_RESPONSE")
}

fn bin_name(arg: &str) -> &str {
    Path::new(arg)
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or(arg)
}

fn is_agy_bin(arg: &str) -> bool {
    bin_name(arg) == "agy"
}

fn is_bwrap_bin(arg: &str) -> bool {
    bin_name(arg) == "bwrap"
}

/// Rút phần đối số truyền cho `agy` từ mảng argv của một tiến trình:
/// - Chạy trực tiếp: `agy ...` hoặc `/path/to/agy ...`
/// - Bọc sandbox `bwrap`: `bwrap ... -- /path/to/agy ...` hoặc `bwrap ... /path/to/agy ...`
fn agy_args_slice<'a>(parts: &'a [&'a str]) -> Option<&'a [&'a str]> {
    let first = parts.first().copied()?.trim();
    if is_agy_bin(first) {
        return Some(&parts[1..]);
    }
    if is_bwrap_bin(first) {
        if let Some(sep) = parts.iter().position(|p| *p == "--") {
            let wrapped = parts.get(sep + 1..)?;
            return wrapped
                .first()
                .copied()
                .is_some_and(is_agy_bin)
                .then_some(&wrapped[1..]);
        }
        // Không có `--`: bỏ qua cờ của bwrap để tìm lệnh được bọc đầu tiên
        let mut i = 1;
        while i < parts.len() {
            let p = parts[i];
            match p {
                "--overlay" => {
                    i += 4;
                }
                "--bind" | "--bind-try" | "--ro-bind" | "--ro-bind-try" | "--dev-bind"
                | "--dev-bind-try" | "--symlink" | "--setenv" | "--file" | "--bind-data"
                | "--ro-bind-data" | "--chmod" | "--bind-fd" | "--ro-bind-fd" => {
                    i += 3;
                }
                "--proc" | "--dev" | "--tmpfs" | "--dir" | "--chdir" | "--unsetenv"
                | "--hostname" | "--uid" | "--gid" | "--seccomp" | "--info-fd"
                | "--json-status-fd" | "--sync-fd" | "--block-fd" | "--userns-block-fd"
                | "--args" | "--perms" | "--size" | "--cap-add" | "--cap-drop" | "--mqueue"
                | "--remount-ro" | "--overlay-src" | "--tmp-overlay" | "--ro-overlay" => {
                    i += 2;
                }
                _ if p.starts_with('-') => {
                    i += 1;
                }
                _ => {
                    return is_agy_bin(p).then_some(&parts[i + 1..]);
                }
            }
        }
    }
    None
}

/// Trích `conversation_id` từ `/proc/<pid>/cmdline` (các đối số ngăn bởi `\0`).
/// Nhận diện cả tiến trình `agy` chạy trực tiếp lẫn tiến trình `agy` bọc trong `bwrap`.
pub(super) fn parse_running_agy_cmdline(bytes: &[u8]) -> Option<String> {
    if bytes.is_empty() {
        return None;
    }
    let cmdline = String::from_utf8_lossy(bytes);
    let mut parts: Vec<&str> = cmdline.split('\0').collect();
    while parts.last().is_some_and(|s| s.is_empty()) {
        parts.pop();
    }
    let agy_args = agy_args_slice(&parts)?;
    for i in 0..agy_args.len() {
        if agy_args[i] == "--conversation" && i + 1 < agy_args.len() {
            let cid = agy_args[i + 1].trim();
            if !cid.is_empty() {
                return Some(cid.to_string());
            }
        } else if let Some(rest) = agy_args[i].strip_prefix("--conversation=") {
            let cid = rest.trim();
            if !cid.is_empty() {
                return Some(cid.to_string());
            }
        }
    }
    None
}

/// Quét toàn bộ /proc để tìm danh sách các conversation_id của các tiến trình agy CLI
/// (cả chạy trực tiếp lẫn bọc `bwrap`) đang thực sự chạy trên hệ thống.
pub fn scan_running_agy_conversations() -> std::collections::HashSet<String> {
    let mut running_ids = std::collections::HashSet::new();
    let proc_dir = match fs::read_dir("/proc") {
        Ok(d) => d,
        Err(_) => return running_ids,
    };

    for entry in proc_dir.flatten() {
        let file_name = entry.file_name();
        let name_str = file_name.to_string_lossy();
        if !name_str.chars().all(|c| c.is_ascii_digit()) {
            continue;
        }

        let cmdline_path = entry.path().join("cmdline");
        if let Ok(bytes) = fs::read(&cmdline_path) {
            if let Some(cid) = parse_running_agy_cmdline(&bytes) {
                running_ids.insert(cid);
            }
        }
    }
    running_ids
}

#[cfg(test)]
mod tests {
    use super::*;

    fn nul_join(args: &[&str]) -> Vec<u8> {
        let mut out = Vec::new();
        for a in args {
            out.extend_from_slice(a.as_bytes());
            out.push(0);
        }
        out
    }

    #[test]
    fn detects_direct_agy_conversation_flag() {
        let cmd1 = nul_join(&[
            "/home/john/.local/bin/agy",
            "-p",
            "hello",
            "--conversation",
            "conv-direct-1",
        ]);
        assert_eq!(
            parse_running_agy_cmdline(&cmd1).as_deref(),
            Some("conv-direct-1")
        );

        let cmd2 = nul_join(&["agy", "--conversation=conv-direct-2", "-p", "hi"]);
        assert_eq!(
            parse_running_agy_cmdline(&cmd2).as_deref(),
            Some("conv-direct-2")
        );
    }

    #[test]
    fn detects_bwrap_wrapped_agy_with_double_dash() {
        let cmd = nul_join(&[
            "/usr/bin/bwrap",
            "--die-with-parent",
            "--unshare-pid",
            "--ro-bind",
            "/",
            "/",
            "--bind",
            "/home/john/.local/share/muop-agent/agy-sandboxes/sb-1/home",
            "/home/john",
            "--ro-bind",
            "/home/john/.local/bin/agy",
            "/home/john/.local/bin/agy",
            "--",
            "/home/john/.local/bin/agy",
            "-p",
            "fix bug",
            "--conversation",
            "conv-sb-1",
        ]);
        assert_eq!(
            parse_running_agy_cmdline(&cmd).as_deref(),
            Some("conv-sb-1")
        );
    }

    #[test]
    fn detects_bwrap_wrapped_agy_without_double_dash() {
        let cmd = nul_join(&[
            "bwrap",
            "--unshare-pid",
            "--ro-bind",
            "/home/john/.local/bin/agy",
            "/tmp/agy",
            "--tmpfs",
            "/tmp",
            "/tmp/agy",
            "--conversation=conv-sb-2",
        ]);
        assert_eq!(
            parse_running_agy_cmdline(&cmd).as_deref(),
            Some("conv-sb-2")
        );
    }

    #[test]
    fn ignores_non_agy_commands_even_inside_bwrap() {
        let bwrap_bash = nul_join(&[
            "/usr/bin/bwrap",
            "--unshare-pid",
            "--ro-bind",
            "/home/john/.local/bin/agy",
            "/tmp/agy",
            "--",
            "/bin/bash",
            "-c",
            "echo --conversation fake-1",
        ]);
        assert_eq!(parse_running_agy_cmdline(&bwrap_bash), None);

        let grep = nul_join(&["grep", "agy", "--conversation", "fake-2"]);
        assert_eq!(parse_running_agy_cmdline(&grep), None);

        let hub_only = nul_join(&[
            "/usr/bin/bwrap",
            "--unshare-pid",
            "--",
            "/tmp/agy",
            "--hub",
            "--hub-port=47931",
        ]);
        assert_eq!(parse_running_agy_cmdline(&hub_only), None);
    }
}
