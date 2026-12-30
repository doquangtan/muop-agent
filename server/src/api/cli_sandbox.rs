//! REST tài khoản Claude Code và Codex chạy trong sandbox `bwrap`:
//! khả dụng, danh sách, tạo, cập nhật (đổi tên / cờ chia sẻ git/ssh) và xóa.
//!
//! Bám mẫu `api/agy_sandbox.rs`. Lỗi nghiệp vụ trả `{ok:false,error}` kèm mã HTTP tương ứng.
//! Mọi thao tác SQLite/đĩa chạy trong `spawn_blocking`.

use crate::api::deletion::is_turn_running;
use crate::chat::{self, recovery, AppState};
use crate::cli_sandbox::{self, CliKind};
use crate::infra::store::{self, CliSandboxAccountRow};
use crate::models::ChatTurnStreamState;
use axum::{
    extract::{Path, State},
    http::StatusCode,
    response::{IntoResponse, Response},
    Json,
};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::{HashMap, HashSet};
use std::path::Path as FsPath;
use std::process::{Command as StdCommand, Stdio};
use std::time::{Duration, Instant};

/// Độ dài tối đa của nhãn tài khoản (ký tự).
const MAX_LABEL_CHARS: usize = 60;
/// Thời gian chờ sau SIGTERM trước khi leo thang SIGKILL cho tiến trình Claude trong bwrap.
const CLAUDE_STOP_GRACE: Duration = Duration::from_secs(2);

/// Máy này có chạy được CLI (Claude/Codex) trong sandbox không (chỉ Linux + có `bwrap`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CliSandboxAvailability {
    pub supported: bool,
    /// Đường dẫn `bwrap` đã dò được, rỗng nếu không có.
    pub bwrap_path: String,
    /// Lý do không khả dụng (tiếng Việt), rỗng nếu `supported`.
    pub reason: String,
}

/// DTO tài khoản sandbox Claude Code / Codex trả về client.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CliSandboxAccountDto {
    pub id: String,
    pub label: String,
    /// `"claude-cli"` hoặc `"codex"`.
    pub provider: String,
    #[serde(default)]
    pub created_at: String,
    /// Đã đăng nhập theo trạng thái thật của riêng tài khoản này (không đọc từ Main).
    #[serde(default)]
    pub logged_in: bool,
    #[serde(default)]
    pub email: String,
    /// Gói dịch vụ (`subscriptionType` với Claude, `planType` với Codex).
    #[serde(default)]
    pub plan: String,
    /// Chia sẻ `~/.git-credentials` và `~/.config/git` chỉ đọc vào sandbox (mặc định tắt).
    #[serde(default)]
    pub share_git: bool,
    /// Chia sẻ `~/.ssh` và socket `SSH_AUTH_SOCK` chỉ đọc vào sandbox (mặc định tắt).
    #[serde(default)]
    pub share_ssh: bool,
    /// Có tiến trình CLI đang chạy cho riêng tài khoản này không (`hubRunning` cũ vẫn parse được).
    #[serde(default, alias = "hubRunning")]
    pub process_running: bool,
    /// Máy chủ hiện tại có hỗ trợ sandbox `bwrap` không.
    #[serde(default)]
    pub supported: bool,
    /// Chế độ quyền dùng chung với Main của provider này.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tool_permission: Option<String>,
}

/// `POST /api/{claude,codex}/sandbox/accounts`
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CliSandboxCreateRequest {
    #[serde(default)]
    pub label: String,
}

/// `PATCH /api/{claude,codex}/sandbox/accounts/:id`
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CliSandboxUpdateRequest {
    /// Nhãn mới; rỗng/thiếu khi chỉ đổi cờ chia sẻ (nếu không có cờ nào thì báo lỗi nhãn rỗng).
    #[serde(default)]
    pub label: String,
    /// Bật/tắt chia sẻ git; thiếu thì giữ nguyên.
    #[serde(default)]
    pub share_git: Option<bool>,
    /// Bật/tắt chia sẻ ssh; thiếu thì giữ nguyên.
    #[serde(default)]
    pub share_ssh: Option<bool>,
}

/// Phản hồi `DELETE /api/{claude,codex}/sandbox/accounts/:id`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CliSandboxDeleteResponse {
    pub ok: bool,
    pub id: String,
    pub provider: String,
    /// Thư mục hồ sơ `<app_data>/<provider>-sandboxes/<id>` đã được xóa khỏi đĩa.
    pub profile_removed: bool,
    /// Toàn bộ transcript lưu bên trong hồ sơ sandbox đã bị xóa cùng hồ sơ.
    pub transcripts_removed: bool,
    pub message: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
struct AuthSnapshot {
    logged_in: bool,
    email: String,
    plan: String,
}

fn fail(status: StatusCode, msg: &str) -> Response {
    (status, Json(json!({ "ok": false, "error": msg }))).into_response()
}

fn internal(msg: impl AsRef<str>) -> Response {
    fail(StatusCode::INTERNAL_SERVER_ERROR, msg.as_ref())
}

/// Chuẩn hóa nhãn: bỏ khoảng trắng đầu/cuối, không rỗng, không quá [`MAX_LABEL_CHARS`] ký tự,
/// không chứa ký tự điều khiển.
fn normalize_label(raw: &str) -> Result<String, &'static str> {
    let label = raw.trim();
    if label.is_empty() {
        return Err("Tên tài khoản không được để trống");
    }
    if label.chars().count() > MAX_LABEL_CHARS {
        return Err("Tên tài khoản quá dài");
    }
    if label.chars().any(char::is_control) {
        return Err("Tên tài khoản chứa ký tự không hợp lệ");
    }
    Ok(label.to_string())
}

/// Từ chối nhãn trùng (không phân biệt hoa/thường sau khi trim) trong cùng một provider.
fn ensure_label_unique(
    existing: impl IntoIterator<Item = (String, String)>,
    candidate: &str,
    ignore_id: Option<&str>,
) -> Result<(), &'static str> {
    let needle = candidate.trim().to_lowercase();
    for (id, label) in existing {
        if ignore_id.is_some_and(|ig| ig == id) {
            continue;
        }
        if label.trim().to_lowercase() == needle {
            return Err("Tên tài khoản đã tồn tại trong provider này");
        }
    }
    Ok(())
}

/// Cờ chia sẻ git/ssh sau khi áp dụng yêu cầu PATCH (`None` giữ nguyên) và có đổi so với trước không.
fn merged_sharing(
    prev: (bool, bool),
    git: Option<bool>,
    ssh: Option<bool>,
) -> ((bool, bool), bool) {
    let next = (git.unwrap_or(prev.0), ssh.unwrap_or(prev.1));
    (next, next != prev)
}

fn availability() -> CliSandboxAvailability {
    if !cli_sandbox::is_supported() {
        return CliSandboxAvailability {
            supported: false,
            bwrap_path: String::new(),
            reason: cli_sandbox::LINUX_ONLY_ERR.to_string(),
        };
    }
    match cli_sandbox::bwrap_bin() {
        Ok(path) => CliSandboxAvailability {
            supported: true,
            bwrap_path: path.to_string_lossy().into_owned(),
            reason: String::new(),
        },
        Err(_) => CliSandboxAvailability {
            supported: false,
            bwrap_path: String::new(),
            reason: "Không tìm thấy bwrap. Cài gói bubblewrap (ví dụ `sudo apt install bubblewrap`) rồi thử lại"
                .to_string(),
        },
    }
}

fn to_dto_with(
    row: CliSandboxAccountRow,
    auth: AuthSnapshot,
    process_running: bool,
    supported: bool,
) -> CliSandboxAccountDto {
    CliSandboxAccountDto {
        id: row.id,
        label: row.label,
        provider: row.provider,
        created_at: row.created_at,
        logged_in: auth.logged_in,
        email: auth.email,
        plan: auth.plan,
        share_git: row.share_git,
        share_ssh: row.share_ssh,
        process_running,
        supported,
        tool_permission: None,
    }
}

/// Đọc trạng thái đăng nhập thật của riêng tài khoản sandbox (tuyệt đối không đọc từ Main).
fn auth_snapshot_for(kind: CliKind, id: &str) -> AuthSnapshot {
    match kind {
        CliKind::Claude => {
            let current = crate::claude_auth::current_for(Some(id));
            if current.event.logged_in || current.event.phase == "logged_in" {
                return AuthSnapshot {
                    logged_in: current.event.logged_in,
                    email: current.event.email,
                    plan: current.event.subscription_type,
                };
            }
            // Kiểm tra cache RAM/DB (và nếu chưa có thì hỏi CLI trong bwrap của đúng tài khoản này).
            match crate::claude_auth::status_for(Some(id)) {
                Ok(view) => AuthSnapshot {
                    logged_in: view.logged_in,
                    email: view.email,
                    plan: view.subscription_type,
                },
                Err(_) => AuthSnapshot {
                    logged_in: current.event.logged_in,
                    email: current.event.email,
                    plan: current.event.subscription_type,
                },
            }
        }
        CliKind::Codex => {
            // Chỉ đọc trạng thái riêng của tài khoản trong bộ nhớ để tránh tự khởi chạy nhiều
            // `codex app-server` khi client chỉ liệt kê danh sách tài khoản.
            let current = crate::codex_auth::current_for(Some(id));
            AuthSnapshot {
                logged_in: current.logged_in,
                email: current.email,
                plan: current.plan_type,
            }
        }
    }
}

fn live_claude_turns_for(id: &str) -> Vec<recovery::LiveTurn> {
    recovery::scan_live_turns()
        .into_iter()
        .filter(|t| {
            t.provider.as_deref() == Some(CliKind::Claude.provider_key())
                && t.account_id.as_deref() == Some(id)
        })
        .collect()
}

fn is_process_running_for(kind: CliKind, id: &str) -> bool {
    match kind {
        CliKind::Claude => !live_claude_turns_for(id).is_empty(),
        CliKind::Codex => crate::codex::is_account_running(Some(id)),
    }
}

fn to_dto(kind: CliKind, row: CliSandboxAccountRow, supported: bool) -> CliSandboxAccountDto {
    let auth = auth_snapshot_for(kind, &row.id);
    let running = is_process_running_for(kind, &row.id);
    to_dto_with(row, auth, running, supported)
}

fn to_dto_fresh_created(row: CliSandboxAccountRow, supported: bool) -> CliSandboxAccountDto {
    to_dto_with(row, AuthSnapshot::default(), false, supported)
}

async fn fill_tool_permissions(kind: CliKind, accounts: &mut [CliSandboxAccountDto]) {
    if accounts.is_empty() {
        return;
    }
    let full = match kind {
        CliKind::Claude => tokio::task::spawn_blocking(chat::claude_full_access)
            .await
            .ok(),
        CliKind::Codex => chat::codex_permission_read().await.ok(),
    };
    if let Some(full) = full {
        let mode = if full {
            chat::CLAUDE_PERMISSION_FULL
        } else {
            chat::CLAUDE_PERMISSION_ASK
        };
        for account in accounts {
            account.tool_permission = Some(mode.to_string());
        }
    }
}

fn streams_of(state: &AppState) -> HashMap<String, ChatTurnStreamState> {
    state
        .active_streams
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default()
}

fn has_running_turn_for_account(
    streams: &HashMap<String, ChatTurnStreamState>,
    kind: CliKind,
    id: &str,
) -> bool {
    if store::conversations_for_cli_account(kind.provider_key(), id)
        .iter()
        .any(|cid| is_turn_running(streams, cid))
    {
        return true;
    }
    recovery::scan_live_turns().into_iter().any(|t| {
        t.provider.as_deref() == Some(kind.provider_key())
            && t.account_id.as_deref() == Some(id)
            && is_turn_running(streams, &t.conversation_id)
    })
}

fn send_signal(sig: &str, target: &str) {
    let _ = StdCommand::new("kill")
        .args(["-s", sig, "--", target])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
}

/// Dừng một tiến trình và cả nhóm tiến trình bwrap của nó (SIGTERM → chờ ngắn → leo thang SIGKILL).
fn terminate_pid_with_escalation(pid: u32, grace: Duration) {
    if pid == 0 {
        return;
    }
    let group = format!("-{pid}");
    let pid_str = pid.to_string();
    send_signal("TERM", &group);
    send_signal("TERM", &pid_str);

    let deadline = Instant::now() + grace;
    while Instant::now() < deadline {
        if recovery::process_start_ticks(pid).is_none() {
            return;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    if recovery::process_start_ticks(pid).is_some() {
        send_signal("KILL", &group);
        send_signal("KILL", &pid_str);
    }
}

/// Dừng mọi tiến trình nền và phiên Claude sống của tài khoản sandbox `id`.
fn shutdown_claude_account(state: &AppState, id: &str) {
    let mut cids: HashSet<String> =
        store::conversations_for_cli_account(CliKind::Claude.provider_key(), id)
            .into_iter()
            .collect();
    let turns = live_claude_turns_for(id);
    for t in &turns {
        cids.insert(t.conversation_id.clone());
    }
    for cid in &cids {
        let _ = chat::stop_chat_turn(state, cid);
    }
    for turn in turns {
        terminate_pid_with_escalation(turn.pid, CLAUDE_STOP_GRACE);
    }
}

fn shutdown_account_processes(state: &AppState, kind: CliKind, id: &str) {
    match kind {
        CliKind::Claude => shutdown_claude_account(state, id),
        CliKind::Codex => crate::codex::shutdown_account(id),
    }
}

fn forget_account_state(kind: CliKind, id: &str) {
    match kind {
        CliKind::Claude => crate::claude_auth::forget_account(id),
        CliKind::Codex => crate::codex_auth::forget_account(id),
    }
}

/// Xóa an toàn thư mục profile `<root>/<id>`. Chỉ xóa khi `id` hợp lệ và đường dẫn thật nằm ngay
/// dưới `root`; liên kết mềm và file thường bị từ chối.
fn remove_profile_dir(root: &FsPath, id: &str) -> Result<bool, String> {
    cli_sandbox::remove_profile_dir(root, id)
}

/// Lưu bản ghi rồi gieo cấu hình sandbox; lỗi lưu thì dọn thư mục profile, lỗi seed thì dọn cả bản ghi
/// lẫn thư mục profile để không để lại tài khoản nửa vời.
fn finalize_create<T>(
    save: impl FnOnce() -> Result<(), String>,
    seed: impl FnOnce() -> Result<T, String>,
    rollback_db: impl FnOnce(),
    rollback_dir: impl FnOnce(),
) -> Result<(), (StatusCode, String)> {
    if let Err(e) = save() {
        rollback_dir();
        return Err((StatusCode::INTERNAL_SERVER_ERROR, e));
    }
    if let Err(e) = seed() {
        rollback_db();
        rollback_dir();
        return Err((
            StatusCode::INTERNAL_SERVER_ERROR,
            format!("Không gieo được cấu hình cho tài khoản sandbox: {e}"),
        ));
    }
    Ok(())
}

/// Cập nhật tên và/hoặc cờ chia sẻ theo đúng thứ tự:
/// kiểm tra tồn tại -> kiểm tra trùng nhãn (nếu đổi tên) -> từ chối 409 nếu đổi cờ khi còn lượt chạy ->
/// lưu nhãn -> lưu cờ + dừng tiến trình để dựng lại bind mới.
#[allow(clippy::too_many_arguments)]
fn update_account_with<T>(
    load: impl FnOnce() -> Result<Option<CliSandboxAccountRow>, String>,
    list_existing_labels: impl FnOnce() -> Result<Vec<(String, String)>, String>,
    new_label: Option<&str>,
    share_git: Option<bool>,
    share_ssh: Option<bool>,
    has_running_turn: impl FnOnce() -> bool,
    save_label: impl FnOnce(&str) -> Result<bool, String>,
    save_sharing: impl FnOnce(Option<bool>, Option<bool>) -> Result<bool, String>,
    shutdown_processes: impl FnOnce(),
    build_dto: impl FnOnce(CliSandboxAccountRow) -> T,
) -> Result<Option<T>, (StatusCode, String)> {
    let internal_err = |e: String| (StatusCode::INTERNAL_SERVER_ERROR, e);
    let Some(prev) = load().map_err(internal_err)? else {
        return Ok(None);
    };
    if let Some(label) = new_label {
        let existing = list_existing_labels().map_err(internal_err)?;
        ensure_label_unique(existing, label, Some(&prev.id))
            .map_err(|e| (StatusCode::CONFLICT, e.to_string()))?;
    }
    let ((next_git, next_ssh), changed) =
        merged_sharing((prev.share_git, prev.share_ssh), share_git, share_ssh);
    if changed && has_running_turn() {
        return Err((
            StatusCode::CONFLICT,
            "Tài khoản đang có lượt chat chạy, hãy dừng lượt đó trước khi đổi chia sẻ git/ssh"
                .to_string(),
        ));
    }
    let mut updated = prev;
    if let Some(label) = new_label {
        if !save_label(label).map_err(internal_err)? {
            return Ok(None);
        }
        updated.label = label.to_string();
    }
    if changed {
        if !save_sharing(share_git, share_ssh).map_err(internal_err)? {
            return Ok(None);
        }
        updated.share_git = next_git;
        updated.share_ssh = next_ssh;
        // Bind mới chỉ có hiệu lực với tiến trình khởi chạy sau đó: dừng tiến trình cũ để dựng lại.
        shutdown_processes();
    }
    Ok(Some(build_dto(updated)))
}

/// Xóa tài khoản theo đúng thứ tự: kiểm tra tồn tại -> từ chối 409 nếu còn lượt chạy ->
/// dừng tiến trình của tài khoản -> quên cache/state auth -> xóa thư mục profile an toàn (transcript
/// nằm trong profile nên xóa cùng) -> xóa bản ghi DB và liên kết -> làm mới watcher gốc quét.
#[allow(clippy::too_many_arguments)]
fn delete_account_with(
    exists: impl FnOnce() -> Result<bool, String>,
    has_running_turn: impl FnOnce() -> bool,
    shutdown_processes: impl FnOnce(),
    forget: impl FnOnce(),
    remove_dir: impl FnOnce() -> Result<bool, String>,
    delete_record: impl FnOnce() -> Result<bool, String>,
    refresh_roots: impl FnOnce(),
) -> Result<Option<bool>, (StatusCode, String)> {
    let internal_err = |e: String| (StatusCode::INTERNAL_SERVER_ERROR, e);
    if !exists().map_err(internal_err)? {
        return Ok(None);
    }
    if has_running_turn() {
        return Err((
            StatusCode::CONFLICT,
            "Tài khoản đang có lượt chat chạy, hãy dừng lượt đó trước khi xóa".to_string(),
        ));
    }
    shutdown_processes();
    forget();
    let profile_removed = remove_dir().map_err(internal_err)?;
    let deleted = delete_record().map_err(internal_err)?;
    if !deleted {
        return Ok(None);
    }
    refresh_roots();
    Ok(Some(profile_removed))
}

fn delete_response(kind: CliKind, id: String, profile_removed: bool) -> CliSandboxDeleteResponse {
    let message = if profile_removed {
        "Đã xóa tài khoản sandbox cùng toàn bộ hồ sơ và transcript bên trong".to_string()
    } else {
        "Đã xóa tài khoản sandbox (thư mục hồ sơ và transcript không còn trên đĩa)".to_string()
    };
    CliSandboxDeleteResponse {
        ok: true,
        id,
        provider: kind.provider_key().to_string(),
        profile_removed,
        transcripts_removed: profile_removed,
        message,
    }
}

fn seed_account(kind: CliKind, profile: &cli_sandbox::SandboxProfile) -> Result<(), String> {
    match kind {
        CliKind::Claude => cli_sandbox::seed_claude::seed_sandbox(
            profile,
            &cli_sandbox::seed_claude::InheritFromMain::default(),
        )
        .map(|_| ()),
        CliKind::Codex => cli_sandbox::seed_codex::seed_sandbox(
            profile,
            &cli_sandbox::seed_codex::InheritFromMain::default(),
        )
        .map(|_| ()),
    }
}

async fn handle_availability() -> Response {
    match tokio::task::spawn_blocking(availability).await {
        Ok(a) => (StatusCode::OK, Json(a)).into_response(),
        Err(e) => internal(format!("Không dò được bwrap: {e}")),
    }
}

async fn handle_list(kind: CliKind) -> Response {
    let res = tokio::task::spawn_blocking(move || {
        let supported = availability().supported;
        let rows = store::list_cli_sandbox_accounts(kind.provider_key())?;
        Ok::<Vec<CliSandboxAccountDto>, String>(
            rows.into_iter()
                .map(|row| to_dto(kind, row, supported))
                .collect(),
        )
    })
    .await;
    match res {
        Ok(Ok(mut accounts)) => {
            fill_tool_permissions(kind, &mut accounts).await;
            (StatusCode::OK, Json(accounts)).into_response()
        }
        Ok(Err(e)) => internal(format!("Không đọc được danh sách tài khoản: {e}")),
        Err(e) => internal(format!("Lỗi nội bộ: {e}")),
    }
}

async fn handle_create(kind: CliKind, req: CliSandboxCreateRequest) -> Response {
    let label = match normalize_label(&req.label) {
        Ok(l) => l,
        Err(e) => return fail(StatusCode::BAD_REQUEST, e),
    };
    let res = tokio::task::spawn_blocking(
        move || -> Result<CliSandboxAccountDto, (StatusCode, String)> {
            let avail = availability();
            if !avail.supported {
                return Err((StatusCode::CONFLICT, avail.reason));
            }
            let existing = store::list_cli_sandbox_accounts(kind.provider_key())
                .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
            ensure_label_unique(existing.into_iter().map(|r| (r.id, r.label)), &label, None)
                .map_err(|e| (StatusCode::CONFLICT, e.to_string()))?;

            let id = cli_sandbox::new_account_id();
            let profile = cli_sandbox::profile_for(kind, id.clone())
                .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
            cli_sandbox::ensure_dirs(&profile)
                .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
            let row = CliSandboxAccountRow {
                provider: kind.provider_key().to_string(),
                id,
                label,
                created_at: chrono::Utc::now().to_rfc3339(),
                share_git: false,
                share_ssh: false,
            };
            let root = cli_sandbox::sandboxes_root(kind);
            let provider = kind.provider_key();
            finalize_create(
                || store::save_cli_sandbox_account(&row),
                || seed_account(kind, &profile),
                || {
                    if let Err(de) = store::delete_cli_sandbox_account(provider, &row.id) {
                        eprintln!(
                            "cli_sandbox({provider}): không dọn được bản ghi {} sau lỗi seed: {de}",
                            row.id
                        );
                    }
                },
                || {
                    if let Err(re) = remove_profile_dir(&root, &row.id) {
                        eprintln!(
                            "cli_sandbox({provider}): không dọn được thư mục profile {}: {re}",
                            row.id
                        );
                    }
                },
            )?;
            let _ = crate::scanner::watch::refresh_roots();
            Ok(to_dto_fresh_created(row, true))
        },
    )
    .await;
    match res {
        Ok(Ok(mut dto)) => {
            fill_tool_permissions(kind, std::slice::from_mut(&mut dto)).await;
            (StatusCode::OK, Json(dto)).into_response()
        }
        Ok(Err((status, msg))) => fail(status, &msg),
        Err(e) => internal(format!("Lỗi nội bộ: {e}")),
    }
}

async fn handle_update(
    kind: CliKind,
    state: AppState,
    id: String,
    req: CliSandboxUpdateRequest,
) -> Response {
    if cli_sandbox::validate_id(&id).is_err() {
        return fail(StatusCode::BAD_REQUEST, "Mã tài khoản sandbox không hợp lệ");
    }
    let wants_flags = req.share_git.is_some() || req.share_ssh.is_some();
    let label = if req.label.trim().is_empty() && wants_flags {
        None
    } else {
        match normalize_label(&req.label) {
            Ok(l) => Some(l),
            Err(e) => return fail(StatusCode::BAD_REQUEST, e),
        }
    };
    let (share_git, share_ssh) = (req.share_git, req.share_ssh);
    let streams = streams_of(&state);
    let res = tokio::task::spawn_blocking(
        move || -> Result<Option<CliSandboxAccountDto>, (StatusCode, String)> {
            let provider = kind.provider_key();
            let supported = availability().supported;
            update_account_with(
                || store::get_cli_sandbox_account(provider, &id),
                || {
                    store::list_cli_sandbox_accounts(provider)
                        .map(|rows| rows.into_iter().map(|r| (r.id, r.label)).collect())
                },
                label.as_deref(),
                share_git,
                share_ssh,
                || has_running_turn_for_account(&streams, kind, &id),
                |new_lbl| store::rename_cli_sandbox_account(provider, &id, new_lbl),
                |git, ssh| store::set_cli_sandbox_sharing(provider, &id, git, ssh),
                || shutdown_account_processes(&state, kind, &id),
                |row| to_dto(kind, row, supported),
            )
        },
    )
    .await;
    match res {
        Ok(Ok(Some(mut dto))) => {
            fill_tool_permissions(kind, std::slice::from_mut(&mut dto)).await;
            (StatusCode::OK, Json(dto)).into_response()
        }
        Ok(Ok(None)) => fail(StatusCode::NOT_FOUND, "Không tìm thấy tài khoản sandbox"),
        Ok(Err((status, msg))) => fail(status, &msg),
        Err(e) => internal(format!("Lỗi nội bộ: {e}")),
    }
}

async fn handle_delete(kind: CliKind, state: AppState, id: String) -> Response {
    if cli_sandbox::validate_id(&id).is_err() {
        return fail(StatusCode::BAD_REQUEST, "Mã tài khoản sandbox không hợp lệ");
    }
    let streams = streams_of(&state);
    let id_out = id.clone();
    let res = tokio::task::spawn_blocking(move || -> Result<Option<bool>, (StatusCode, String)> {
        let provider = kind.provider_key();
        delete_account_with(
            || Ok(store::get_cli_sandbox_account(provider, &id)?.is_some()),
            || has_running_turn_for_account(&streams, kind, &id),
            || shutdown_account_processes(&state, kind, &id),
            || forget_account_state(kind, &id),
            || remove_profile_dir(&cli_sandbox::sandboxes_root(kind), &id),
            || store::delete_cli_sandbox_account(provider, &id),
            || {
                let _ = crate::scanner::watch::refresh_roots();
            },
        )
    })
    .await;
    match res {
        Ok(Ok(Some(profile_removed))) => (
            StatusCode::OK,
            Json(delete_response(kind, id_out, profile_removed)),
        )
            .into_response(),
        Ok(Ok(None)) => fail(StatusCode::NOT_FOUND, "Không tìm thấy tài khoản sandbox"),
        Ok(Err((status, msg))) => fail(status, &msg),
        Err(e) => internal(format!("Lỗi nội bộ: {e}")),
    }
}

// ---------------------------------------------------------------------------
// Claude Code (`/api/claude/sandbox*`)
// ---------------------------------------------------------------------------

/// `GET /api/claude/sandbox`
pub async fn handle_claude_sandbox_availability() -> Response {
    handle_availability().await
}

/// `GET /api/claude/sandbox/accounts`
pub async fn handle_claude_sandbox_accounts_list() -> Response {
    handle_list(CliKind::Claude).await
}

/// `POST /api/claude/sandbox/accounts` `{label}`
pub async fn handle_claude_sandbox_account_create(
    Json(req): Json<CliSandboxCreateRequest>,
) -> Response {
    handle_create(CliKind::Claude, req).await
}

/// `PATCH /api/claude/sandbox/accounts/:id` `{label?, shareGit?, shareSsh?}`
pub async fn handle_claude_sandbox_account_update(
    State(state): State<AppState>,
    Path(id): Path<String>,
    Json(req): Json<CliSandboxUpdateRequest>,
) -> Response {
    handle_update(CliKind::Claude, state, id, req).await
}

/// `DELETE /api/claude/sandbox/accounts/:id`
pub async fn handle_claude_sandbox_account_delete(
    State(state): State<AppState>,
    Path(id): Path<String>,
) -> Response {
    handle_delete(CliKind::Claude, state, id).await
}

// ---------------------------------------------------------------------------
// Codex (`/api/codex/sandbox*`)
// ---------------------------------------------------------------------------

/// `GET /api/codex/sandbox`
pub async fn handle_codex_sandbox_availability() -> Response {
    handle_availability().await
}

/// `GET /api/codex/sandbox/accounts`
pub async fn handle_codex_sandbox_accounts_list() -> Response {
    handle_list(CliKind::Codex).await
}

/// `POST /api/codex/sandbox/accounts` `{label}`
pub async fn handle_codex_sandbox_account_create(
    Json(req): Json<CliSandboxCreateRequest>,
) -> Response {
    handle_create(CliKind::Codex, req).await
}

/// `PATCH /api/codex/sandbox/accounts/:id` `{label?, shareGit?, shareSsh?}`
pub async fn handle_codex_sandbox_account_update(
    State(state): State<AppState>,
    Path(id): Path<String>,
    Json(req): Json<CliSandboxUpdateRequest>,
) -> Response {
    handle_update(CliKind::Codex, state, id, req).await
}

/// `DELETE /api/codex/sandbox/accounts/:id`
pub async fn handle_codex_sandbox_account_delete(
    State(state): State<AppState>,
    Path(id): Path<String>,
) -> Response {
    handle_delete(CliKind::Codex, state, id).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;

    fn temp_dir(tag: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!(
            "muop-cli-sbx-api-{tag}-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    fn sample_row(provider: &str, id: &str) -> CliSandboxAccountRow {
        CliSandboxAccountRow {
            provider: provider.to_string(),
            id: id.to_string(),
            label: "Work".to_string(),
            created_at: "2026-12-28T00:00:00Z".to_string(),
            share_git: false,
            share_ssh: false,
        }
    }

    #[test]
    fn generated_id_is_valid_sb_12_hex() {
        for _ in 0..50 {
            let id = cli_sandbox::new_account_id();
            assert!(id.starts_with("sb-"), "{id}");
            assert_eq!(id.len(), 15, "{id}");
            assert!(id[3..]
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)));
            assert!(cli_sandbox::validate_id(&id).is_ok(), "{id}");
        }
    }

    #[test]
    fn label_is_normalized_and_validated() {
        assert_eq!(normalize_label("  Công việc  ").unwrap(), "Công việc");
        assert!(normalize_label("   ").is_err());
        assert!(normalize_label(&"a".repeat(MAX_LABEL_CHARS + 1)).is_err());
        assert!(normalize_label("a\nb").is_err());
    }

    #[test]
    fn label_uniqueness_is_case_insensitive_and_ignores_self() {
        let existing = vec![
            ("sb-000000000001".to_string(), "Công Việc".to_string()),
            ("sb-000000000002".to_string(), "Cá nhân".to_string()),
        ];
        assert!(ensure_label_unique(existing.clone(), "công việc", None).is_err());
        assert!(ensure_label_unique(existing.clone(), "  CÔNG VIỆC ", None).is_err());
        assert!(
            ensure_label_unique(existing.clone(), "công việc", Some("sb-000000000001")).is_ok()
        );
        assert!(ensure_label_unique(existing.clone(), "Cá nhân", Some("sb-000000000001")).is_err());
        assert!(ensure_label_unique(existing, "Dự án phụ", None).is_ok());
    }

    #[test]
    fn merged_sharing_keeps_unset_and_detects_change() {
        assert_eq!(
            merged_sharing((false, false), None, None),
            ((false, false), false)
        );
        assert_eq!(
            merged_sharing((false, true), Some(true), None),
            ((true, true), true)
        );
        assert_eq!(
            merged_sharing((true, true), Some(true), Some(true)),
            ((true, true), false)
        );
        assert_eq!(
            merged_sharing((true, true), None, Some(false)),
            ((true, false), true)
        );
    }

    #[test]
    fn remove_profile_dir_deletes_only_the_account_dir() {
        let base = temp_dir("ok");
        let root = base.join("claude-sandboxes");
        std::fs::create_dir_all(root.join("sb-a/home/.claude/projects")).unwrap();
        std::fs::create_dir_all(root.join("sb-b/home/.claude")).unwrap();
        assert!(remove_profile_dir(&root, "sb-a").unwrap());
        assert!(!root.join("sb-a").exists());
        assert!(root.join("sb-b").exists());
        assert!(!remove_profile_dir(&root, "sb-a").unwrap());
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn remove_profile_dir_rejects_path_traversal() {
        let base = temp_dir("trav");
        let root = base.join("codex-sandboxes");
        std::fs::create_dir_all(&root).unwrap();
        let victim = base.join("victim");
        std::fs::create_dir_all(&victim).unwrap();
        for bad in [
            "..",
            ".",
            "../victim",
            "a/../../victim",
            "/",
            "",
            "SB-A",
            "-x",
        ] {
            assert!(remove_profile_dir(&root, bad).is_err(), "{bad:?}");
        }
        assert!(victim.exists());
        assert!(root.exists());
        let _ = std::fs::remove_dir_all(&base);
    }

    #[cfg(unix)]
    #[test]
    fn remove_profile_dir_rejects_symlink_and_regular_file() {
        let base = temp_dir("sym");
        let root = base.join("claude-sandboxes");
        std::fs::create_dir_all(&root).unwrap();
        let victim = base.join("victim");
        std::fs::create_dir_all(&victim).unwrap();
        std::fs::write(victim.join("keep.txt"), b"x").unwrap();
        std::os::unix::fs::symlink(&victim, root.join("sb-link")).unwrap();
        assert!(remove_profile_dir(&root, "sb-link").is_err());
        assert!(victim.join("keep.txt").exists());

        std::fs::write(root.join("sb-file"), b"not-dir").unwrap();
        assert!(remove_profile_dir(&root, "sb-file").is_err());
        assert!(root.join("sb-file").exists());
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn old_json_still_parses() {
        let acc: CliSandboxAccountDto = serde_json::from_value(json!({
            "id": "sb-0123456789ab",
            "label": "A",
            "provider": "claude-cli",
            "email": "",
            "plan": "",
            "loggedIn": false,
            "hubRunning": true
        }))
        .unwrap();
        assert!(!acc.share_git && !acc.share_ssh && !acc.supported);
        assert!(acc.process_running);
        assert!(acc.created_at.is_empty());
        assert!(acc.tool_permission.is_none());
        assert!(serde_json::to_value(acc)
            .unwrap()
            .get("toolPermission")
            .is_none());

        let req: CliSandboxUpdateRequest =
            serde_json::from_value(json!({ "label": "Mới" })).unwrap();
        assert!(req.share_git.is_none() && req.share_ssh.is_none());
        let req: CliSandboxUpdateRequest =
            serde_json::from_value(json!({ "shareGit": true })).unwrap();
        assert_eq!(req.share_git, Some(true));
        assert!(req.label.is_empty());
    }

    #[test]
    fn dto_serializes_camel_case_with_process_running() {
        let row = CliSandboxAccountRow {
            provider: "codex".into(),
            id: "sb-0123456789ab".into(),
            label: "Work".into(),
            created_at: "2026-12-28T00:00:00Z".into(),
            share_git: true,
            share_ssh: false,
        };
        let mut dto = to_dto_with(
            row,
            AuthSnapshot {
                logged_in: true,
                email: "dev@example.com".into(),
                plan: "plus".into(),
            },
            true,
            true,
        );
        dto.tool_permission = Some(chat::CLAUDE_PERMISSION_FULL.to_string());
        let v = serde_json::to_value(&dto).unwrap();
        assert_eq!(v["id"], "sb-0123456789ab");
        assert_eq!(v["label"], "Work");
        assert_eq!(v["provider"], "codex");
        assert_eq!(v["createdAt"], "2026-12-28T00:00:00Z");
        assert_eq!(v["loggedIn"], true);
        assert_eq!(v["email"], "dev@example.com");
        assert_eq!(v["plan"], "plus");
        assert_eq!(v["shareGit"], true);
        assert_eq!(v["shareSsh"], false);
        assert_eq!(v["processRunning"], true);
        assert_eq!(v["supported"], true);
        assert_eq!(v["toolPermission"], "full");
        assert!(v.get("hubRunning").is_none());

        let a = serde_json::to_value(CliSandboxAvailability {
            supported: false,
            bwrap_path: String::new(),
            reason: "thiếu bwrap".into(),
        })
        .unwrap();
        assert!(a.get("bwrapPath").is_some());
        assert_eq!(a["supported"], false);
    }

    #[test]
    fn delete_response_reports_transcripts_removed() {
        let removed = serde_json::to_value(delete_response(
            CliKind::Claude,
            "sb-0123456789ab".into(),
            true,
        ))
        .unwrap();
        assert_eq!(removed["ok"], true);
        assert_eq!(removed["provider"], "claude-cli");
        assert_eq!(removed["profileRemoved"], true);
        assert_eq!(removed["transcriptsRemoved"], true);
        assert!(removed["message"].as_str().unwrap().contains("transcript"));

        let missing_dir = serde_json::to_value(delete_response(
            CliKind::Codex,
            "sb-0123456789ab".into(),
            false,
        ))
        .unwrap();
        assert_eq!(missing_dir["profileRemoved"], false);
        assert_eq!(missing_dir["transcriptsRemoved"], false);
    }

    #[test]
    fn finalize_create_ok_runs_save_then_seed_without_rollback() {
        let events = RefCell::new(Vec::new());
        let res = finalize_create(
            || {
                events.borrow_mut().push("save");
                Ok(())
            },
            || {
                events.borrow_mut().push("seed");
                Ok(())
            },
            || events.borrow_mut().push("rollback_db"),
            || events.borrow_mut().push("rollback_dir"),
        );
        assert!(res.is_ok());
        assert_eq!(*events.borrow(), vec!["save", "seed"]);
    }

    #[test]
    fn finalize_create_save_error_rolls_back_only_dir() {
        let events = RefCell::new(Vec::new());
        let res = finalize_create(
            || {
                events.borrow_mut().push("save");
                Err("lỗi db".to_string())
            },
            || {
                events.borrow_mut().push("seed");
                Ok(())
            },
            || events.borrow_mut().push("rollback_db"),
            || events.borrow_mut().push("rollback_dir"),
        );
        assert_eq!(
            res,
            Err((StatusCode::INTERNAL_SERVER_ERROR, "lỗi db".to_string()))
        );
        assert_eq!(*events.borrow(), vec!["save", "rollback_dir"]);
    }

    #[test]
    fn finalize_create_seed_error_rolls_back_db_and_dir() {
        let base = temp_dir("seed-rb");
        let root = base.join("claude-sandboxes");
        let profile_home = root.join("sb-fail/home");
        std::fs::create_dir_all(&profile_home).unwrap();
        let events = RefCell::new(Vec::new());
        let res = finalize_create(
            || {
                events.borrow_mut().push("save");
                Ok(())
            },
            || {
                events.borrow_mut().push("seed");
                cli_sandbox::seed_claude::seed_profile_home(
                    &profile_home,
                    &profile_home,
                    "/exe",
                    8787,
                )
            },
            || events.borrow_mut().push("rollback_db"),
            || {
                events.borrow_mut().push("rollback_dir");
                let _ = remove_profile_dir(&root, "sb-fail");
            },
        );
        let (status, msg) = res.unwrap_err();
        assert_eq!(status, StatusCode::INTERNAL_SERVER_ERROR);
        assert!(msg.contains("Không gieo được cấu hình"), "{msg}");
        assert_eq!(
            *events.borrow(),
            vec!["save", "seed", "rollback_db", "rollback_dir"]
        );
        assert!(!root.join("sb-fail").exists());
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn delete_account_missing_returns_none_without_side_effects() {
        let events = RefCell::new(Vec::new());
        let res = delete_account_with(
            || Ok(false),
            || {
                events.borrow_mut().push("running");
                false
            },
            || events.borrow_mut().push("shutdown"),
            || events.borrow_mut().push("forget"),
            || {
                events.borrow_mut().push("remove_dir");
                Ok(true)
            },
            || {
                events.borrow_mut().push("delete_record");
                Ok(true)
            },
            || events.borrow_mut().push("refresh_roots"),
        );
        assert_eq!(res, Ok(None));
        assert!(events.borrow().is_empty());
    }

    #[test]
    fn delete_account_running_turn_returns_conflict_without_shutdown() {
        let events = RefCell::new(Vec::new());
        let res = delete_account_with(
            || Ok(true),
            || true,
            || events.borrow_mut().push("shutdown"),
            || events.borrow_mut().push("forget"),
            || {
                events.borrow_mut().push("remove_dir");
                Ok(true)
            },
            || {
                events.borrow_mut().push("delete_record");
                Ok(true)
            },
            || events.borrow_mut().push("refresh_roots"),
        );
        assert_eq!(res.unwrap_err().0, StatusCode::CONFLICT);
        assert!(events.borrow().is_empty());
    }

    #[test]
    fn delete_account_orders_shutdown_forget_remove_delete_refresh() {
        let events = RefCell::new(Vec::new());
        let res = delete_account_with(
            || Ok(true),
            || false,
            || events.borrow_mut().push("shutdown"),
            || events.borrow_mut().push("forget"),
            || {
                events.borrow_mut().push("remove_dir");
                Ok(true)
            },
            || {
                events.borrow_mut().push("delete_record");
                Ok(true)
            },
            || events.borrow_mut().push("refresh_roots"),
        );
        assert_eq!(res, Ok(Some(true)));
        assert_eq!(
            *events.borrow(),
            vec![
                "shutdown",
                "forget",
                "remove_dir",
                "delete_record",
                "refresh_roots"
            ]
        );
    }

    #[test]
    fn delete_account_remove_error_skips_record_delete_and_refresh() {
        let events = RefCell::new(Vec::new());
        let res = delete_account_with(
            || Ok(true),
            || false,
            || events.borrow_mut().push("shutdown"),
            || events.borrow_mut().push("forget"),
            || {
                events.borrow_mut().push("remove_dir");
                Err("không xóa được".to_string())
            },
            || {
                events.borrow_mut().push("delete_record");
                Ok(true)
            },
            || events.borrow_mut().push("refresh_roots"),
        );
        assert_eq!(
            res,
            Err((
                StatusCode::INTERNAL_SERVER_ERROR,
                "không xóa được".to_string()
            ))
        );
        assert_eq!(*events.borrow(), vec!["shutdown", "forget", "remove_dir"]);
    }

    #[test]
    fn update_account_rejects_flag_change_during_running_turn() {
        let events = RefCell::new(Vec::new());
        let row = sample_row("claude-cli", "sb-0123456789ab");
        let res = update_account_with(
            || Ok(Some(row)),
            || Ok(vec![]),
            None,
            Some(true),
            None,
            || true,
            |_| {
                events.borrow_mut().push("save_label");
                Ok(true)
            },
            |_, _| {
                events.borrow_mut().push("save_sharing");
                Ok(true)
            },
            || events.borrow_mut().push("shutdown"),
            |r| r,
        );
        assert_eq!(res.unwrap_err().0, StatusCode::CONFLICT);
        assert!(events.borrow().is_empty());
    }

    #[test]
    fn update_account_flag_change_saves_then_shuts_down() {
        let events = RefCell::new(Vec::new());
        let row = sample_row("codex", "sb-0123456789ab");
        let res = update_account_with(
            || Ok(Some(row)),
            || Ok(vec![("sb-0123456789ab".into(), "Work".into())]),
            Some("Work 2"),
            Some(true),
            None,
            || false,
            |_| {
                events.borrow_mut().push("save_label");
                Ok(true)
            },
            |git, ssh| {
                assert_eq!((git, ssh), (Some(true), None));
                events.borrow_mut().push("save_sharing");
                Ok(true)
            },
            || events.borrow_mut().push("shutdown"),
            |r| r,
        )
        .unwrap()
        .unwrap();
        assert_eq!(res.label, "Work 2");
        assert!(res.share_git);
        assert!(!res.share_ssh);
        assert_eq!(
            *events.borrow(),
            vec!["save_label", "save_sharing", "shutdown"]
        );
    }

    #[test]
    fn update_account_rename_only_does_not_shutdown() {
        let events = RefCell::new(Vec::new());
        let row = sample_row("claude-cli", "sb-0123456789ab");
        let res = update_account_with(
            || Ok(Some(row)),
            || Ok(vec![("sb-0123456789ab".into(), "Work".into())]),
            Some("Renamed"),
            None,
            None,
            || {
                events.borrow_mut().push("running_check");
                true
            },
            |_| {
                events.borrow_mut().push("save_label");
                Ok(true)
            },
            |_, _| {
                events.borrow_mut().push("save_sharing");
                Ok(true)
            },
            || events.borrow_mut().push("shutdown"),
            |r| r,
        )
        .unwrap()
        .unwrap();
        assert_eq!(res.label, "Renamed");
        assert_eq!(*events.borrow(), vec!["save_label"]);
    }

    #[test]
    fn update_account_rejects_duplicate_label_before_saving() {
        let events = RefCell::new(Vec::new());
        let row = sample_row("claude-cli", "sb-000000000001");
        let res = update_account_with(
            || Ok(Some(row)),
            || {
                Ok(vec![
                    ("sb-000000000001".into(), "Work".into()),
                    ("sb-000000000002".into(), "Other".into()),
                ])
            },
            Some("other"),
            Some(true),
            None,
            || false,
            |_| {
                events.borrow_mut().push("save_label");
                Ok(true)
            },
            |_, _| {
                events.borrow_mut().push("save_sharing");
                Ok(true)
            },
            || events.borrow_mut().push("shutdown"),
            |r| r,
        );
        assert_eq!(res.unwrap_err().0, StatusCode::CONFLICT);
        assert!(events.borrow().is_empty());
    }
}
