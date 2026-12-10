//! Kiểm tra (analyze / build / test) trên máy chính sau khi máy phụ sửa xong project.
//!
//! Máy phụ làm việc trên project của máy chính qua mount, nên file đã nằm trên đĩa máy chính. Máy chính
//! có đủ công cụ và đúng bản mã, nên lệnh kiểm tra chạy ở đó qua API SSH có sẵn (`POST /api/ssh/exec`).
//! Máy chính tự suy ra lệnh từ các tệp manifest của project rồi đưa vào khối ngữ cảnh gửi cho máy phụ.

use std::path::Path;

use serde_json::json;

/// Thời gian chờ mỗi lệnh kiểm tra trên máy chính (giây): build và test có thể rất lâu
const VERIFY_TIMEOUT_SECS: u64 = 1200;

/// Một lệnh kiểm tra cần chạy trên máy chính
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VerifyStep {
    /// `analyze` | `build` | `test`
    pub stage: &'static str,
    /// Thư mục tương đối trong project nơi chạy lệnh (rỗng = gốc project)
    pub dir: String,
    /// Lệnh shell, không kèm `cd`
    pub command: String,
}

/// Thông tin máy chính gửi cho máy phụ để gọi API kiểm tra
#[derive(Debug, Clone)]
pub struct OriginVerify {
    /// Địa chỉ máy chính mà máy phụ gọi được, ví dụ `http://192.168.31.96:8787`
    pub base_url: String,
    /// id của mục "Máy này" trong bảng `ssh_hosts` của máy chính
    pub host_id: i64,
    /// Đường dẫn project trên máy chính (nơi lệnh kiểm tra chạy)
    pub project_path: String,
    pub steps: Vec<VerifyStep>,
}

/// Suy ra lệnh analyze / build / test từ các manifest của project.
/// Thứ tự: analyze, build, test; trong mỗi nhóm đi theo thứ tự thư mục.
pub fn detect_verify_steps(project: &Path) -> Vec<VerifyStep> {
    let makefile = std::fs::read_to_string(project.join("Makefile")).unwrap_or_default();
    let has_make_analyze = makefile.lines().any(|l| l.starts_with("analyze:"));

    let mut analyze = Vec::new();
    let mut build = Vec::new();
    let mut test = Vec::new();

    if has_make_analyze {
        analyze.push(step("analyze", "", "make analyze"));
    }

    // Cargo: gốc hoặc thư mục `server/` (kiến trúc của muop-agent)
    for dir in ["", "server"] {
        if project.join(dir).join("Cargo.toml").is_file() {
            build.push(step("build", dir, "cargo check"));
            test.push(step("test", dir, "cargo test"));
        }
    }

    if project.join("pubspec.yaml").is_file() {
        if !has_make_analyze {
            analyze.push(step("analyze", "", "flutter analyze"));
        }
        test.push(step("test", "", "flutter test"));
    }

    if project.join("go.mod").is_file() {
        if !has_make_analyze {
            analyze.push(step("analyze", "", "go vet ./..."));
        }
        build.push(step("build", "", "go build ./..."));
        test.push(step("test", "", "go test ./..."));
    }

    let mut out = analyze;
    out.extend(build);
    out.extend(test);
    out
}

fn step(stage: &'static str, dir: &str, command: &str) -> VerifyStep {
    VerifyStep {
        stage,
        dir: dir.to_string(),
        command: command.to_string(),
    }
}

/// Nhãn tiếng Việt của từng giai đoạn trong khối hướng dẫn
fn stage_label(stage: &str) -> &'static str {
    match stage {
        "analyze" => "phân tích tĩnh",
        "build" => "build",
        _ => "test",
    }
}

/// Quote một đường dẫn cho shell (đặt trong dấu nháy đơn, escape dấu nháy đơn bên trong)
pub fn sh_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\\''"))
}

/// PATH bổ sung cho lệnh chạy qua API SSH. Shell `-i -c` của API không nạp `~/.bashrc` (file đó thoát
/// sớm khi không có PS1) nên thiếu `~/.cargo/bin`, `~/flutter/bin`; thêm vào đây để công cụ luôn tìm thấy.
const TOOL_PATH_PREFIX: &str =
    "export PATH=\"$HOME/.cargo/bin:$HOME/flutter/bin:$HOME/go/bin:$PATH\"";

/// Dòng lệnh đầy đủ chạy trên máy chính: chỉnh PATH, vào đúng thư mục rồi chạy lệnh kiểm tra
pub fn command_line(project_path: &str, step: &VerifyStep) -> String {
    let dir = if step.dir.is_empty() {
        project_path.to_string()
    } else {
        format!("{}/{}", project_path.trim_end_matches('/'), step.dir)
    };
    format!(
        "{TOOL_PATH_PREFIX} && cd {} && {}",
        sh_quote(&dir),
        step.command
    )
}

/// Địa chỉ máy chính mà máy phụ có thể gọi: ưu tiên IP LAN cùng dải với máy phụ.
pub fn origin_base_url(peer_url: &str) -> String {
    let port = crate::scanner::listen_port();
    let peer_host = host_of(peer_url);
    let ips = crate::scanner::detect_lan_ips();
    let same_subnet = |ip: &&String| {
        let a: Vec<&str> = ip.split('.').take(3).collect();
        let b: Vec<&str> = peer_host.split('.').take(3).collect();
        a.len() == 3 && a == b
    };
    let ip = ips
        .iter()
        .find(same_subnet)
        .or_else(|| ips.first())
        .cloned()
        .unwrap_or_else(|| "127.0.0.1".to_string());
    format!("http://{ip}:{port}")
}

/// Host của một URL `http://host:port` (chuỗi rỗng nếu không đọc được)
fn host_of(url: &str) -> String {
    let rest = url.split("://").nth(1).unwrap_or(url);
    rest.split(['/', ':']).next().unwrap_or("").to_string()
}

/// Khối quy tắc làm việc đưa vào prompt bàn giao. Máy phụ ghi nhớ quy tắc này suốt cuộc hội thoại
/// (nằm trong lịch sử của conversation trên máy phụ), nên các lượt sau không nhắc lại.
///
/// Sửa file: làm trực tiếp trên ổ mount (máy chính nhận thay đổi qua mount, không cần SSH).
/// Mọi thao tác khác trên máy chính: qua API SSH `POST /api/ssh/exec`.
///
/// Kèm theo, khi project có manifest: danh sách lệnh analyze/build/test để chạy qua API SSH.
pub fn verify_section(v: &OriginVerify) -> String {
    let base = v.base_url.trim_end_matches('/');
    let mut out = format!(
        "\nQuy tắc làm việc với máy chính (áp dụng suốt cuộc hội thoại này, bạn tự ghi nhớ, không cần hỏi lại):\n\
         - Sửa file (tạo, sửa, xóa, đổi tên): làm trực tiếp trong thư mục project đang mount trên máy này. Ổ mount tự đồng bộ sang máy chính, KHÔNG dùng API SSH để sửa file.\n\
         - Mọi thao tác khác trên máy chính (build, test, phân tích tĩnh, git, cài đặt, chạy lệnh shell): gọi API SSH của máy chính `POST {base}/api/ssh/exec`, không chạy trực tiếp trên máy này.\n"
    );
    if v.steps.is_empty() {
        return out;
    }
    out.push_str(
        "- Các lệnh kiểm tra của project (mỗi bước một lệnh curl, chạy theo thứ tự khi cần kiểm tra, đọc ok, exitCode, stdout, stderr):\n",
    );
    for step in &v.steps {
        let body = json!({
            "hostId": v.host_id,
            "command": command_line(&v.project_path, step),
            "timeoutSecs": VERIFY_TIMEOUT_SECS,
        })
        .to_string();
        out.push_str(&format!(
            "  [{label}] curl -s -X POST '{base}/api/ssh/exec' -H 'Content-Type: application/json' --data-binary @- <<'JSON'\n{body}\nJSON\n",
            label = stage_label(step.stage),
        ));
    }
    out.push_str(
        "- Nếu một bước lỗi: đọc stderr, sửa mã bằng cách sửa file trong thư mục mount, rồi chạy lại đúng bước đó qua API SSH.\n\
         - Khi xong, báo người dùng bước nào đạt, bước nào còn lỗi, và lỗi chính.\n",
    );
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::chat::attachments::{strip_bridge_context, BRIDGE_CONTEXT_START};

    fn temp_project(name: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("muop-verify-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn detects_make_analyze_cargo_in_server_and_flutter_tests() {
        let dir = temp_project("muop");
        std::fs::write(dir.join("Makefile"), "analyze:\n\tflutter analyze\n").unwrap();
        std::fs::create_dir_all(dir.join("server")).unwrap();
        std::fs::write(dir.join("server/Cargo.toml"), "[package]\n").unwrap();
        std::fs::write(dir.join("pubspec.yaml"), "name: x\n").unwrap();
        let steps = detect_verify_steps(&dir);
        let cmds: Vec<(&str, &str, &str)> = steps
            .iter()
            .map(|s| (s.stage, s.dir.as_str(), s.command.as_str()))
            .collect();
        assert_eq!(
            cmds,
            vec![
                ("analyze", "", "make analyze"),
                ("build", "server", "cargo check"),
                ("test", "server", "cargo test"),
                ("test", "", "flutter test"),
            ]
        );
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn flutter_analyze_is_used_when_makefile_has_no_analyze_target() {
        let dir = temp_project("flutter");
        std::fs::write(dir.join("pubspec.yaml"), "name: x\n").unwrap();
        let steps = detect_verify_steps(&dir);
        assert_eq!(steps[0].command, "flutter analyze");
        assert_eq!(steps[1].command, "flutter test");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn project_without_manifest_has_no_steps() {
        let dir = temp_project("empty");
        assert!(detect_verify_steps(&dir).is_empty());
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn command_line_quotes_paths_with_spaces_and_quotes() {
        let step = VerifyStep {
            stage: "test",
            dir: "server".into(),
            command: "cargo test".into(),
        };
        let line = command_line("/home/john/My project's", &step);
        assert!(line.ends_with("&& cd '/home/john/My project'\\''s/server' && cargo test"));
        assert!(line.starts_with(TOOL_PATH_PREFIX));
    }

    #[test]
    fn section_contains_parseable_api_calls_for_each_step() {
        let v = OriginVerify {
            base_url: "http://192.168.31.96:8787".into(),
            host_id: 7,
            project_path: "/home/john/p".into(),
            steps: vec![
                step("analyze", "", "make analyze"),
                step("test", "server", "cargo test"),
            ],
        };
        let section = verify_section(&v);
        assert!(section.contains("curl -s -X POST 'http://192.168.31.96:8787/api/ssh/exec'"));
        let bodies: Vec<&str> = section
            .split("<<'JSON'\n")
            .skip(1)
            .map(|rest| rest.split("\nJSON").next().unwrap())
            .collect();
        assert_eq!(bodies.len(), 2);
        let first: serde_json::Value = serde_json::from_str(bodies[0]).unwrap();
        assert_eq!(first["hostId"], 7);
        assert!(first["command"]
            .as_str()
            .unwrap()
            .ends_with("&& cd '/home/john/p' && make analyze"));
        assert_eq!(first["timeoutSecs"], VERIFY_TIMEOUT_SECS);
        let second: serde_json::Value = serde_json::from_str(bodies[1]).unwrap();
        assert!(second["command"]
            .as_str()
            .unwrap()
            .ends_with("&& cd '/home/john/p/server' && cargo test"));
    }

    #[test]
    fn empty_steps_still_carry_work_rules_without_curl_commands() {
        // Project không có manifest: không có lệnh kiểm tra, nhưng quy tắc làm việc vẫn phải có
        let v = OriginVerify {
            base_url: "http://x:1".into(),
            host_id: 1,
            project_path: "/p".into(),
            steps: vec![],
        };
        let section = verify_section(&v);
        assert!(section.contains("/api/ssh/exec"));
        assert!(!section.contains("curl"));
    }

    #[test]
    fn work_rules_say_edit_through_mount_and_other_work_through_ssh() {
        let v = OriginVerify {
            base_url: "http://192.168.31.96:8787/".into(),
            host_id: 8,
            project_path: "/p".into(),
            steps: vec![step("test", "", "cargo test")],
        };
        let section = verify_section(&v);
        assert!(section.contains("Quy tắc làm việc với máy chính"));
        assert!(section.contains("KHÔNG dùng API SSH để sửa file"));
        assert!(section.contains("POST http://192.168.31.96:8787/api/ssh/exec"));
        assert!(!section.contains("cung cấp lệnh"));
        assert!(!section.contains("sau khi bạn sửa xong"));
    }

    #[test]
    fn section_stays_inside_bridge_context_block() {
        // Khối ngữ cảnh bị gỡ khỏi bong bóng chat: hướng dẫn kiểm tra không được lộ ra người dùng
        let v = OriginVerify {
            base_url: "http://x:1".into(),
            host_id: 1,
            project_path: "/p".into(),
            steps: vec![step("build", "", "cargo check")],
        };
        let wrapped = format!(
            "{BRIDGE_CONTEXT_START}\nngữ cảnh{}\n[/Ngữ cảnh tiếp tục từ máy khác]\n\nSửa lỗi A",
            verify_section(&v)
        );
        assert_eq!(strip_bridge_context(&wrapped), "Sửa lỗi A");
    }

    #[test]
    fn delta_prompt_carries_verify_block_even_without_new_turns() {
        let v = OriginVerify {
            base_url: "http://192.168.31.96:8787".into(),
            host_id: 1,
            project_path: "/p".into(),
            steps: vec![step("test", "", "cargo test")],
        };
        let prompt = crate::bridge::continuation::build_delta_prompt(
            &[],
            "máy chính",
            Some(&v),
            "Sửa lỗi B",
        );
        assert!(prompt.starts_with(BRIDGE_CONTEXT_START));
        assert!(prompt.contains("/api/ssh/exec"));
        assert_eq!(strip_bridge_context(&prompt), "Sửa lỗi B");
        // Không có lượt mới và không có máy chính: giữ nguyên nội dung người dùng
        let plain =
            crate::bridge::continuation::build_delta_prompt(&[], "máy chính", None, "Sửa lỗi B");
        assert_eq!(plain, "Sửa lỗi B");
    }

    #[test]
    fn host_of_reads_ip_from_url() {
        assert_eq!(host_of("http://192.168.31.149:8787/api"), "192.168.31.149");
        assert_eq!(host_of("192.168.1.5:8787"), "192.168.1.5");
    }
}
