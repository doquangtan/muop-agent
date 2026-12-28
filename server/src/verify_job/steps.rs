//! Suy ra các lệnh kiểm tra (analyze / build / test) của một project từ các tệp manifest.

use std::path::Path;

/// Một lệnh kiểm tra cần chạy
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VerifyStep {
    /// `analyze` | `build` | `test`
    pub stage: &'static str,
    /// Thư mục tương đối trong project nơi chạy lệnh (rỗng = gốc project)
    pub dir: String,
    /// Lệnh shell, không kèm `cd`
    pub command: String,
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

#[cfg(test)]
mod tests {
    use super::*;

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
}
