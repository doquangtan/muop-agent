//! REST tài khoản agy chạy trong sandbox `bwrap`: khả dụng, danh sách, tạo, đổi tên, xóa,
//! và gắn tài khoản cho conversation.
//!
//! Lỗi nghiệp vụ trả `{ok:false,error}` kèm mã HTTP tương ứng. Mọi thao tác SQLite/đĩa chạy trong
//! `spawn_blocking`.

use crate::agy_account::{self, AccountKey};
use crate::agy_sandbox::{self, seed::InheritFromMain, SandboxProfile};
use crate::api::deletion::is_turn_running;
use crate::chat::AppState;
use crate::infra::store::{self, AgySandboxAccountRow};
use crate::models::{
    AgySandboxAccount, AgySandboxAvailability, AgySandboxCreateRequest, AgySandboxRenameRequest,
    ConversationAgyAccountRequest,
};
use axum::{
    extract::{Path, Query, State},
    http::StatusCode,
    response::{IntoResponse, Response},
    Json,
};
use serde::Serialize;
use serde_json::json;
use std::collections::HashMap;
use std::path::Path as FsPath;
use std::time::Duration;

/// Độ dài tối đa của nhãn tài khoản (ký tự).
const MAX_LABEL_CHARS: usize = 60;

fn fail(status: StatusCode, msg: &str) -> Response {
    (status, Json(json!({ "ok": false, "error": msg }))).into_response()
}

fn internal(msg: impl AsRef<str>) -> Response {
    fail(StatusCode::INTERNAL_SERVER_ERROR, msg.as_ref())
}

/// Chuẩn hóa nhãn: bỏ khoảng trắng đầu/cuối, không rỗng, không quá [`MAX_LABEL_CHARS`] ký tự.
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

/// Sinh `id` sandbox hợp lệ (`sb-` + 12 ký tự hex), thỏa `validate_id`.
fn new_account_id() -> String {
    let hex = uuid::Uuid::new_v4().simple().to_string();
    format!("sb-{}", &hex[..12])
}

fn availability() -> AgySandboxAvailability {
    if !agy_sandbox::is_supported() {
        return AgySandboxAvailability {
            supported: false,
            bwrap_path: String::new(),
            reason: agy_sandbox::LINUX_ONLY_ERR.to_string(),
        };
    }
    match agy_sandbox::bwrap_bin() {
        Ok(path) => AgySandboxAvailability {
            supported: true,
            bwrap_path: path.to_string_lossy().into_owned(),
            reason: String::new(),
        },
        Err(_) => AgySandboxAvailability {
            supported: false,
            bwrap_path: String::new(),
            reason: "Không tìm thấy bwrap. Cài gói bubblewrap (ví dụ `sudo apt install bubblewrap`) rồi thử lại"
                .to_string(),
        },
    }
}

fn to_dto_with(
    row: AgySandboxAccountRow,
    is_hub_running: impl FnOnce(&str) -> bool,
    is_keyring_ready: impl FnOnce(&str) -> bool,
) -> AgySandboxAccount {
    AgySandboxAccount {
        logged_in: !row.email.trim().is_empty(),
        hub_running: is_hub_running(&row.id),
        keyring_ready: is_keyring_ready(&row.id),
        share_git: row.share_git,
        share_ssh: row.share_ssh,
        id: row.id,
        label: row.label,
        email: row.email,
        plan: row.plan,
        enabled: row.enabled,
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct AgySandboxAccountDto {
    #[serde(flatten)]
    account: AgySandboxAccount,
    #[serde(skip_serializing_if = "Option::is_none")]
    tool_permission: Option<&'static str>,
}

fn tool_permission_from_settings(settings: &serde_json::Value) -> Option<&'static str> {
    let preset = settings.get("globalPreset")?.as_str()?;
    Some(if crate::chat::agy_preset_is_full(preset) {
        crate::chat::CLAUDE_PERMISSION_FULL
    } else {
        crate::chat::CLAUDE_PERMISSION_ASK
    })
}

/// Chuyển bản ghi DB sang DTO kèm trạng thái hub thật (không mở hub mới).
/// Có thể gọi heartbeat đồng bộ nên chỉ gọi bên trong `spawn_blocking`.
fn to_dto(row: AgySandboxAccountRow) -> AgySandboxAccountDto {
    // Ưu tiên hub Chat như Cascade. Chỉ báo quyền khi đọc được preset của tài khoản này.
    let hub = agy_account::any_hub_running_for(&AccountKey::Sandbox(row.id.clone()));
    let account = to_dto_with(
        row,
        |_| hub.is_some(),
        |id| SandboxProfile::new(id).is_ok_and(|p| agy_sandbox::keyring_ready(&p)),
    );
    let tool_permission = hub
        .and_then(|hub| {
            hub.call("GetPermissionSettings", &json!({}), Duration::from_secs(5))
                .ok()
        })
        .as_ref()
        .and_then(tool_permission_from_settings);
    AgySandboxAccountDto {
        account,
        tool_permission,
    }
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

/// Xóa tài khoản theo đúng thứ tự: kiểm tra tồn tại -> từ chối 409 nếu còn lượt chạy ->
/// dừng hub của tài khoản -> quên cache của tài khoản -> dừng phiên keyring (nằm trong thư mục
/// profile) -> xóa thư mục profile -> xóa bản ghi DB.
fn delete_account_with(
    exists: impl FnOnce() -> Result<bool, String>,
    has_running_turn: impl FnOnce() -> bool,
    shutdown_hub: impl FnOnce(),
    forget: impl FnOnce(),
    stop_keyring: impl FnOnce(),
    remove_dir: impl FnOnce() -> Result<bool, String>,
    delete_record: impl FnOnce() -> Result<bool, String>,
) -> Result<bool, (StatusCode, String)> {
    let internal_err = |e: String| (StatusCode::INTERNAL_SERVER_ERROR, e);
    if !exists().map_err(internal_err)? {
        return Ok(false);
    }
    if has_running_turn() {
        return Err((
            StatusCode::CONFLICT,
            "Tài khoản đang có lượt chat chạy, hãy dừng lượt đó trước khi xóa".to_string(),
        ));
    }
    shutdown_hub();
    forget();
    stop_keyring();
    remove_dir().map_err(internal_err)?;
    delete_record().map_err(internal_err)
}

/// Xóa thư mục profile `<root>/<id>`. Chỉ xóa khi `id` hợp lệ và đường dẫn thật (sau khi giải liên
/// kết) nằm ngay dưới `root`; liên kết mềm bị từ chối. `Ok(false)` nếu thư mục không tồn tại.
fn remove_profile_dir(root: &FsPath, id: &str) -> Result<bool, String> {
    agy_sandbox::validate_id(id)?;
    let target = root.join(id);
    let meta = match std::fs::symlink_metadata(&target) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(format!("Không đọc được {}: {e}", target.display())),
    };
    if meta.file_type().is_symlink() || !meta.is_dir() {
        return Err(format!(
            "{} không phải thư mục sandbox hợp lệ, không xóa",
            target.display()
        ));
    }
    let real_root = std::fs::canonicalize(root)
        .map_err(|e| format!("Không đọc được {}: {e}", root.display()))?;
    let real_target = std::fs::canonicalize(&target)
        .map_err(|e| format!("Không đọc được {}: {e}", target.display()))?;
    if real_target.parent() != Some(real_root.as_path()) {
        return Err("Đường dẫn nằm ngoài thư mục agy-sandboxes, không xóa".to_string());
    }
    std::fs::remove_dir_all(&real_target)
        .map_err(|e| format!("Không xóa được {}: {e}", real_target.display()))?;
    Ok(true)
}

fn streams_of(state: &AppState) -> HashMap<String, crate::models::ChatTurnStreamState> {
    state
        .active_streams
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default()
}

/// `GET /api/agy/sandbox`: sandbox có dùng được trên máy này không.
pub async fn handle_agy_sandbox_availability() -> Response {
    match tokio::task::spawn_blocking(availability).await {
        Ok(a) => (StatusCode::OK, Json(a)).into_response(),
        Err(e) => internal(format!("Không dò được bwrap: {e}")),
    }
}

/// `GET /api/agy/sandbox/accounts`
pub async fn handle_agy_sandbox_accounts_list() -> Response {
    let res = tokio::task::spawn_blocking(|| {
        let rows = store::list_agy_sandbox_accounts()?;
        Ok::<Vec<AgySandboxAccountDto>, String>(rows.into_iter().map(to_dto).collect())
    })
    .await;
    match res {
        Ok(Ok(accounts)) => (StatusCode::OK, Json(accounts)).into_response(),
        Ok(Err(e)) => internal(format!("Không đọc được danh sách tài khoản: {e}")),
        Err(e) => internal(format!("Lỗi nội bộ: {e}")),
    }
}

/// `POST /api/agy/sandbox/accounts` `{label}`: tạo tài khoản, thư mục profile (quyền 0700) và gieo cấu hình.
pub async fn handle_agy_sandbox_account_create(
    Json(req): Json<AgySandboxCreateRequest>,
) -> Response {
    let label = match normalize_label(&req.label) {
        Ok(l) => l,
        Err(e) => return fail(StatusCode::BAD_REQUEST, e),
    };
    let res = tokio::task::spawn_blocking(
        move || -> Result<AgySandboxAccountDto, (StatusCode, String)> {
            let avail = availability();
            if !avail.supported {
                return Err((StatusCode::CONFLICT, avail.reason));
            }
            let id = new_account_id();
            let profile = SandboxProfile::new(id.clone())
                .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
            profile
                .ensure_dirs()
                .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
            let row = AgySandboxAccountRow {
                share_git: false,
                share_ssh: false,
                id,
                label,
                email: String::new(),
                plan: String::new(),
                created_at: chrono::Utc::now().to_rfc3339(),
                enabled: true,
            };
            let root = agy_sandbox::sandboxes_root();
            finalize_create(
                || store::save_agy_sandbox_account(&row),
                || agy_sandbox::seed::seed_sandbox(&profile, &InheritFromMain::default()),
                || {
                    if let Err(de) = store::delete_agy_sandbox_account(&row.id) {
                        eprintln!(
                            "agy_sandbox: không dọn được bản ghi {} sau lỗi seed: {de}",
                            row.id
                        );
                    }
                },
                || {
                    if let Err(re) = remove_profile_dir(&root, &row.id) {
                        eprintln!(
                            "agy_sandbox: không dọn được thư mục profile {}: {re}",
                            row.id
                        );
                    }
                },
            )?;
            Ok(to_dto(row))
        },
    )
    .await;
    match res {
        Ok(Ok(dto)) => (StatusCode::OK, Json(dto)).into_response(),
        Ok(Err((status, msg))) => fail(status, &msg),
        Err(e) => internal(format!("Lỗi nội bộ: {e}")),
    }
}

/// `PATCH /api/agy/sandbox/accounts/:id` `{label?, shareGit?, shareSsh?}`: đổi tên và/hoặc cờ chia sẻ
/// git/ssh (thiếu cờ thì giữ nguyên). Đổi cờ bị từ chối 409 khi còn lượt chat đang chạy; nếu có đổi thì
/// dừng hub của tài khoản để lần sau dựng lại với bind mới.
pub async fn handle_agy_sandbox_account_rename(
    State(state): State<AppState>,
    Path(id): Path<String>,
    Json(req): Json<AgySandboxRenameRequest>,
) -> Response {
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
        move || -> Result<Option<AgySandboxAccountDto>, (StatusCode, String)> {
            let internal_err = |e: String| (StatusCode::INTERNAL_SERVER_ERROR, e);
            let Some(prev) = store::get_agy_sandbox_account(&id).map_err(internal_err)? else {
                return Ok(None);
            };
            let (_, changed) =
                merged_sharing((prev.share_git, prev.share_ssh), share_git, share_ssh);
            if changed
                && store::conversations_for_agy_account(&id)
                    .iter()
                    .any(|cid| is_turn_running(&streams, cid))
            {
                return Err((
                    StatusCode::CONFLICT,
                    "Tài khoản đang có lượt chat chạy, hãy dừng lượt đó trước khi đổi chia sẻ git/ssh"
                        .to_string(),
                ));
            }
            if let Some(label) = &label {
                if !store::rename_agy_sandbox_account(&id, label).map_err(internal_err)? {
                    return Ok(None);
                }
            }
            if changed {
                if !store::set_agy_sandbox_sharing(&id, share_git, share_ssh)
                    .map_err(internal_err)?
                {
                    return Ok(None);
                }
                // Bind mới chỉ có hiệu lực cho tiến trình khởi chạy sau đó: dừng hub để dựng lại
                agy_account::shutdown_hub_for(&AccountKey::Sandbox(id.clone()));
            }
            Ok(store::get_agy_sandbox_account(&id)
                .map_err(internal_err)?
                .map(to_dto))
        },
    )
    .await;
    match res {
        Ok(Ok(Some(dto))) => (StatusCode::OK, Json(dto)).into_response(),
        Ok(Ok(None)) => fail(StatusCode::NOT_FOUND, "Không tìm thấy tài khoản sandbox"),
        Ok(Err((status, msg))) => fail(status, &msg),
        Err(e) => internal(format!("Lỗi nội bộ: {e}")),
    }
}

/// `DELETE /api/agy/sandbox/accounts/:id`: từ chối khi còn lượt chat đang chạy dùng tài khoản này;
/// dừng hub của tài khoản, xóa thư mục profile (chỉ trong `agy-sandboxes`) rồi xóa bản ghi và các
/// liên kết conversation.
pub async fn handle_agy_sandbox_account_delete(
    State(state): State<AppState>,
    Path(id): Path<String>,
) -> Response {
    if agy_sandbox::validate_id(&id).is_err() {
        return fail(StatusCode::BAD_REQUEST, "Mã tài khoản sandbox không hợp lệ");
    }
    let streams = streams_of(&state);
    let res = tokio::task::spawn_blocking(move || -> Result<bool, (StatusCode, String)> {
        delete_account_with(
            || Ok(store::get_agy_sandbox_account(&id)?.is_some()),
            || {
                store::conversations_for_agy_account(&id)
                    .iter()
                    .any(|cid| is_turn_running(&streams, cid))
            },
            || agy_account::shutdown_hub_for(&AccountKey::Sandbox(id.clone())),
            || {
                crate::agy_auth::forget_sandbox(&id);
                crate::scanner::forget_sandbox_agy_models(&id);
            },
            || {
                // Phiên D-Bus/keyring của tài khoản sống trong thư mục profile: dừng trước khi xóa thư mục
                if let Ok(profile) = SandboxProfile::new(id.clone()) {
                    agy_sandbox::stop_session(&profile);
                }
            },
            || remove_profile_dir(&agy_sandbox::sandboxes_root(), &id),
            || store::delete_agy_sandbox_account(&id),
        )
    })
    .await;
    match res {
        Ok(Ok(true)) => (StatusCode::OK, Json(json!({ "ok": true }))).into_response(),
        Ok(Ok(false)) => fail(StatusCode::NOT_FOUND, "Không tìm thấy tài khoản sandbox"),
        Ok(Err((status, msg))) => fail(status, &msg),
        Err(e) => internal(format!("Lỗi nội bộ: {e}")),
    }
}

/// `GET /api/conversation/agy-account?id=<conversationId>`: tài khoản sandbox đang gắn (null nếu không).
pub async fn handle_conversation_agy_account_get(
    Query(params): Query<HashMap<String, String>>,
) -> Response {
    let cid = params
        .get("id")
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    if cid.is_empty() {
        return fail(StatusCode::BAD_REQUEST, "Thiếu id conversation");
    }
    let c = cid.clone();
    match tokio::task::spawn_blocking(move || store::get_conversation_agy_account(&c)).await {
        Ok(account_id) => (
            StatusCode::OK,
            Json(json!({ "conversationId": cid, "accountId": account_id })),
        )
            .into_response(),
        Err(e) => internal(format!("Lỗi nội bộ: {e}")),
    }
}

/// `PUT /api/conversation/agy-account` `{conversationId, accountId}`: gắn tài khoản sandbox cho
/// conversation; `accountId` rỗng/null thì gỡ. Từ chối khi conversation đang có lượt chạy.
pub async fn handle_conversation_agy_account_set(
    State(state): State<AppState>,
    Json(req): Json<ConversationAgyAccountRequest>,
) -> Response {
    let cid = req.conversation_id.trim().to_string();
    if cid.is_empty() {
        return fail(StatusCode::BAD_REQUEST, "Thiếu conversationId");
    }
    let account_id = req
        .account_id
        .map(|a| a.trim().to_string())
        .filter(|a| !a.is_empty());
    if let Some(a) = &account_id {
        if agy_sandbox::validate_id(a).is_err() {
            return fail(StatusCode::BAD_REQUEST, "Mã tài khoản sandbox không hợp lệ");
        }
    }
    let streams = streams_of(&state);
    let (c, a) = (cid.clone(), account_id.clone());
    let res = tokio::task::spawn_blocking(move || -> Result<(), (StatusCode, String)> {
        if is_turn_running(&streams, &c) {
            return Err((
                StatusCode::CONFLICT,
                "Conversation đang có lượt chạy, hãy chờ xong hoặc dừng lượt rồi đổi tài khoản"
                    .to_string(),
            ));
        }
        match a {
            Some(a) => {
                match store::get_agy_sandbox_account(&a)
                    .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?
                {
                    None => {
                        return Err((
                            StatusCode::NOT_FOUND,
                            "Không tìm thấy tài khoản sandbox".to_string(),
                        ))
                    }
                    Some(acc) if !acc.enabled => {
                        return Err((
                            StatusCode::CONFLICT,
                            "Tài khoản sandbox đang bị tắt".to_string(),
                        ))
                    }
                    Some(_) => {}
                }
                store::set_conversation_agy_account(&c, &a)
            }
            None => store::clear_conversation_agy_account(&c),
        }
        .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))
    })
    .await;
    match res {
        Ok(Ok(())) => (
            StatusCode::OK,
            Json(json!({ "ok": true, "conversationId": cid, "accountId": account_id })),
        )
            .into_response(),
        Ok(Err((status, msg))) => fail(status, &msg),
        Err(e) => internal(format!("Lỗi nội bộ: {e}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(tag: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!(
            "muop-sbx-api-{tag}-{}-{}",
            std::process::id(),
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn generated_id_is_valid() {
        for _ in 0..50 {
            let id = new_account_id();
            assert!(agy_sandbox::validate_id(&id).is_ok(), "{id}");
        }
    }

    #[test]
    fn label_is_normalized_and_validated() {
        assert_eq!(normalize_label("  Chính  ").unwrap(), "Chính");
        assert!(normalize_label("   ").is_err());
        assert!(normalize_label(&"a".repeat(MAX_LABEL_CHARS + 1)).is_err());
        assert!(normalize_label("a\nb").is_err());
    }

    #[test]
    fn remove_profile_dir_deletes_only_the_account_dir() {
        let base = temp_dir("ok");
        let root = base.join("agy-sandboxes");
        std::fs::create_dir_all(root.join("sb-a/home/.gemini")).unwrap();
        std::fs::create_dir_all(root.join("sb-b/home")).unwrap();
        assert!(remove_profile_dir(&root, "sb-a").unwrap());
        assert!(!root.join("sb-a").exists());
        assert!(root.join("sb-b").exists());
        assert!(!remove_profile_dir(&root, "sb-a").unwrap());
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn remove_profile_dir_rejects_path_traversal() {
        let base = temp_dir("trav");
        let root = base.join("agy-sandboxes");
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
    fn remove_profile_dir_rejects_symlink_to_outside() {
        let base = temp_dir("sym");
        let root = base.join("agy-sandboxes");
        std::fs::create_dir_all(&root).unwrap();
        let victim = base.join("victim");
        std::fs::create_dir_all(&victim).unwrap();
        std::fs::write(victim.join("keep.txt"), b"x").unwrap();
        std::os::unix::fs::symlink(&victim, root.join("sb-link")).unwrap();
        assert!(remove_profile_dir(&root, "sb-link").is_err());
        assert!(victim.join("keep.txt").exists());
        let _ = std::fs::remove_dir_all(&base);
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
    fn old_json_still_parses() {
        let acc: AgySandboxAccount = serde_json::from_value(serde_json::json!({
            "id": "sb-1", "label": "A", "email": "", "plan": "", "loggedIn": false,
            "hubRunning": false, "enabled": true
        }))
        .unwrap();
        assert!(!acc.share_git && !acc.share_ssh && !acc.keyring_ready);
        let req: AgySandboxRenameRequest =
            serde_json::from_value(serde_json::json!({ "label": "Mới" })).unwrap();
        assert!(req.share_git.is_none() && req.share_ssh.is_none());
        let req: AgySandboxRenameRequest =
            serde_json::from_value(serde_json::json!({ "shareGit": true })).unwrap();
        assert_eq!(req.share_git, Some(true));
        assert!(req.label.is_empty());
    }

    #[test]
    fn dto_serializes_camel_case() {
        let row = AgySandboxAccountRow {
            id: format!(
                "sb-none-{}",
                &uuid::Uuid::new_v4().simple().to_string()[..12]
            ),
            label: "A".into(),
            email: "a@b.c".into(),
            plan: "pro".into(),
            created_at: String::new(),
            enabled: true,
            share_git: true,
            share_ssh: false,
        };
        let dto = to_dto(row.clone());
        let v = serde_json::to_value(&dto).unwrap();
        assert_eq!(v["loggedIn"], true);
        assert_eq!(v["hubRunning"], false);
        assert_eq!(v["shareGit"], true);
        assert_eq!(v["shareSsh"], false);
        assert_eq!(v["keyringReady"], false);
        assert!(v.get("toolPermission").is_none());

        let running_dto = to_dto_with(row, |_| true, |_| true);
        assert!(running_dto.keyring_ready);
        let vr = serde_json::to_value(AgySandboxAccountDto {
            account: running_dto,
            tool_permission: tool_permission_from_settings(&json!({
                "globalPreset": "AGENT_PERMISSION_PRESET_TURBO"
            })),
        })
        .unwrap();
        assert_eq!(vr["hubRunning"], true);
        assert_eq!(vr["toolPermission"], "full");

        let a = serde_json::to_value(AgySandboxAvailability {
            supported: false,
            bwrap_path: String::new(),
            reason: "x".into(),
        })
        .unwrap();
        assert!(a.get("bwrapPath").is_some());
    }

    #[test]
    fn tool_permission_uses_the_accounts_reported_preset() {
        for (preset, mode) in [
            ("AGENT_PERMISSION_PRESET_DEFAULT", "ask"),
            ("AGENT_PERMISSION_PRESET_TURBO", "full"),
            ("AGENT_PERMISSION_PRESET_AUTO", "full"),
            ("AGENT_PERMISSION_PRESET_NONE", "full"),
        ] {
            assert_eq!(
                tool_permission_from_settings(&json!({"globalPreset": preset})),
                Some(mode)
            );
        }
        assert_eq!(tool_permission_from_settings(&json!({})), None);
    }

    #[test]
    fn finalize_create_ok_runs_save_then_seed_without_rollback() {
        let events = std::cell::RefCell::new(Vec::new());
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
        let events = std::cell::RefCell::new(Vec::new());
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
        let root = base.join("agy-sandboxes");
        let profile_home = root.join("sb-fail/home");
        std::fs::create_dir_all(&profile_home).unwrap();
        let events = std::cell::RefCell::new(Vec::new());
        let res = finalize_create(
            || {
                events.borrow_mut().push("save");
                Ok(())
            },
            || {
                events.borrow_mut().push("seed");
                agy_sandbox::seed::seed_profile_home(
                    &profile_home,
                    &profile_home,
                    &InheritFromMain::default(),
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
    fn delete_account_missing_returns_false_without_side_effects() {
        let events = std::cell::RefCell::new(Vec::new());
        let res = delete_account_with(
            || Ok(false),
            || {
                events.borrow_mut().push("running");
                false
            },
            || events.borrow_mut().push("shutdown"),
            || events.borrow_mut().push("forget"),
            || events.borrow_mut().push("stop_keyring"),
            || {
                events.borrow_mut().push("remove_dir");
                Ok(true)
            },
            || {
                events.borrow_mut().push("delete_record");
                Ok(true)
            },
        );
        assert_eq!(res, Ok(false));
        assert!(events.borrow().is_empty());
    }

    #[test]
    fn delete_account_running_turn_returns_conflict_without_shutdown() {
        let events = std::cell::RefCell::new(Vec::new());
        let res = delete_account_with(
            || Ok(true),
            || true,
            || events.borrow_mut().push("shutdown"),
            || events.borrow_mut().push("forget"),
            || events.borrow_mut().push("stop_keyring"),
            || {
                events.borrow_mut().push("remove_dir");
                Ok(true)
            },
            || {
                events.borrow_mut().push("delete_record");
                Ok(true)
            },
        );
        assert_eq!(res.unwrap_err().0, StatusCode::CONFLICT);
        assert!(events.borrow().is_empty());
    }

    #[test]
    fn delete_account_orders_shutdown_before_remove_and_delete() {
        let events = std::cell::RefCell::new(Vec::new());
        let res = delete_account_with(
            || Ok(true),
            || false,
            || events.borrow_mut().push("shutdown"),
            || events.borrow_mut().push("forget"),
            || events.borrow_mut().push("stop_keyring"),
            || {
                events.borrow_mut().push("remove_dir");
                Ok(true)
            },
            || {
                events.borrow_mut().push("delete_record");
                Ok(true)
            },
        );
        assert_eq!(res, Ok(true));
        assert_eq!(
            *events.borrow(),
            vec![
                "shutdown",
                "forget",
                "stop_keyring",
                "remove_dir",
                "delete_record"
            ]
        );
    }

    #[test]
    fn delete_account_remove_error_skips_record_delete() {
        let events = std::cell::RefCell::new(Vec::new());
        let res = delete_account_with(
            || Ok(true),
            || false,
            || events.borrow_mut().push("shutdown"),
            || events.borrow_mut().push("forget"),
            || events.borrow_mut().push("stop_keyring"),
            || {
                events.borrow_mut().push("remove_dir");
                Err("không xóa được".to_string())
            },
            || {
                events.borrow_mut().push("delete_record");
                Ok(true)
            },
        );
        assert_eq!(
            res,
            Err((
                StatusCode::INTERNAL_SERVER_ERROR,
                "không xóa được".to_string()
            ))
        );
        assert_eq!(
            *events.borrow(),
            vec!["shutdown", "forget", "stop_keyring", "remove_dir"]
        );
    }
}
