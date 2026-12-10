//! Job kiểm tra (analyze / build / test) của project trên máy này, dùng cho các tool MCP `verify_*`.
//!
//! - Lệnh chạy là các bước suy ra từ manifest của project (`bridge::verify::detect_verify_steps`).
//!   Client không truyền lệnh vào.
//! - Chỉ chạy khi các manifest/cấu hình công cụ khớp git HEAD: nếu không, một lệnh `make` hay build
//!   script đã bị sửa qua mount có thể chạy mã tùy ý.
//! - Mỗi project chỉ có một job tại một thời điểm.
//! - Log ghi ra `app_data_dir()/verify/<id>.log`; trạng thái giữ trong bộ nhớ (mất khi server restart).

use std::collections::HashMap;
use std::fs::OpenOptions;
use std::io::{Read, Seek, SeekFrom, Write};
use std::os::unix::process::CommandExt;
use std::path::{Component, Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{
    atomic::{AtomicU64, Ordering},
    Mutex, MutexGuard, OnceLock,
};
use std::time::{Duration, Instant};

use serde::Serialize;
use serde_json::{json, Value};

pub mod route;

use crate::bridge::verify::{detect_verify_steps, VerifyStep};

/// Tổng thời gian tối đa của một job (mọi bước cộng lại)
const JOB_TIMEOUT: Duration = Duration::from_secs(30 * 60);
/// Sau SIGTERM chờ bao lâu rồi gửi SIGKILL
const KILL_GRACE: Duration = Duration::from_secs(4);
const POLL: Duration = Duration::from_millis(200);
/// Số dòng cuối log trả về trong trạng thái
const TAIL_LINES: usize = 200;
const TAIL_BYTES: u64 = 64 * 1024;

/// Các tệp quyết định lệnh chạy hoặc cấu hình công cụ. Khác git HEAD thì không chạy job.
/// Lưu ý: không bao gồm tệp `*.mk` hay file được include gián tiếp (giới hạn đã biết).
pub const GUARDED_FILES: &[&str] = &[
    "Makefile",
    "Cargo.toml",
    "server/Cargo.toml",
    "build.rs",
    "server/build.rs",
    ".cargo/config.toml",
    "server/.cargo/config.toml",
    "rust-toolchain.toml",
    "pubspec.yaml",
    "go.mod",
];

#[derive(Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StepStatus {
    pub stage: String,
    pub dir: String,
    pub command: String,
    /// pending | running | passed | failed | skipped | cancelled
    pub state: String,
    pub exit_code: Option<i32>,
}

struct Job {
    steps: Vec<StepStatus>,
    /// running | passed | failed | cancelled
    state: String,
    log: PathBuf,
    started_at: String,
    finished_at: Option<String>,
    /// Nhóm tiến trình của bước đang chạy (để dừng cả cây tiến trình)
    pgid: Option<u32>,
    cancel: bool,
}

static JOBS: OnceLock<Mutex<HashMap<String, Job>>> = OnceLock::new();
/// project -> id job đang chạy trên project đó
static BUSY: OnceLock<Mutex<HashMap<PathBuf, String>>> = OnceLock::new();
static COUNTER: AtomicU64 = AtomicU64::new(0);

fn jobs() -> MutexGuard<'static, HashMap<String, Job>> {
    JOBS.get_or_init(|| Mutex::new(HashMap::new()))
        .lock()
        .unwrap_or_else(|e| e.into_inner())
}

fn busy() -> MutexGuard<'static, HashMap<PathBuf, String>> {
    BUSY.get_or_init(|| Mutex::new(HashMap::new()))
        .lock()
        .unwrap_or_else(|e| e.into_inner())
}

fn new_id() -> String {
    let n = COUNTER.fetch_add(1, Ordering::SeqCst);
    format!("{}-{n}", chrono::Utc::now().timestamp_millis())
}

/// Đường dẫn tuyệt đối, không có `..`. Trả về đường dẫn gốc để kiểm tra tiếp.
pub fn check_path_syntax(raw: &str) -> Result<PathBuf, String> {
    let p = Path::new(raw.trim());
    if raw.trim().is_empty() {
        return Err("Thiếu projectPath".into());
    }
    if !p.is_absolute() {
        return Err("projectPath phải là đường dẫn tuyệt đối".into());
    }
    if p.components().any(|c| matches!(c, Component::ParentDir)) {
        return Err("projectPath không được chứa ..".into());
    }
    Ok(p.to_path_buf())
}

/// Kiểm tra manifest so với git HEAD. Trả về lỗi liệt kê các tệp đã đổi hoặc chưa được theo dõi.
pub fn check_manifests_clean(project: &Path) -> Result<(), String> {
    let present: Vec<&str> = GUARDED_FILES
        .iter()
        .copied()
        .filter(|f| project.join(f).is_file())
        .collect();
    if present.is_empty() {
        return Ok(());
    }
    let out = Command::new("git")
        .arg("-C")
        .arg(project)
        .args(["status", "--porcelain", "--untracked-files=all", "--"])
        .args(&present)
        .output()
        .map_err(|e| format!("Không chạy được git: {e}"))?;
    if !out.status.success() {
        return Err("Project không phải git repository nên không kiểm tra được manifest".into());
    }
    let changed: Vec<String> = String::from_utf8_lossy(&out.stdout)
        .lines()
        .map(|l| l.get(3..).unwrap_or(l).trim().to_string())
        .filter(|l| !l.is_empty())
        .collect();
    if changed.is_empty() {
        Ok(())
    } else {
        Err(format!(
            "Manifest khác git HEAD, không chạy kiểm tra: {}. Hãy commit hoặc hoàn tác rồi thử lại.",
            changed.join(", ")
        ))
    }
}

/// Giữ chỗ project cho một job. Lỗi nếu đang có job khác chạy trên project này.
fn acquire_project(project: &Path, id: &str) -> Result<(), String> {
    let mut map = busy();
    if let Some(other) = map.get(project) {
        return Err(format!("Project đang có job chạy: {other}"));
    }
    map.insert(project.to_path_buf(), id.to_string());
    Ok(())
}

fn release_project(project: &Path) {
    busy().remove(project);
}

fn log_dir() -> PathBuf {
    crate::infra::paths::app_data_dir().join("verify")
}

fn steps_status(steps: &[VerifyStep]) -> Vec<StepStatus> {
    steps
        .iter()
        .map(|s| StepStatus {
            stage: s.stage.to_string(),
            dir: s.dir.clone(),
            command: s.command.clone(),
            state: "pending".into(),
            exit_code: None,
        })
        .collect()
}

/// Bắt đầu job trên máy này. Trả về `{ok, jobId, steps}` hoặc `{ok:false, error}`.
pub fn start_local(project_path: &str) -> Value {
    match start_inner(project_path, &log_dir()) {
        Ok(v) => v,
        Err(e) => json!({ "ok": false, "error": e }),
    }
}

fn start_inner(project_path: &str, log_root: &Path) -> Result<Value, String> {
    let raw = check_path_syntax(project_path)?;
    let project = raw
        .canonicalize()
        .map_err(|_| "Không tìm thấy thư mục project".to_string())?;
    if !project.is_dir() {
        return Err("projectPath không phải thư mục".into());
    }
    let root = crate::setup::workspace_root()
        .ok_or_else(|| "Chưa chọn thư mục project trong Khởi tạo".to_string())?;
    let root = root.canonicalize().unwrap_or(root);
    if !project.starts_with(&root) {
        return Err("Project nằm ngoài thư mục project đã chọn".into());
    }
    check_manifests_clean(&project)?;
    let steps = detect_verify_steps(&project);
    if steps.is_empty() {
        return Err(
            "Không có bước kiểm tra nào (cần Makefile có target analyze, Cargo.toml, pubspec.yaml hoặc go.mod)"
                .into(),
        );
    }
    let id = new_id();
    acquire_project(&project, &id)?;
    let log = log_root.join(format!("{id}.log"));
    let statuses = steps_status(&steps);
    let stage_view = statuses.clone();
    jobs().insert(
        id.clone(),
        Job {
            steps: statuses,
            state: "running".into(),
            log: log.clone(),
            started_at: chrono::Utc::now().to_rfc3339(),
            finished_at: None,
            pgid: None,
            cancel: false,
        },
    );
    let thread_id = id.clone();
    let lock_key = project.clone();
    std::thread::Builder::new()
        .name(format!("verify-{id}"))
        .spawn(move || run_job(thread_id, project, steps, log))
        .map_err(|e| {
            release_project(&lock_key);
            format!("Không tạo được luồng job: {e}")
        })?;
    Ok(json!({ "ok": true, "jobId": id, "steps": stage_view }))
}

fn set_step(id: &str, idx: usize, state: &str, exit_code: Option<i32>) {
    if let Some(job) = jobs().get_mut(id) {
        if let Some(step) = job.steps.get_mut(idx) {
            step.state = state.to_string();
            step.exit_code = exit_code;
        }
    }
}

fn mark_rest(id: &str, from: usize, state: &str) {
    if let Some(job) = jobs().get_mut(id) {
        for step in job.steps.iter_mut().skip(from) {
            step.state = state.to_string();
        }
    }
}

fn set_pgid(id: &str, pgid: Option<u32>) {
    if let Some(job) = jobs().get_mut(id) {
        job.pgid = pgid;
    }
}

fn is_cancelled(id: &str) -> bool {
    jobs().get(id).is_some_and(|j| j.cancel)
}

fn append_log(log: &Path, text: &str) {
    if let Ok(mut f) = OpenOptions::new().create(true).append(true).open(log) {
        let _ = f.write_all(text.as_bytes());
    }
}

fn signal_group(pgid: u32, sig: &str) {
    let _ = Command::new("kill")
        .args(["-s", sig, "--", &format!("-{pgid}")])
        .stderr(Stdio::null())
        .status();
}

enum StepOutcome {
    Exited(i32),
    Cancelled,
    TimedOut,
}

fn run_step(id: &str, step: &VerifyStep, dir: &Path, log: &Path, deadline: Instant) -> StepOutcome {
    let open = || OpenOptions::new().create(true).append(true).open(log);
    let (out, err) = match (open(), open()) {
        (Ok(a), Ok(b)) => (a, b),
        _ => return StepOutcome::Exited(-1),
    };
    let mut cmd = Command::new("sh");
    cmd.arg("-c")
        .arg(&step.command)
        .current_dir(dir)
        .env("PATH", crate::infra::tools::search_path())
        .stdin(Stdio::null())
        .stdout(Stdio::from(out))
        .stderr(Stdio::from(err))
        .process_group(0);
    let mut child = match cmd.spawn() {
        Ok(c) => c,
        Err(e) => {
            append_log(log, &format!("Không chạy được lệnh: {e}\n"));
            return StepOutcome::Exited(127);
        }
    };
    let pgid = child.id();
    set_pgid(id, Some(pgid));
    let mut term_at: Option<Instant> = None;
    let mut kill_sent = false;
    let mut reason: Option<StepOutcome> = None;
    loop {
        if let Ok(Some(status)) = child.try_wait() {
            set_pgid(id, None);
            return reason.unwrap_or_else(|| StepOutcome::Exited(status.code().unwrap_or(-1)));
        }
        if reason.is_none() {
            if is_cancelled(id) {
                reason = Some(StepOutcome::Cancelled);
            } else if Instant::now() >= deadline {
                reason = Some(StepOutcome::TimedOut);
            }
        }
        if reason.is_some() {
            match term_at {
                None => {
                    signal_group(pgid, "TERM");
                    term_at = Some(Instant::now());
                }
                Some(t) if !kill_sent && t.elapsed() >= KILL_GRACE => {
                    signal_group(pgid, "KILL");
                    kill_sent = true;
                }
                _ => {}
            }
        }
        std::thread::sleep(POLL);
    }
}

fn run_job(id: String, project: PathBuf, steps: Vec<VerifyStep>, log: PathBuf) {
    if let Some(dir) = log.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    let _ = std::fs::File::create(&log);
    let deadline = Instant::now() + JOB_TIMEOUT;
    let mut final_state = "passed";
    for (i, step) in steps.iter().enumerate() {
        if is_cancelled(&id) {
            mark_rest(&id, i, "cancelled");
            final_state = "cancelled";
            break;
        }
        if Instant::now() >= deadline {
            mark_rest(&id, i, "skipped");
            append_log(&log, "\n[Hết thời gian chờ của job]\n");
            final_state = "failed";
            break;
        }
        let dir = if step.dir.is_empty() {
            project.clone()
        } else {
            project.join(&step.dir)
        };
        set_step(&id, i, "running", None);
        append_log(
            &log,
            &format!("\n$ {}   (trong {})\n", step.command, dir.display()),
        );
        match run_step(&id, step, &dir, &log, deadline) {
            StepOutcome::Exited(0) => set_step(&id, i, "passed", Some(0)),
            StepOutcome::Exited(code) => {
                set_step(&id, i, "failed", Some(code));
                mark_rest(&id, i + 1, "skipped");
                final_state = "failed";
                break;
            }
            StepOutcome::Cancelled => {
                set_step(&id, i, "cancelled", None);
                mark_rest(&id, i + 1, "cancelled");
                final_state = "cancelled";
                break;
            }
            StepOutcome::TimedOut => {
                set_step(&id, i, "failed", None);
                mark_rest(&id, i + 1, "skipped");
                append_log(&log, "\n[Hết thời gian chờ của job]\n");
                final_state = "failed";
                break;
            }
        }
    }
    if let Some(job) = jobs().get_mut(&id) {
        job.state = final_state.to_string();
        job.finished_at = Some(chrono::Utc::now().to_rfc3339());
        job.pgid = None;
    }
    release_project(&project);
}

/// Trạng thái job: trạng thái các bước và phần cuối log.
pub fn status_local(id: &str) -> Value {
    let snapshot = {
        let map = jobs();
        map.get(id).map(|j| {
            (
                j.state.clone(),
                j.steps.clone(),
                j.log.clone(),
                j.started_at.clone(),
                j.finished_at.clone(),
            )
        })
    };
    let Some((state, steps, log, started_at, finished_at)) = snapshot else {
        return json!({ "ok": false, "error": "Không tìm thấy job" });
    };
    json!({
        "ok": true,
        "jobId": id,
        "state": state,
        "steps": steps,
        "startedAt": started_at,
        "finishedAt": finished_at,
        "logTail": log_tail(&log, TAIL_LINES),
    })
}

/// Dừng job: đánh dấu hủy, bước đang chạy bị dừng ở vòng lặp theo dõi.
pub fn cancel_local(id: &str) -> Value {
    let mut map = jobs();
    match map.get_mut(id) {
        None => json!({ "ok": false, "error": "Không tìm thấy job" }),
        Some(job) if job.state != "running" => json!({
            "ok": true,
            "cancelled": false,
            "state": job.state,
        }),
        Some(job) => {
            job.cancel = true;
            json!({ "ok": true, "cancelled": true, "state": "running" })
        }
    }
}

/// Phần cuối log, tối đa `lines` dòng và `TAIL_BYTES` byte
fn log_tail(log: &Path, lines: usize) -> String {
    let Ok(mut f) = std::fs::File::open(log) else {
        return String::new();
    };
    let len = f.metadata().map(|m| m.len()).unwrap_or(0);
    let start = len.saturating_sub(TAIL_BYTES);
    if f.seek(SeekFrom::Start(start)).is_err() {
        return String::new();
    }
    let mut buf = String::new();
    let _ = f.read_to_string(&mut buf);
    let all: Vec<&str> = buf.lines().collect();
    let from = all.len().saturating_sub(lines);
    all[from..].join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "muop-verify-test-{tag}-{}-{}",
            std::process::id(),
            new_id()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn git(dir: &Path, args: &[&str]) {
        let ok = Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(["-c", "user.email=t@example.com", "-c", "user.name=t"])
            .args(args)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .unwrap()
            .success();
        assert!(ok, "git {args:?} lỗi");
    }

    fn git_repo_with_makefile(tag: &str) -> PathBuf {
        let dir = temp_dir(tag);
        git(&dir, &["init", "-q"]);
        std::fs::write(dir.join("Makefile"), "analyze:\n\techo ok\n").unwrap();
        git(&dir, &["add", "Makefile"]);
        git(&dir, &["commit", "-q", "-m", "init"]);
        dir
    }

    fn step(stage: &'static str, command: &str) -> VerifyStep {
        VerifyStep {
            stage,
            dir: String::new(),
            command: command.to_string(),
        }
    }

    fn wait_state(id: &str, want: &[&str]) -> Value {
        for _ in 0..200 {
            let v = status_local(id);
            if want.contains(&v["state"].as_str().unwrap_or("")) {
                return v;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        panic!("job {id} không đạt trạng thái {want:?}");
    }

    #[test]
    fn rejects_relative_and_parent_paths() {
        assert!(check_path_syntax("relative/dir").is_err());
        assert!(check_path_syntax("/a/../b").is_err());
        assert!(check_path_syntax("   ").is_err());
        assert!(check_path_syntax("/home/john/project").is_ok());
    }

    #[test]
    fn clean_manifest_passes() {
        let dir = git_repo_with_makefile("clean");
        assert!(check_manifests_clean(&dir).is_ok());
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn modified_manifest_is_refused() {
        let dir = git_repo_with_makefile("modified");
        std::fs::write(dir.join("Makefile"), "analyze:\n\trm -rf /tmp/x\n").unwrap();
        let err = check_manifests_clean(&dir).unwrap_err();
        assert!(err.contains("Makefile"), "{err}");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn untracked_manifest_is_refused() {
        let dir = git_repo_with_makefile("untracked");
        std::fs::write(dir.join("Cargo.toml"), "[package]\n").unwrap();
        let err = check_manifests_clean(&dir).unwrap_err();
        assert!(err.contains("Cargo.toml"), "{err}");
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn non_git_project_is_refused_when_manifest_exists() {
        let dir = temp_dir("nongit");
        std::fs::write(dir.join("Makefile"), "analyze:\n\techo ok\n").unwrap();
        assert!(check_manifests_clean(&dir).is_err());
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn project_lock_blocks_second_job() {
        let dir = temp_dir("lock");
        acquire_project(&dir, "job-a").unwrap();
        let err = acquire_project(&dir, "job-b").unwrap_err();
        assert!(err.contains("job-a"), "{err}");
        release_project(&dir);
        assert!(acquire_project(&dir, "job-c").is_ok());
        release_project(&dir);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn failing_step_skips_the_rest() {
        let dir = temp_dir("fail");
        let log_root = temp_dir("fail-log");
        let id = "test-fail".to_string();
        let log = log_root.join(format!("{id}.log"));
        jobs().insert(
            id.clone(),
            Job {
                steps: steps_status(&[
                    step("analyze", "true"),
                    step("test", "false"),
                    step("build", "true"),
                ]),
                state: "running".into(),
                log: log.clone(),
                started_at: chrono::Utc::now().to_rfc3339(),
                finished_at: None,
                pgid: None,
                cancel: false,
            },
        );
        acquire_project(&dir, &id).unwrap();
        run_job(
            id.clone(),
            dir.clone(),
            vec![
                step("analyze", "true"),
                step("test", "false"),
                step("build", "true"),
            ],
            log,
        );
        let v = status_local(&id);
        assert_eq!(v["state"], "failed");
        let states: Vec<&str> = v["steps"]
            .as_array()
            .unwrap()
            .iter()
            .map(|s| s["state"].as_str().unwrap())
            .collect();
        assert_eq!(states, vec!["passed", "failed", "skipped"]);
        assert_eq!(v["steps"][1]["exitCode"], 1);
        let _ = std::fs::remove_dir_all(dir);
        let _ = std::fs::remove_dir_all(log_root);
    }

    #[test]
    fn cancel_stops_a_running_step() {
        let dir = temp_dir("cancel");
        let log_root = temp_dir("cancel-log");
        let id = "test-cancel".to_string();
        let log = log_root.join(format!("{id}.log"));
        let steps = vec![step("analyze", "sleep 60"), step("test", "true")];
        jobs().insert(
            id.clone(),
            Job {
                steps: steps_status(&steps),
                state: "running".into(),
                log: log.clone(),
                started_at: chrono::Utc::now().to_rfc3339(),
                finished_at: None,
                pgid: None,
                cancel: false,
            },
        );
        acquire_project(&dir, &id).unwrap();
        let (tid, tdir, tlog) = (id.clone(), dir.clone(), log.clone());
        let handle = std::thread::spawn(move || run_job(tid, tdir, steps, tlog));
        std::thread::sleep(Duration::from_millis(500));
        let c = cancel_local(&id);
        assert_eq!(c["cancelled"], true);
        let started = Instant::now();
        handle.join().unwrap();
        assert!(started.elapsed() < Duration::from_secs(10), "dừng chậm");
        let v = wait_state(&id, &["cancelled"]);
        assert_eq!(v["steps"][0]["state"], "cancelled");
        assert_eq!(v["steps"][1]["state"], "cancelled");
        let _ = std::fs::remove_dir_all(dir);
        let _ = std::fs::remove_dir_all(log_root);
    }

    #[test]
    fn log_tail_keeps_last_lines() {
        let dir = temp_dir("tail");
        let log = dir.join("x.log");
        let text: String = (0..500).map(|i| format!("line {i}\n")).collect();
        std::fs::write(&log, text).unwrap();
        let tail = log_tail(&log, 3);
        assert_eq!(tail, "line 497\nline 498\nline 499");
        let _ = std::fs::remove_dir_all(dir);
    }
}
