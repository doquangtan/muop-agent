//! Trạng thái git của project (so với HEAD đang checkout): tô màu explorer và hiển thị danh sách Git Changes thật.

use std::collections::HashMap;
use std::fs;
use std::path::Path;
use std::process::Command;

use axum::extract::Query;
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::Json;
use serde::Serialize;

/// Số mục tối đa trả về (repo rất lớn với nhiều file mới thì cắt bớt)
const MAX_ENTRIES: usize = 5000;
/// Giới hạn đọc file untracked để đếm số dòng thêm mới (2MB)
const MAX_UNTRACKED_COUNT_BYTES: u64 = 2 * 1024 * 1024;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GitFileChange {
    pub path: String,
    pub relative_path: String,
    /// "created" | "modified" | "deleted" | "renamed"
    pub status: String,
    pub staged: bool,
    pub unstaged: bool,
    pub added_lines: u32,
    pub removed_lines: u32,
    pub is_binary: bool,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GitStatusResponse {
    pub ok: bool,
    /// false nếu thư mục không nằm trong git repository
    pub is_repo: bool,
    /// Đường dẫn tuyệt đối → "created" | "modified" | "deleted"
    pub kinds: HashMap<String, String>,
    /// Đường dẫn gốc kho git (`git rev-parse --show-toplevel`)
    pub repo_root: String,
    /// Nhánh hiện tại
    pub branch: String,
    /// Danh sách đầy đủ các tệp đang thay đổi so với HEAD (gồm cả untracked)
    pub changes: Vec<GitFileChange>,
    pub total_added_lines: u32,
    pub total_removed_lines: u32,
    pub truncated: bool,
    pub error: String,
}

impl GitStatusResponse {
    fn not_repo() -> Self {
        Self {
            ok: true,
            is_repo: false,
            kinds: HashMap::new(),
            repo_root: String::new(),
            branch: String::new(),
            changes: Vec::new(),
            total_added_lines: 0,
            total_removed_lines: 0,
            truncated: false,
            error: String::new(),
        }
    }

    fn failure(message: &str) -> Self {
        Self {
            ok: false,
            is_repo: false,
            kinds: HashMap::new(),
            repo_root: String::new(),
            branch: String::new(),
            changes: Vec::new(),
            total_added_lines: 0,
            total_removed_lines: 0,
            truncated: false,
            error: message.to_string(),
        }
    }
}

/// Phân loại một cặp ký tự trạng thái của `git status --porcelain` cho map `kinds` (giữ tương thích explorer)
fn classify(x: char, y: char) -> &'static str {
    if x == '?' || y == '?' || x == 'A' {
        "created"
    } else if x == 'D' || y == 'D' {
        "deleted"
    } else {
        "modified"
    }
}

/// Phân loại chi tiết hơn cho danh sách `changes` (có thêm `"renamed"`)
fn classify_change_status(x: char, y: char) -> &'static str {
    if x == 'R' || y == 'R' {
        "renamed"
    } else {
        classify(x, y)
    }
}

fn run_git(dir: &Path, args: &[&str]) -> Option<std::process::Output> {
    Command::new("git")
        .args(args)
        .current_dir(dir)
        .output()
        .ok()
}

/// Đọc nhánh hiện tại, kể cả khi repo mới `git init` chưa có commit nào (unborn HEAD)
fn current_branch(dir: &Path) -> String {
    if let Some(out) = run_git(dir, &["rev-parse", "--abbrev-ref", "HEAD"]) {
        if out.status.success() {
            let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
            if !s.is_empty() && s != "HEAD" {
                return s;
            }
        }
    }
    if let Some(out) = run_git(dir, &["symbolic-ref", "--short", "HEAD"]) {
        if out.status.success() {
            let s = String::from_utf8_lossy(&out.stdout).trim().to_string();
            if !s.is_empty() {
                return s;
            }
        }
    }
    String::new()
}

/// Phân tích `git diff --numstat -z` thành map: relative_path -> (added, removed, is_binary)
fn parse_numstat_z(raw: &[u8]) -> HashMap<String, (u32, u32, bool)> {
    let mut stats: HashMap<String, (u32, u32, bool)> = HashMap::new();
    let mut parts = raw.split(|b| *b == 0);
    while let Some(part) = parts.next() {
        if part.is_empty() {
            continue;
        }
        let s = String::from_utf8_lossy(part);
        let mut fields = s.splitn(3, '\t');
        let Some(added_s) = fields.next() else {
            continue;
        };
        let Some(removed_s) = fields.next() else {
            continue;
        };
        let Some(path_s) = fields.next() else {
            continue;
        };
        let is_binary = added_s == "-" || removed_s == "-";
        let added = added_s.parse::<u32>().unwrap_or(0);
        let removed = removed_s.parse::<u32>().unwrap_or(0);

        // Với đổi tên ở chế độ -z, git xuất: "<added>\t<removed>\t\0<old_path>\0<new_path>\0"
        let rel_path = if path_s.is_empty() {
            let _old = parts.next();
            match parts.next() {
                Some(new_p) if !new_p.is_empty() => String::from_utf8_lossy(new_p).into_owned(),
                _ => continue,
            }
        } else {
            path_s.to_string()
        };

        let entry = stats.entry(rel_path).or_insert((0, 0, false));
        entry.0 = entry.0.saturating_add(added);
        entry.1 = entry.1.saturating_add(removed);
        entry.2 |= is_binary;
    }
    stats
}

/// Đếm số dòng của tệp untracked (trả về `(lines, is_binary)`)
fn count_untracked_file_lines(abs_path: &Path) -> (u32, bool) {
    let Ok(meta) = fs::metadata(abs_path) else {
        return (0, false);
    };
    if !meta.is_file() {
        return (0, false);
    }
    if meta.len() == 0 {
        return (0, false);
    }
    if meta.len() > MAX_UNTRACKED_COUNT_BYTES {
        return (0, true);
    }
    let Ok(bytes) = fs::read(abs_path) else {
        return (0, false);
    };
    if bytes.iter().take(512).any(|&b| b == 0) {
        return (0, true);
    }
    let text = String::from_utf8_lossy(&bytes);
    (text.lines().count() as u32, false)
}

/// Trạng thái git của project. Chạy trong spawn_blocking vì gọi tiến trình git.
pub fn compute_git_status(project_path: &str) -> GitStatusResponse {
    let dir = Path::new(project_path);
    if !dir.is_dir() {
        return GitStatusResponse::failure("Thư mục project không tồn tại");
    }

    let top = match run_git(dir, &["rev-parse", "--show-toplevel"]) {
        Some(out) if out.status.success() => {
            String::from_utf8_lossy(&out.stdout).trim().to_string()
        }
        _ => return GitStatusResponse::not_repo(),
    };

    let branch = current_branch(Path::new(&top));

    let Some(out) = run_git(
        Path::new(&top),
        &["status", "--porcelain=v1", "-z", "--untracked-files=all"],
    ) else {
        return GitStatusResponse::failure("Không chạy được git status");
    };
    if !out.status.success() {
        return GitStatusResponse::failure("git status trả lỗi");
    }

    let has_head = run_git(Path::new(&top), &["rev-parse", "--verify", "HEAD"])
        .is_some_and(|o| o.status.success());

    let mut numstat: HashMap<String, (u32, u32, bool)> = if has_head {
        run_git(Path::new(&top), &["diff", "HEAD", "--numstat", "-z"])
            .filter(|o| o.status.success())
            .map(|o| parse_numstat_z(&o.stdout))
            .unwrap_or_default()
    } else {
        let mut s = run_git(Path::new(&top), &["diff", "--cached", "--numstat", "-z"])
            .filter(|o| o.status.success())
            .map(|o| parse_numstat_z(&o.stdout))
            .unwrap_or_default();
        if let Some(work) =
            run_git(Path::new(&top), &["diff", "--numstat", "-z"]).filter(|o| o.status.success())
        {
            for (k, v) in parse_numstat_z(&work.stdout) {
                let e = s.entry(k).or_insert((0, 0, false));
                e.0 = e.0.saturating_add(v.0);
                e.1 = e.1.saturating_add(v.1);
                e.2 |= v.2;
            }
        }
        s
    };

    let mut kinds = HashMap::new();
    let mut changes = Vec::new();
    let mut total_added_lines: u32 = 0;
    let mut total_removed_lines: u32 = 0;
    let mut truncated = false;
    let top_trimmed = top.trim_end_matches('/');

    // Định dạng -z: "XY <path>\0"; với đổi tên/sao chép còn thêm "<path cũ>\0"
    let mut tokens = out.stdout.split(|b| *b == 0).filter(|t| !t.is_empty());
    while let Some(token) = tokens.next() {
        if token.len() < 4 {
            continue;
        }
        let x = token[0] as char;
        let y = token[1] as char;
        let rel = String::from_utf8_lossy(&token[3..])
            .trim_end_matches('/')
            .to_string();
        if x == 'R' || x == 'C' {
            // Bỏ qua đường dẫn cũ của mục đổi tên
            tokens.next();
        }
        if kinds.len() >= MAX_ENTRIES {
            truncated = true;
            break;
        }
        let abs = format!("{}/{}", top_trimmed, rel);
        let kind = classify(x, y);
        let status = classify_change_status(x, y);
        kinds.insert(abs.clone(), kind.to_string());

        let is_untracked = x == '?' && y == '?';
        let staged = x != ' ' && x != '?';
        let unstaged = y != ' ' || is_untracked;

        let (added_lines, removed_lines, is_binary) = if let Some(stat) = numstat.remove(&rel) {
            stat
        } else if is_untracked {
            let (lines, bin) = count_untracked_file_lines(Path::new(&abs));
            (lines, 0, bin)
        } else {
            (0, 0, false)
        };

        total_added_lines = total_added_lines.saturating_add(added_lines);
        total_removed_lines = total_removed_lines.saturating_add(removed_lines);

        changes.push(GitFileChange {
            path: abs,
            relative_path: rel,
            status: status.to_string(),
            staged,
            unstaged,
            added_lines,
            removed_lines,
            is_binary,
        });
    }

    changes.sort_by(|a, b| a.relative_path.cmp(&b.relative_path));

    GitStatusResponse {
        ok: true,
        is_repo: true,
        kinds,
        repo_root: top,
        branch,
        changes,
        total_added_lines,
        total_removed_lines,
        truncated,
        error: String::new(),
    }
}

/// `GET /api/git/status?projectPath=<đường dẫn project>`
pub async fn handle_git_status(Query(params): Query<HashMap<String, String>>) -> Response {
    let project = params
        .get("projectPath")
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let Some(project) = project else {
        return (
            StatusCode::BAD_REQUEST,
            Json(GitStatusResponse::failure("Thiếu projectPath")),
        )
            .into_response();
    };
    // Thư mục mount đã mất kết nối: trả lỗi ngay, không để `git` treo chờ máy gửi
    if !crate::fsmount::mount_reachable(&project) {
        return (
            StatusCode::OK,
            Json(GitStatusResponse::failure(
                "Thư mục mount đã mất kết nối với máy gửi",
            )),
        )
            .into_response();
    }
    let result = tokio::task::spawn_blocking(move || compute_git_status(&project))
        .await
        .unwrap_or_else(|e| GitStatusResponse::failure(&format!("Lỗi nội bộ: {e}")));
    (StatusCode::OK, Json(result)).into_response()
}

#[cfg(test)]
mod tests {
    use super::{classify, compute_git_status, parse_numstat_z};
    use std::fs;
    use std::process::Command;

    #[test]
    fn maps_porcelain_codes() {
        assert_eq!(classify('?', '?'), "created");
        assert_eq!(classify('A', 'M'), "created");
        assert_eq!(classify(' ', 'M'), "modified");
        assert_eq!(classify('M', ' '), "modified");
        assert_eq!(classify(' ', 'D'), "deleted");
    }

    #[test]
    fn parses_numstat_z_including_rename_and_binary() {
        let raw = b"12\t3\tsrc/main.rs\0-\t-\tassets/logo.png\05\t2\t\0old.rs\0new.rs\0";
        let stats = parse_numstat_z(raw);
        assert_eq!(stats.get("src/main.rs"), Some(&(12, 3, false)));
        assert_eq!(stats.get("assets/logo.png"), Some(&(0, 0, true)));
        assert_eq!(stats.get("new.rs"), Some(&(5, 2, false)));
    }

    #[test]
    fn compute_git_status_reports_modified_untracked_and_deleted_with_line_counts() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = std::env::temp_dir().join(format!(
            "muop_git_status_test_{}_{}",
            std::process::id(),
            nanos
        ));
        fs::create_dir_all(&root).unwrap();
        let run = |args: &[&str]| {
            let out = Command::new("git")
                .args(args)
                .current_dir(&root)
                .output()
                .unwrap();
            assert!(
                out.status.success(),
                "git {:?} failed: {}",
                args,
                String::from_utf8_lossy(&out.stderr)
            );
        };
        run(&["init", "-b", "main"]);
        run(&["config", "user.name", "Test"]);
        run(&["config", "user.email", "test@example.com"]);

        fs::write(root.join("a.txt"), "line1\nline2\n").unwrap();
        fs::write(root.join("gone.txt"), "bye1\nbye2\nbye3\n").unwrap();
        run(&["add", "-A"]);
        run(&["commit", "-m", "initial"]);

        // Sửa a.txt (+2, -1), xóa gone.txt (-3), tạo mới new.txt (+4)
        fs::write(root.join("a.txt"), "line1\nchanged\nextra\n").unwrap();
        fs::remove_file(root.join("gone.txt")).unwrap();
        fs::write(root.join("new.txt"), "n1\nn2\nn3\nn4\n").unwrap();

        let status = compute_git_status(root.to_str().unwrap());
        let _ = fs::remove_dir_all(&root);
        assert!(status.ok);
        assert!(status.is_repo);
        assert_eq!(status.branch, "main");
        assert_eq!(status.changes.len(), 3);

        let a = status
            .changes
            .iter()
            .find(|c| c.relative_path == "a.txt")
            .unwrap();
        assert_eq!(a.status, "modified");
        assert_eq!((a.added_lines, a.removed_lines), (2, 1));

        let gone = status
            .changes
            .iter()
            .find(|c| c.relative_path == "gone.txt")
            .unwrap();
        assert_eq!(gone.status, "deleted");
        assert_eq!((gone.added_lines, gone.removed_lines), (0, 3));

        let created = status
            .changes
            .iter()
            .find(|c| c.relative_path == "new.txt")
            .unwrap();
        assert_eq!(created.status, "created");
        assert_eq!((created.added_lines, created.removed_lines), (4, 0));

        assert_eq!(status.total_added_lines, 6);
        assert_eq!(status.total_removed_lines, 4);
    }
}
