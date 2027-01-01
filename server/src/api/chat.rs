use crate::chat;
use crate::chat::AppState;
use crate::chat::{ERR_CLAIM_UNAVAILABLE, ERR_CLIENT_ID_CONFLICT, ERR_OUTCOME_UNKNOWN};
use crate::infra::store::{
    self, ClientMessageRecord, CLIENT_MSG_ACCEPTED, CLIENT_MSG_FAILED, CLIENT_MSG_PENDING,
    CLIENT_MSG_UNKNOWN,
};
use crate::models::*;
use axum::{
    extract::{Query, State},
    http::{header, StatusCode},
    response::IntoResponse,
    Json,
};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::time::Duration;

/// Ảnh của tin người dùng hoặc kết quả công cụ trong lịch sử chat.
/// - `?path=<file>`: ảnh đã lưu trên máy chủ
/// - `?cid=<session>&codex=<khóa>&i=<n>`: ảnh trong rollout Codex
/// - `?cid=<session>&uuid=<dòng user>&i=<n>`: ảnh base64 trong transcript Claude
pub async fn handle_chat_attachment(Query(q): Query<HashMap<String, String>>) -> impl IntoResponse {
    let result = tokio::task::spawn_blocking(move || -> Result<(Vec<u8>, String), String> {
        if let Some(path) = q.get("path") {
            let (bytes, mime) = crate::chat::attachments::read_uploaded_image(path)?;
            return Ok((bytes, mime.to_string()));
        }
        let cid = q.get("cid").map(String::as_str).unwrap_or("");
        let uuid = q.get("uuid").map(String::as_str).unwrap_or("");
        let valid = |s: &str| {
            !s.is_empty()
                && s.chars()
                    .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
        };
        if !valid(cid) || (!q.contains_key("codex") && !valid(uuid)) {
            return Err("thiếu hoặc sai conversation/uuid".to_string());
        }
        let index: usize = q
            .get("i")
            .and_then(|i| i.parse().ok())
            .ok_or_else(|| "thiếu chỉ số ảnh".to_string())?;
        if let Some(key) = q.get("codex") {
            return crate::scanner::codex_rollout::read_image(cid, key, index)
                .ok_or_else(|| "Không tìm thấy ảnh Codex".to_string());
        }
        let file = crate::claude::code::find_session_file(cid)
            .ok_or_else(|| "không tìm thấy conversation".to_string())?;
        crate::chat::attachments::read_transcript_image(&file, uuid, index)
    })
    .await;

    match result {
        Ok(Ok((bytes, mime))) => ([(header::CONTENT_TYPE, mime)], bytes).into_response(),
        Ok(Err(error)) => (
            StatusCode::NOT_FOUND,
            Json(json!({"ok": false, "error": error})),
        )
            .into_response(),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({"ok": false, "error": format!("{e}")})),
        )
            .into_response(),
    }
}

/// Gửi lượt sang provider khác với conversation đang mở (agy ↔ Claude) bằng cơ chế bàn giao:
/// `POST /api/chat/handoff`. Trả về conversation đích để giao diện chuyển sang đó.
pub async fn handle_chat_handoff(
    State(state): State<AppState>,
    Json(req): Json<crate::chat::handoff::HandoffRequest>,
) -> impl IntoResponse {
    let client_id = req.client_message_id.clone().unwrap_or_default();
    let result = crate::chat::handoff::handoff(state.clone(), req).await;
    let status = if result.ok {
        StatusCode::OK
    } else {
        StatusCode::BAD_REQUEST
    };
    (status, Json(send_result_value(&client_id, &result)))
}

/// Payload HTTP cho `POST /api/chat/send`: giữ toàn bộ trường của [`ChatSendRequest`] và nhận thêm
/// `cliAccountId` (tài khoản sandbox của Claude/Codex).
#[derive(Debug, Clone, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChatSendHttpRequest {
    #[serde(flatten)]
    pub inner: ChatSendRequest,
    /// Tài khoản CLI sandbox (`sb-...`, hoặc `"main"` = tài khoản chính) cho Claude Code / Codex.
    #[serde(default)]
    pub cli_account_id: Option<String>,
}

impl ChatSendHttpRequest {
    /// Chuyển thành [`ChatSendRequest`] theo đúng provider đích:
    /// - `agy`: giữ `agyAccountId`, bỏ qua `cliAccountId`.
    /// - `claude-cli` / `codex`: ưu tiên `cliAccountId` (nếu có); không mang nhầm `agyAccountId` sang.
    pub(crate) fn into_request(self) -> ChatSendRequest {
        let mut req = self.inner;
        let cli_acc = self
            .cli_account_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let model_trimmed = req.model.trim();
        if model_trimmed.starts_with(crate::chat::OPENCODE_PREFIX) {
            req.agy_account_id = None;
        } else if !model_trimmed.is_empty() {
            let (provider, _) = crate::chat::resolve_model(model_trimmed);
            match provider {
                crate::chat::Provider::Agy => {}
                crate::chat::Provider::ClaudeCli | crate::chat::Provider::Codex => {
                    req.agy_account_id = cli_acc;
                }
            }
        } else if let Some(acc) = cli_acc {
            let has_agy = req
                .agy_account_id
                .as_deref()
                .map(str::trim)
                .is_some_and(|s| !s.is_empty());
            if !has_agy {
                req.agy_account_id = Some(acc);
            }
        }
        req
    }
}

pub async fn handle_chat_send(
    State(state): State<AppState>,
    Json(req): Json<ChatSendHttpRequest>,
) -> impl IntoResponse {
    let req = req.into_request();
    // Chỉ cần mã tin nhắn để dựng phản hồi: không giữ thêm bản sao nội dung và ảnh
    let client_id = req.client_message_id.clone().unwrap_or_default();
    let result = crate::chat::handoff::send_routed(state.clone(), req).await;
    // Phát cập nhật session chạy nền: quét session nặng không được làm chậm câu trả lời gửi tin
    {
        let st = state.clone();
        let cid = result.conversation_id.clone();
        tokio::task::spawn_blocking(move || {
            st.broadcast_session_update(&cid);
            st.emit_session_files_to_room(&cid);
        });
    }
    let status = if result.ok {
        StatusCode::OK
    } else {
        StatusCode::BAD_REQUEST
    };
    (status, Json(send_result_value(&client_id, &result)))
}

/// Yêu cầu gắn/gỡ tài khoản CLI sandbox cho conversation: `PUT /api/conversation/cli-account`.
#[derive(Debug, Clone, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ConversationCliAccountRequest {
    #[serde(default)]
    pub conversation_id: String,
    /// `"claude-cli"` (chấp nhận alias `"claude"`) hoặc `"codex"`. Bắt buộc khi gắn `accountId`.
    #[serde(default)]
    pub provider: Option<String>,
    /// Mã tài khoản sandbox (`sb-...`); rỗng, `null` hoặc `"main"` để gỡ về tài khoản chính.
    #[serde(default)]
    pub account_id: Option<String>,
}

fn parse_cli_provider(
    raw: Option<&str>,
) -> Result<Option<crate::cli_sandbox::CliKind>, &'static str> {
    let Some(p) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(None);
    };
    match p {
        "claude-cli" | "claude" => Ok(Some(crate::cli_sandbox::CliKind::Claude)),
        "codex" => Ok(Some(crate::cli_sandbox::CliKind::Codex)),
        _ => Err("provider phải là claude-cli hoặc codex"),
    }
}

fn update_conversation_cli_account_with(
    cid: &str,
    provider_raw: Option<&str>,
    account_raw: Option<&str>,
    is_running: impl FnOnce() -> bool,
    account_exists: impl FnOnce(crate::cli_sandbox::CliKind, &str) -> Result<bool, String>,
    set_link: impl FnOnce(&str, &str, &str) -> Result<(), String>,
    clear_link: impl FnOnce(&str) -> Result<(), String>,
) -> Result<(Option<&'static str>, Option<String>), (StatusCode, String)> {
    let cid = cid.trim();
    if cid.is_empty() {
        return Err((StatusCode::BAD_REQUEST, "Thiếu conversationId".to_string()));
    }
    let provider =
        parse_cli_provider(provider_raw).map_err(|e| (StatusCode::BAD_REQUEST, e.to_string()))?;
    let account_id = account_raw
        .map(str::trim)
        .filter(|a| !a.is_empty() && !a.eq_ignore_ascii_case("main"))
        .map(str::to_string);
    if let Some(a) = &account_id {
        if crate::cli_sandbox::validate_id(a).is_err() {
            return Err((
                StatusCode::BAD_REQUEST,
                "Mã tài khoản sandbox không hợp lệ".to_string(),
            ));
        }
        if provider.is_none() {
            return Err((
                StatusCode::BAD_REQUEST,
                "Thiếu provider (claude-cli hoặc codex)".to_string(),
            ));
        }
    }
    if is_running() {
        return Err((
            StatusCode::CONFLICT,
            "Conversation đang có lượt chạy, hãy chờ xong hoặc dừng lượt rồi đổi tài khoản"
                .to_string(),
        ));
    }
    match (provider, account_id) {
        (Some(kind), Some(a)) => {
            if !account_exists(kind, &a).map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))? {
                return Err((
                    StatusCode::NOT_FOUND,
                    "Không tìm thấy tài khoản sandbox".to_string(),
                ));
            }
            set_link(cid, kind.provider_key(), &a)
                .map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
            Ok((Some(kind.provider_key()), Some(a)))
        }
        (kind_opt, None) => {
            clear_link(cid).map_err(|e| (StatusCode::INTERNAL_SERVER_ERROR, e))?;
            Ok((kind_opt.map(|k| k.provider_key()), None))
        }
        (None, Some(_)) => unreachable!("đã kiểm tra thiếu provider phía trên"),
    }
}

/// `GET /api/conversation/cli-account?id=<cid>`: đọc liên kết tài khoản Claude/Codex sandbox của conversation.
#[allow(dead_code)]
pub async fn handle_conversation_cli_account_get(
    Query(params): Query<HashMap<String, String>>,
) -> impl IntoResponse {
    let cid = params
        .get("id")
        .or_else(|| params.get("conversationId"))
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    if cid.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({ "ok": false, "error": "Thiếu id conversation" })),
        );
    }
    let lookup = cid.clone();
    match tokio::task::spawn_blocking(move || store::get_conversation_cli_account(&lookup)).await {
        Ok(Some(row)) => (
            StatusCode::OK,
            Json(json!({
                "ok": true,
                "conversationId": cid,
                "provider": row.provider,
                "accountId": row.account_id,
            })),
        ),
        Ok(None) => (
            StatusCode::OK,
            Json(json!({
                "ok": true,
                "conversationId": cid,
                "provider": Value::Null,
                "accountId": Value::Null,
            })),
        ),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "ok": false, "error": format!("Lỗi nội bộ: {e}") })),
        ),
    }
}

/// `PUT /api/conversation/cli-account` `{conversationId, provider, accountId}`: gắn hoặc gỡ tài khoản CLI
/// sandbox cho conversation; trả 409 khi conversation đang có lượt chạy.
#[allow(dead_code)]
pub async fn handle_conversation_cli_account_set(
    State(state): State<AppState>,
    Json(req): Json<ConversationCliAccountRequest>,
) -> impl IntoResponse {
    let streams = state
        .active_streams
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();
    let cid = req.conversation_id.trim().to_string();
    let provider_raw = req.provider.clone();
    let account_raw = req.account_id.clone();
    let cid_for_task = cid.clone();
    let res = tokio::task::spawn_blocking(move || {
        update_conversation_cli_account_with(
            &cid_for_task,
            provider_raw.as_deref(),
            account_raw.as_deref(),
            || {
                crate::api::deletion::is_turn_running(&streams, &cid_for_task)
                    || crate::chat::claude_session_busy(&cid_for_task)
            },
            |kind, id| {
                store::get_cli_sandbox_account(kind.provider_key(), id).map(|row| row.is_some())
            },
            store::set_conversation_cli_account,
            store::clear_conversation_cli_account,
        )
    })
    .await;
    match res {
        Ok(Ok((provider, account_id))) => (
            StatusCode::OK,
            Json(json!({
                "ok": true,
                "conversationId": cid,
                "provider": provider,
                "accountId": account_id,
            })),
        ),
        Ok(Err((status, error))) => (status, Json(json!({ "ok": false, "error": error }))),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "ok": false, "error": format!("Lỗi nội bộ: {e}") })),
        ),
    }
}

/// Mã lỗi ổn định cho các lỗi của khử trùng (client không nên so chữ tiếng Việt)
fn send_error_code(error: &str) -> &'static str {
    if crate::delegation::lock::is_lock_error(error) {
        crate::delegation::lock::LOCK_ERROR_CODE
    } else if error == ERR_CLIENT_ID_CONFLICT {
        "clientMessageConflict"
    } else if error == ERR_CLAIM_UNAVAILABLE {
        "idempotencyUnavailable"
    } else if error == ERR_OUTCOME_UNKNOWN {
        "outcomeUnknown"
    } else {
        ""
    }
}

/// Dữ liệu dựng phản hồi gửi tin / tra cứu trạng thái
struct StatusView<'a> {
    client_id: &'a str,
    ok: bool,
    conversation_id: &'a str,
    project_path: &'a str,
    source: &'a str,
    delivery: &'a str,
    error: &'a str,
}

/// Trạng thái trả cho client: `accepted` (đã nhận, có thể chưa có id), `pending` (đang khởi chạy),
/// `failed` (chắc chắn chưa chạy, được gửi lại cùng mã), `unknown` (chưa rõ, không gửi lại tự động).
/// `row` là bản ghi hiện tại của mã (nguồn đúng); `Err`/`None` thì suy từ kết quả của lần gọi.
fn status_of(
    row: &Result<Option<ClientMessageRecord>, String>,
    ok: bool,
    code: &str,
) -> &'static str {
    // Lỗi của chính lần gọi này (trùng mã khác nội dung, không ghi được khóa) không phải trạng thái của lượt
    // đã lưu: lần gọi này chắc chắn không chạy gì
    if matches!(
        code,
        "clientMessageConflict" | "idempotencyUnavailable" | "pmLocked"
    ) {
        return CLIENT_MSG_FAILED_STATUS;
    }
    match row {
        Ok(Some(r)) => match r.effective_status(store::process_boot_id()) {
            CLIENT_MSG_ACCEPTED => "accepted",
            CLIENT_MSG_PENDING => "pending",
            CLIENT_MSG_UNKNOWN => "unknown",
            CLIENT_MSG_FAILED => "failed",
            _ => "unknown",
        },
        _ if ok => "accepted",
        _ => CLIENT_MSG_FAILED_STATUS,
    }
}

const CLIENT_MSG_FAILED_STATUS: &str = "failed";

fn status_json(view: &StatusView<'_>, status: &str, extra: Value) -> Value {
    let code = send_error_code(view.error);
    let root = if view.conversation_id.is_empty() {
        String::new()
    } else {
        crate::chat::thread::root_of(view.conversation_id)
    };
    let mut value = json!({
        "ok": view.ok,
        "clientMessageId": view.client_id,
        "conversationId": view.conversation_id,
        "rootId": root,
        "projectPath": view.project_path,
        "source": view.source,
        "delivery": view.delivery,
        "status": status,
        "error": view.error,
        "errorCode": code,
        // Chỉ `failed` chắc chắn chưa chạy gì; xung đột nội dung phải dùng mã mới chứ không gửi lại
        "retryable": status == "failed" && !matches!(code, "clientMessageConflict" | "pmLocked"),
    });
    if code == crate::delegation::lock::LOCK_ERROR_CODE {
        value["pmLocked"] = Value::Bool(true);
    }
    if let (Value::Object(map), Value::Object(more)) = (&mut value, extra) {
        map.extend(more);
    }
    value
}

/// Phản hồi gửi tin: `ok, clientMessageId, conversationId, rootId, projectPath, source, delivery, status,
/// error, errorCode, retryable`. Dùng chung cho HTTP và ack socket. `accepted` xác nhận đã nhận tin (có thể
/// chưa có id conversation); `pending`/`unknown` chỉ để tra cứu bằng `GET /api/chat/message-status`.
pub fn send_result_json(req: &ChatSendRequest, res: &ChatSendResponse) -> Value {
    send_result_value(req.client_message_id.as_deref().unwrap_or(""), res)
}

fn send_result_value(client_id: &str, res: &ChatSendResponse) -> Value {
    let client_id = client_id.trim();
    let row = if client_id.is_empty() {
        Ok(None)
    } else {
        store::client_message_get(client_id)
    };
    let status = status_of(&row, res.ok, send_error_code(&res.error));
    status_json(
        &StatusView {
            client_id,
            ok: res.ok,
            conversation_id: &res.conversation_id,
            project_path: &res.project_path,
            source: &res.source,
            delivery: &res.delivery,
            error: &res.error,
        },
        status,
        json!({}),
    )
}

/// Tra cứu kết quả gửi: `GET /api/chat/message-status?clientMessageId=<mã>[&wait=<ms>]`. Chỉ đọc, không khởi
/// chạy gì. `wait` (tối đa 10 giây) chờ một lần khi lượt còn `pending` hoặc chưa có id conversation; server
/// đánh thức khi bản ghi đổi, không có vòng hỏi lặp. Mã không có trong DB trả `status: "unknown"`, `found: false`.
pub async fn handle_message_status(Query(q): Query<HashMap<String, String>>) -> impl IntoResponse {
    let id = q
        .get("clientMessageId")
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    if id.is_empty() {
        // Không có mã: liệt kê các mã đã gửi vào một conversation (để gắn mã với bước người dùng)
        if let Some(cid) = q.get("conversationId").map(|s| s.trim().to_string()) {
            if !cid.is_empty() {
                let list_cid = cid.clone();
                let rows =
                    tokio::task::spawn_blocking(move || store::client_message_links(&list_cid))
                        .await
                        .unwrap_or_default();
                return (StatusCode::OK, Json(message_links_value(&cid, &rows)));
            }
        }
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "status": "failed", "error": "Thiếu clientMessageId"})),
        );
    }
    let wait_ms: u64 = q
        .get("wait")
        .and_then(|v| v.parse().ok())
        .unwrap_or(0)
        .min(MAX_STATUS_WAIT_MS);
    let deadline = tokio::time::Instant::now() + Duration::from_millis(wait_ms);
    loop {
        // Đăng ký chờ TRƯỚC khi đọc: thay đổi xảy ra giữa lúc đọc và lúc chờ vẫn đánh thức được
        let changed = store::client_message_notify().notified();
        let lookup_id = id.clone();
        let row = tokio::task::spawn_blocking(move || lookup_message(&lookup_id))
            .await
            .unwrap_or_else(|e| Err(format!("lỗi nội bộ: {e}")));
        let settled = !matches!(&row, Ok(Some(r)) if is_in_flight(r));
        let now = tokio::time::Instant::now();
        if settled || now >= deadline {
            return (StatusCode::OK, Json(message_status_value(&id, &row)));
        }
        let _ = tokio::time::timeout(deadline - now, changed).await;
    }
}

const MAX_STATUS_WAIT_MS: u64 = 10_000;

/// Các mã tin nhắn đã gửi vào một conversation, theo thời gian nhận. `promptDigest` là sha256 (hex) của chữ đã
/// cắt khoảng trắng: client khớp với bước người dùng của conversation theo nội dung và thời điểm. Chỉ là dữ
/// liệu định danh của server; bước người dùng chưa mang `clientMessageId` trong transcript.
fn message_links_value(conversation_id: &str, rows: &[ClientMessageRecord]) -> Value {
    let boot = store::process_boot_id();
    let messages: Vec<Value> = rows
        .iter()
        .map(|r| {
            json!({
                "clientMessageId": r.client_id,
                "status": status_of(&Ok(Some(r.clone())), true, ""),
                "delivery": r.delivery,
                "promptDigest": r.prompt_digest,
                "createdAt": r.created_at,
                "updatedAt": r.updated_at,
                "inThisProcess": r.boot_id == boot,
            })
        })
        .collect();
    json!({"ok": true, "conversationId": conversation_id, "messages": messages})
}

/// Còn đáng chờ: đang khởi chạy, hoặc đã nhận nhưng chưa có id conversation
fn is_in_flight(row: &ClientMessageRecord) -> bool {
    match row.effective_status(store::process_boot_id()) {
        CLIENT_MSG_PENDING => true,
        CLIENT_MSG_ACCEPTED => row.conversation_id.is_empty(),
        _ => false,
    }
}

/// Đọc bản ghi của mã. Lượt bàn giao đã chạy nhưng chưa gắn được conversation mới (`unknown`) có thể đã được
/// lượt con `handoff:<mã>` báo id sau đó: khi đó coi là đã nhận.
fn lookup_message(id: &str) -> Result<Option<ClientMessageRecord>, String> {
    let row = store::client_message_get(id)?;
    let Some(row) = row else {
        return Ok(None);
    };
    if row.effective_status(store::process_boot_id()) != CLIENT_MSG_UNKNOWN {
        return Ok(Some(row));
    }
    let alias = store::client_message_get(&format!("handoff:{id}"))?;
    match alias {
        Some(a) if a.status == CLIENT_MSG_ACCEPTED && !a.conversation_id.is_empty() => {
            store::client_message_accepted(id, &a.conversation_id, &a.source, &a.delivery, "");
            store::client_message_get(id)
        }
        _ => Ok(Some(row)),
    }
}

/// Phản hồi tra cứu từ bản ghi đã đọc. Hàm thuần, có test.
fn message_status_value(id: &str, row: &Result<Option<ClientMessageRecord>, String>) -> Value {
    match row {
        Err(error) => json!({
            "ok": false,
            "found": false,
            "clientMessageId": id,
            "status": "unknown",
            "errorCode": "statusUnavailable",
            "error": format!("Không đọc được trạng thái gửi: {error}"),
            "retryable": false,
        }),
        Ok(None) => json!({
            "ok": true,
            "found": false,
            "clientMessageId": id,
            "status": "unknown",
            "errorCode": "",
            "error": "",
            "retryable": false,
        }),
        Ok(Some(r)) => {
            let status = status_of(row, true, "");
            let error = if status == "unknown" && r.error.is_empty() {
                ERR_OUTCOME_UNKNOWN
            } else {
                r.error.as_str()
            };
            let code = if status == "unknown" {
                "outcomeUnknown"
            } else {
                ""
            };
            let mut value = status_json(
                &StatusView {
                    client_id: id,
                    ok: status == "accepted" || status == "pending",
                    conversation_id: &r.conversation_id,
                    project_path: &r.project_path,
                    source: &r.source,
                    delivery: &r.delivery,
                    error,
                },
                status,
                json!({"found": true, "createdAt": r.created_at, "updatedAt": r.updated_at}),
            );
            if let Value::Object(map) = &mut value {
                map.insert("errorCode".into(), json!(code));
            }
            value
        }
    }
}

/// Xác nhận hẹn gửi lại lượt bị giới hạn: `POST /api/chat/retry/confirm` `{conversationId, autoRetry}`.
/// `autoRetry` bật tự động cho các lần sau. 409 nếu không còn quyết định nào đang chờ.
pub async fn handle_chat_retry_confirm(
    State(state): State<AppState>,
    Json(req): Json<RetryConfirmRequest>,
) -> impl IntoResponse {
    let cid = req.conversation_id.trim();
    if cid.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": "Thiếu conversationId"})),
        );
    }
    match crate::chat::retry::confirm(&state, cid, req.auto_retry).await {
        Ok(pending) => (
            StatusCode::OK,
            Json(json!({
                "ok": true,
                "conversationId": cid,
                "autoRetry": req.auto_retry,
                "pending": pending,
            })),
        ),
        Err(error) => (
            StatusCode::CONFLICT,
            Json(json!({"ok": false, "conversationId": cid, "error": error})),
        ),
    }
}

/// Bỏ qua quyết định chờ xác nhận: `POST /api/chat/retry/dismiss` `{conversationId}`.
pub async fn handle_chat_retry_dismiss(
    State(state): State<AppState>,
    Json(req): Json<RetryConversationRequest>,
) -> impl IntoResponse {
    let cid = req.conversation_id.trim();
    if cid.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": "Thiếu conversationId"})),
        );
    }
    let dismissed = crate::chat::retry::dismiss(&state, cid);
    (
        StatusCode::OK,
        Json(json!({"ok": true, "dismissed": dismissed, "conversationId": cid})),
    )
}

/// Hủy lịch tự gửi lại sau rate limit của một conversation
pub async fn handle_chat_retry_cancel(
    State(state): State<AppState>,
    Json(req): Json<RetryConversationRequest>,
) -> impl IntoResponse {
    let cid = req.conversation_id.trim();
    if cid.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": "Thiếu conversationId"})),
        );
    }
    let cancelled = crate::chat::retry::cancel(&state, cid);
    // Trả lại trạng thái sau khi hủy để app thoát đếm ngược đúng lúc server xác nhận
    let pending = crate::chat::retry::pending_for(cid);
    (
        StatusCode::OK,
        Json(json!({
            "ok": true,
            "cancelled": cancelled,
            "conversationId": cid,
            "pending": pending,
        })),
    )
}

/// Hẹn giờ gửi tin nhắn: `POST /api/chat/schedule` `{conversationId, projectPath, model, agentName, prompt, delaySeconds}`.
/// Phản hồi `{ok, scheduled}`; lỗi trả 400 kèm `error`.
pub async fn handle_chat_schedule_create(
    State(state): State<AppState>,
    Json(req): Json<ScheduleSendRequest>,
) -> impl IntoResponse {
    match crate::chat::schedule::schedule(&state, req) {
        Ok(dto) => (StatusCode::OK, Json(json!({"ok": true, "scheduled": dto}))),
        Err(error) => (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": error})),
        ),
    }
}

/// Hủy lịch hẹn giờ gửi: `POST /api/chat/schedule/cancel` `{id}`. `cancelled: false` nếu lịch đã gửi hoặc đã hủy.
pub async fn handle_chat_schedule_cancel(
    State(state): State<AppState>,
    Json(req): Json<ScheduleCancelRequest>,
) -> impl IntoResponse {
    let id = req.id.trim();
    if id.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": "Thiếu id lịch hẹn giờ"})),
        );
    }
    let cancelled = crate::chat::schedule::cancel(&state, id);
    (
        StatusCode::OK,
        Json(json!({"ok": true, "cancelled": cancelled, "id": id})),
    )
}

/// Gửi ngay lịch tự gửi lại đang chờ, không đợi hết giờ: `POST /api/chat/retry/send-now` `{conversationId}`.
/// `sent: false` (HTTP 409) khi không có lịch nào đang chờ, ví dụ lịch đang đọc quota hoặc đã gửi xong.
pub async fn handle_chat_retry_send_now(
    State(state): State<AppState>,
    Json(req): Json<RetryConversationRequest>,
) -> impl IntoResponse {
    let cid = req.conversation_id.trim();
    if cid.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "sent": false, "error": "Thiếu conversationId"})),
        );
    }
    if crate::chat::retry::send_now(&state, cid) {
        (
            StatusCode::OK,
            Json(json!({"ok": true, "sent": true, "conversationId": cid})),
        )
    } else {
        (
            StatusCode::CONFLICT,
            Json(json!({
                "ok": false,
                "sent": false,
                "conversationId": cid,
                "error": "Không có lịch tự gửi lại đang chờ (đang tính giờ hoặc đã gửi)",
            })),
        )
    }
}

/// Cấu hình tự gửi lại của conversation: `GET /api/chat/retry/config?id=<cid>` (mặc định nếu chưa đặt)
pub async fn handle_chat_retry_config_get(
    Query(q): Query<HashMap<String, String>>,
) -> impl IntoResponse {
    let cid = q
        .get("id")
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    if cid.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": "Thiếu conversationId"})),
        );
    }
    let config =
        crate::infra::store::conversation_retry_config(&cid).unwrap_or_else(|| RetryConfigDto {
            conversation_id: cid.clone(),
            ..RetryConfigDto::default()
        });
    (StatusCode::OK, Json(json!({"ok": true, "config": config})))
}

/// Trạng thái gửi lại của một conversation, app đọc khi mở conversation:
/// `GET /api/chat/retry/state?id=` → `{ok, pending, decision, schedules}`.
/// `pending`/`decision` là null khi không có; `schedules` là các tin đã hẹn giờ còn chờ.
pub async fn handle_chat_retry_state_get(
    Query(q): Query<HashMap<String, String>>,
) -> impl IntoResponse {
    let cid = q
        .get("id")
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    if cid.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": "Thiếu conversationId"})),
        );
    }
    let pending = crate::chat::retry::pending_for(&cid);
    let decision = crate::chat::retry::decision_for(&cid);
    let schedules: Vec<crate::models::ScheduledSendDto> =
        crate::infra::store::list_scheduled_sends()
            .into_iter()
            .filter(|s| s.conversation_id == cid)
            .collect();
    (
        StatusCode::OK,
        Json(json!({
            "ok": true,
            "pending": pending,
            "decision": decision,
            "schedules": schedules,
        })),
    )
}

/// Lưu cấu hình tự gửi lại: `POST /api/chat/retry/config`. Áp dụng ngay cho lịch đang chờ của conversation.
pub async fn handle_chat_retry_config_save(
    State(state): State<AppState>,
    Json(mut cfg): Json<RetryConfigDto>,
) -> impl IntoResponse {
    cfg.conversation_id = cfg.conversation_id.trim().to_string();
    cfg.prompt = cfg.prompt.trim().to_string();
    if cfg.conversation_id.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": "Thiếu conversationId"})),
        );
    }
    if let Err(error) = crate::chat::retry::validate(&cfg) {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({"ok": false, "error": error})),
        );
    }
    if !crate::infra::store::set_conversation_retry_config(&cfg) {
        return (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({"ok": false, "error": "Không lưu được cấu hình tự gửi lại"})),
        );
    }
    crate::chat::retry::apply_config(&state, &cfg);
    (StatusCode::OK, Json(json!({"ok": true, "config": cfg})))
}

/// Trả lời yêu cầu quyền dùng tool của Claude (`can_use_tool`): `behavior` là `allow` hoặc `deny`
#[derive(Debug, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChatPermissionRequest {
    pub conversation_id: String,
    pub request_id: String,
    pub behavior: String,
    #[serde(default)]
    pub message: String,
}

/// Quyết định cho kế hoạch đang chờ duyệt (`ExitPlanMode`) của Claude: `approve`, `feedback` (ở lại plan
/// mode, `feedback` là góp ý) hoặc `cancel`. Trả lời trong cùng tiến trình, không mở lượt mới.
#[derive(Debug, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ChatPlanAnswerRequest {
    pub conversation_id: String,
    pub request_id: String,
    pub decision: String,
    #[serde(default)]
    pub feedback: String,
}

/// Tìm conversation thật đang giữ yêu cầu quyền/kế hoạch `request_id`: kiểm tra chính `cid` trước,
/// sau đó dò các thành viên trong chuỗi bàn giao (`thread::chain_conversation_ids`) để nút duyệt từ
/// giao diện (vốn gửi id root) luôn đi tới đúng phiên Main/sandbox đang chờ.
fn resolve_permission_target_cid(state: &AppState, cid: &str, request_id: &str) -> String {
    let has_match = |id: &str| {
        state
            .active_streams
            .lock()
            .ok()
            .and_then(|m| {
                m.get(id)
                    .and_then(|s| s.permission_request.as_ref())
                    .map(|p| p.request_id == request_id)
            })
            .unwrap_or(false)
    };
    if has_match(cid) {
        return cid.to_string();
    }
    for member in crate::chat::thread::chain_conversation_ids(cid) {
        if member != cid && has_match(&member) {
            return member;
        }
    }
    cid.to_string()
}

pub async fn handle_chat_plan_answer(
    State(state): State<AppState>,
    Json(req): Json<ChatPlanAnswerRequest>,
) -> impl IntoResponse {
    use crate::chat::PlanAnswer;
    let answer = match req.decision.trim() {
        "approve" => PlanAnswer::Approve,
        "feedback" => PlanAnswer::Stay(req.feedback.trim().to_string()),
        "cancel" => PlanAnswer::Cancel,
        _ => {
            return Json(
                json!({"ok": false, "error": "decision phải là approve, feedback hoặc cancel"}),
            );
        }
    };
    let target_cid =
        resolve_permission_target_cid(&state, req.conversation_id.trim(), req.request_id.trim());
    let result = if req.request_id.starts_with("oc-plan-") {
        crate::chat::opencode_session::answer_plan(
            &state,
            &target_cid,
            req.request_id.trim(),
            answer,
        )
        .await
    } else {
        crate::chat::answer_claude_plan(&state, &target_cid, req.request_id.trim(), answer).await
    };
    match result {
        Ok(()) => Json(json!({"ok": true, "error": ""})),
        Err(error) => Json(json!({"ok": false, "error": error})),
    }
}

pub async fn handle_chat_permission(
    State(state): State<AppState>,
    Json(req): Json<ChatPermissionRequest>,
) -> impl IntoResponse {
    let allow = match req.behavior.trim() {
        "allow" => true,
        "deny" => false,
        _ => {
            return Json(json!({"ok": false, "error": "behavior phải là allow hoặc deny"}));
        }
    };
    let reason = if req.message.trim().is_empty() {
        "Người dùng không cho phép dùng tool này."
    } else {
        req.message.trim()
    };
    let target_cid =
        resolve_permission_target_cid(&state, req.conversation_id.trim(), req.request_id.trim());
    let result = if crate::chat::opencode_session::active(&target_cid) {
        crate::chat::opencode_session::answer_permission(
            &target_cid,
            req.request_id.trim(),
            allow,
            reason,
        )
        .await
    } else {
        crate::chat::answer_claude_permission(
            &state,
            &target_cid,
            req.request_id.trim(),
            allow,
            reason,
        )
        .await
    };
    match result {
        Ok(()) => Json(json!({"ok": true, "error": ""})),
        Err(error) => Json(json!({"ok": false, "error": error})),
    }
}

/// Chế độ quyền theo provider: `claude` (lưu trên máy chủ, đổi được) hoặc `agy` (preset toàn cục của hub,
/// chỉ đọc ở đây: đổi nó ảnh hưởng cả Antigravity IDE)
#[derive(Debug, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PermissionModeQuery {
    #[serde(default)]
    pub provider: String,
    /// Tài khoản agy (`accountId`): rỗng hoặc `main` là Main. Chỉ dùng cho provider `agy`.
    #[serde(default)]
    pub account_id: String,
    /// Conversation (`conversationId`): nếu đã gắn tài khoản sandbox thì dùng tài khoản đó, ưu tiên hơn `accountId`.
    #[serde(default)]
    pub conversation_id: String,
}

#[derive(Debug, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PermissionModeRequest {
    pub provider: String,
    pub mode: String,
    /// Tùy chọn như `PermissionModeQuery.account_id`. JSON cũ không có trường này vẫn parse (= Main).
    #[serde(default)]
    pub account_id: Option<String>,
    /// Tùy chọn như `PermissionModeQuery.conversation_id`.
    #[serde(default)]
    pub conversation_id: Option<String>,
}

/// Chọn tài khoản agy cho route quyền (hàm thuần, có test). Liên kết của conversation (nếu có, không rỗng) ưu
/// tiên hơn `accountId`. Conversation chưa gắn (kể cả `new`) thì dùng `accountId`. Cả hai rỗng là Main.
pub(crate) fn pick_permission_account(
    linked: Option<&str>,
    requested: Option<&str>,
) -> Result<crate::agy_account::AccountKey, String> {
    let linked = linked.map(str::trim).filter(|s| !s.is_empty());
    crate::agy_account::AccountKey::from_account_id(linked.or(requested))
}

/// Thông báo khi tài khoản sandbox không có hub (thiếu token hoặc hub không chạy). Không bao giờ rơi về Main.
pub(crate) fn sandbox_hub_missing_error(label: &str) -> String {
    format!("Tài khoản sandbox {label} chưa có hub (cần đăng nhập lại để ghi token vào keyring)")
}

/// Lấy hub của tài khoản qua `lookup`. Main thiếu hub: báo chưa đăng nhập (như trước). Sandbox thiếu hub:
/// báo lỗi tiếng Việt có nhãn tài khoản, không rơi về hub của Main. `label` chỉ được gọi khi thật sự lỗi.
pub(crate) fn permission_hub_of<F, L>(
    account: &crate::agy_account::AccountKey,
    lookup: F,
    label: L,
) -> Result<crate::agy_hub::HubClient, String>
where
    F: FnOnce(&crate::agy_account::AccountKey) -> Option<crate::agy_hub::HubClient>,
    L: FnOnce() -> String,
{
    match lookup(account) {
        Some(client) => Ok(client),
        None => Err(match account {
            crate::agy_account::AccountKey::Main => {
                "Chưa đăng nhập agy hoặc hub chưa chạy".to_string()
            }
            crate::agy_account::AccountKey::Sandbox(_) => sandbox_hub_missing_error(&label()),
        }),
    }
}

/// Hub của tài khoản cho route quyền (mở hub nếu chưa chạy, như `hub_client_for`).
fn permission_hub(
    account: &crate::agy_account::AccountKey,
) -> Result<crate::agy_hub::HubClient, String> {
    permission_hub_of(account, crate::agy_account::hub_client_for, || {
        chat::account_label(account)
    })
}

/// Đọc liên kết conversation, chọn tài khoản và kiểm tra sandbox còn tồn tại. Đọc DB: gọi trong `spawn_blocking`.
fn resolve_permission_account(
    conversation_id: &str,
    requested: Option<&str>,
) -> Result<crate::agy_account::AccountKey, String> {
    let cid = conversation_id.trim();
    let linked = if cid.is_empty() {
        None
    } else {
        crate::infra::store::get_conversation_agy_account(cid)
    };
    let account = pick_permission_account(linked.as_deref(), requested)?;
    if let crate::agy_account::AccountKey::Sandbox(id) = &account {
        match crate::infra::store::get_agy_sandbox_account(id)? {
            Some(_) => {}
            None => return Err("Không tìm thấy tài khoản agy sandbox này".to_string()),
        }
    }
    Ok(account)
}

/// Chọn tài khoản CLI (Claude/Codex) cho route quyền (hàm thuần, có test).
/// Liên kết của conversation ưu tiên hơn `accountId`; rỗng/`main` = Main (`Ok(None)`).
pub(crate) fn pick_cli_permission_account(
    linked: Option<&str>,
    requested: Option<&str>,
) -> Result<Option<String>, String> {
    let linked = linked.map(str::trim).filter(|s| !s.is_empty());
    crate::chat::normalize_cli_account(linked.or(requested))
}

/// Xác thực tài khoản CLI sandbox cho route quyền (tách hàm kiểm tra tồn tại để test thuần).
/// Không bao giờ rơi về Main khi id sai hoặc tài khoản không tồn tại.
fn resolve_cli_permission_account_with(
    kind: crate::cli_sandbox::CliKind,
    linked: Option<&str>,
    requested: Option<&str>,
    exists_fn: impl FnOnce(&str) -> Result<bool, String>,
) -> Result<Option<String>, String> {
    let account = pick_cli_permission_account(linked, requested)?;
    if let Some(id) = account.as_deref() {
        if !exists_fn(id)? {
            return Err(crate::chat::cli_account_not_found_error(kind, id));
        }
    }
    Ok(account)
}

/// Đọc liên kết `conversation_cli_account`, chọn tài khoản và kiểm tra sandbox còn tồn tại.
fn resolve_cli_permission_account(
    kind: crate::cli_sandbox::CliKind,
    conversation_id: &str,
    requested: Option<&str>,
) -> Result<Option<String>, String> {
    let linked = crate::chat::linked_cli_account_of(kind, conversation_id);
    resolve_cli_permission_account_with(kind, linked.as_deref(), requested, |id| {
        crate::infra::store::get_cli_sandbox_account(kind.provider_key(), id)
            .map(|row| row.is_some())
    })
}

/// Dựng JSON phản hồi cho `GET /api/settings/permission` của Claude/Codex (chế độ dùng chung D6 + `accountId`).
fn cli_permission_get_value(
    provider: &str,
    account: Result<Option<String>, String>,
    shared_mode: Result<bool, String>,
) -> Value {
    let account_id = match account {
        Ok(acc) => acc.unwrap_or_default(),
        Err(error) => {
            return json!({
                "ok": false,
                "provider": provider,
                "mode": "",
                "accountId": "",
                "editable": false,
                "error": error,
            });
        }
    };
    match shared_mode {
        Ok(full) => {
            let mode = if full {
                crate::chat::CLAUDE_PERMISSION_FULL
            } else {
                crate::chat::CLAUDE_PERMISSION_ASK
            };
            json!({
                "ok": true,
                "provider": provider,
                "mode": mode,
                "accountId": account_id,
                "editable": true,
                "error": "",
            })
        }
        Err(error) => json!({
            "ok": false,
            "provider": provider,
            "mode": "",
            "accountId": account_id,
            "editable": false,
            "error": error,
        }),
    }
}

pub async fn handle_permission_mode_get(Query(q): Query<PermissionModeQuery>) -> impl IntoResponse {
    match q.provider.trim() {
        "claude" | "claude-cli" => {
            let conversation_id = q.conversation_id;
            let requested = q.account_id;
            let account = tokio::task::spawn_blocking(move || {
                resolve_cli_permission_account(
                    crate::cli_sandbox::CliKind::Claude,
                    &conversation_id,
                    Some(requested.as_str()),
                )
            })
            .await
            .unwrap_or_else(|e| Err(e.to_string()));
            // Chế độ quyền Claude dùng chung theo provider (D6)
            let shared_mode = Ok(crate::chat::claude_full_access());
            Json(cli_permission_get_value("claude", account, shared_mode))
        }
        "agy" => {
            let conversation_id = q.conversation_id;
            let requested = q.account_id;
            let reply = tokio::task::spawn_blocking(move || {
                let account =
                    resolve_permission_account(&conversation_id, Some(requested.as_str()))?;
                let hub = permission_hub(&account)?;
                hub.call(
                    "GetPermissionSettings",
                    &json!({}),
                    std::time::Duration::from_secs(10),
                )
                .map(|v| (account, v))
            })
            .await
            .unwrap_or_else(|e| Err(e.to_string()));
            match reply {
                Ok((account, v)) => {
                    let preset = v
                        .get("globalPreset")
                        .and_then(|x| x.as_str())
                        .unwrap_or("AGENT_PERMISSION_PRESET_UNSPECIFIED")
                        .to_string();
                    let mode = if crate::chat::agy_preset_is_full(&preset) {
                        crate::chat::CLAUDE_PERMISSION_FULL
                    } else {
                        crate::chat::CLAUDE_PERMISSION_ASK
                    };
                    Json(
                        json!({"ok": true, "provider": "agy", "mode": mode, "preset": preset, "accountId": account.db_id(), "editable": true, "error": ""}),
                    )
                }
                Err(error) => Json(
                    json!({"ok": false, "provider": "agy", "mode": "", "editable": false, "error": error}),
                ),
            }
        }
        // Quyền Codex đọc từ cấu hình Codex dùng chung (D6, cũng là cấu hình của extension VS Code)
        "opencode" => Json(crate::chat::opencode_session::permission_mode(None).await),
        "codex" => {
            let conversation_id = q.conversation_id;
            let requested = q.account_id;
            let account = tokio::task::spawn_blocking(move || {
                resolve_cli_permission_account(
                    crate::cli_sandbox::CliKind::Codex,
                    &conversation_id,
                    Some(requested.as_str()),
                )
            })
            .await
            .unwrap_or_else(|e| Err(e.to_string()));
            if account.is_err() {
                return Json(cli_permission_get_value("codex", account, Ok(false)));
            }
            let shared_mode = crate::chat::codex_permission_read().await;
            Json(cli_permission_get_value("codex", account, shared_mode))
        }
        _ => {
            Json(json!({"ok": false, "error": "provider phải là claude, agy, codex hoặc opencode"}))
        }
    }
}

pub async fn handle_permission_mode_set(
    State(state): State<AppState>,
    Json(req): Json<PermissionModeRequest>,
) -> impl IntoResponse {
    let full = match req.mode.trim() {
        crate::chat::CLAUDE_PERMISSION_FULL => true,
        crate::chat::CLAUDE_PERMISSION_ASK => false,
        _ => {
            return Json(json!({"ok": false, "error": "mode phải là ask hoặc full"}));
        }
    };
    let provider = req.provider.trim().to_string();
    let mode = if full {
        crate::chat::CLAUDE_PERMISSION_FULL
    } else {
        crate::chat::CLAUDE_PERMISSION_ASK
    };
    match provider.as_str() {
        "claude" | "claude-cli" => {
            let conversation_id = req.conversation_id.unwrap_or_default();
            let requested = req.account_id;
            let account = tokio::task::spawn_blocking(move || {
                resolve_cli_permission_account(
                    crate::cli_sandbox::CliKind::Claude,
                    &conversation_id,
                    requested.as_deref(),
                )
            })
            .await
            .unwrap_or_else(|e| Err(e.to_string()));
            let account_id = match account {
                Ok(acc) => acc.unwrap_or_default(),
                Err(error) => {
                    return Json(json!({"ok": false, "provider": "claude", "error": error}))
                }
            };
            if !crate::chat::set_claude_full_access(full) {
                return Json(json!({"ok": false, "error": "Không lưu được chế độ quyền"}));
            }
            Json(
                json!({"ok": true, "provider": "claude", "mode": mode, "accountId": account_id, "error": ""}),
            )
        }
        // Quyền agy là preset toàn cục của hub: đặt trên hub đang chạy (dùng chung với Antigravity IDE)
        // Preset của đúng tài khoản (conversation gắn sandbox thì đổi quyền của sandbox đó, không đổi Main)
        "agy" => {
            let conversation_id = req.conversation_id.unwrap_or_default();
            let requested = req.account_id;
            let result = tokio::task::spawn_blocking(move || {
                let account = resolve_permission_account(&conversation_id, requested.as_deref())?;
                // Kiểm tra hub trước để báo lỗi tiếng Việt rõ (sandbox thiếu hub), không rơi về Main
                permission_hub(&account)?;
                crate::chat::agy_set_preset_for(&account, full).map(|()| account)
            })
            .await;
            match result {
                Ok(Ok(account)) => Json(json!({
                    "ok": true,
                    "provider": "agy",
                    "mode": mode,
                    "accountId": account.db_id(),
                    "error": ""
                })),
                Ok(Err(error)) => Json(json!({"ok": false, "provider": "agy", "error": error})),
                Err(e) => Json(json!({"ok": false, "provider": "agy", "error": e.to_string()})),
            }
        }
        "opencode" => Json(crate::chat::opencode_session::permission_mode(Some(mode)).await),
        "codex" => {
            let conversation_id = req.conversation_id.unwrap_or_default();
            let requested = req.account_id;
            let account = tokio::task::spawn_blocking(move || {
                resolve_cli_permission_account(
                    crate::cli_sandbox::CliKind::Codex,
                    &conversation_id,
                    requested.as_deref(),
                )
            })
            .await
            .unwrap_or_else(|e| Err(e.to_string()));
            let account_id = match account {
                Ok(acc) => acc.unwrap_or_default(),
                Err(error) => {
                    return Json(json!({"ok": false, "provider": "codex", "error": error}))
                }
            };
            match crate::chat::codex_permission_write(full).await {
                Ok(()) => {
                    // Đổi sang toàn quyền thì duyệt luôn các yêu cầu đang treo của lượt Codex đang chạy
                    if full {
                        crate::chat::allow_pending_codex_approvals(&state);
                    }
                    Json(
                        json!({"ok": true, "provider": "codex", "mode": mode, "accountId": account_id, "error": ""}),
                    )
                }
                Err(error) => Json(json!({"ok": false, "provider": "codex", "error": error})),
            }
        }
        _ => {
            Json(json!({"ok": false, "error": "provider phải là claude, agy, codex hoặc opencode"}))
        }
    }
}

pub async fn handle_chat_stop(
    State(state): State<AppState>,
    Json(req): Json<ChatStopRequest>,
) -> impl IntoResponse {
    let stopped = chat::stop_chat_turn(&state, &req.conversation_id);
    Json(json!({ "ok": true, "stopped": stopped }))
}

#[cfg(test)]
mod permission_account_tests {
    use super::*;
    use crate::agy_account::AccountKey;
    use crate::agy_hub::HubClient;
    use std::cell::Cell;

    fn sandbox(id: &str) -> AccountKey {
        AccountKey::Sandbox(id.to_string())
    }

    #[test]
    fn no_conversation_and_no_account_means_main() {
        assert_eq!(
            pick_permission_account(None, None).unwrap(),
            AccountKey::Main
        );
        assert_eq!(
            pick_permission_account(None, Some("")).unwrap(),
            AccountKey::Main
        );
        assert_eq!(
            pick_permission_account(None, Some("  ")).unwrap(),
            AccountKey::Main
        );
        assert_eq!(
            pick_permission_account(None, Some("main")).unwrap(),
            AccountKey::Main
        );
    }

    #[test]
    fn requested_account_is_used_when_conversation_is_not_linked() {
        // Conversation mới (chưa gắn) hoặc không có conversationId: lấy accountId
        assert_eq!(
            pick_permission_account(None, Some("sb-0123456789ab")).unwrap(),
            sandbox("sb-0123456789ab")
        );
        assert_eq!(
            pick_permission_account(Some(""), Some("sb-0123456789ab")).unwrap(),
            sandbox("sb-0123456789ab")
        );
    }

    #[test]
    fn linked_conversation_wins_over_requested_account() {
        assert_eq!(
            pick_permission_account(Some("sb-0123456789ab"), Some("main")).unwrap(),
            sandbox("sb-0123456789ab")
        );
        assert_eq!(
            pick_permission_account(Some("sb-0123456789ab"), None).unwrap(),
            sandbox("sb-0123456789ab")
        );
    }

    #[test]
    fn invalid_account_ids_are_rejected() {
        assert!(pick_permission_account(None, Some("../etc")).is_err());
        assert!(pick_permission_account(Some("bad id!"), None).is_err());
        assert!(pick_permission_account(None, Some("sb-zz; rm -rf")).is_err());
    }

    #[test]
    fn sandbox_without_hub_reports_vietnamese_error_and_never_uses_main() {
        let main_asked = Cell::new(false);
        let err = permission_hub_of(
            &sandbox("sb-0123456789ab"),
            |a| {
                if a.is_main() {
                    main_asked.set(true);
                }
                None
            },
            || "Công việc".to_string(),
        )
        .err()
        .unwrap();
        assert_eq!(
            err,
            "Tài khoản sandbox Công việc chưa có hub (cần đăng nhập lại để ghi token vào keyring)"
        );
        assert!(!main_asked.get());
    }

    #[test]
    fn sandbox_uses_its_own_hub() {
        let seen = std::cell::RefCell::new(Vec::new());
        let client = permission_hub_of(
            &sandbox("sb-0123456789ab"),
            |a| {
                seen.borrow_mut().push(a.clone());
                Some(HubClient::new(2222, "sb"))
            },
            || unreachable!("label không được gọi khi hub có sẵn"),
        );
        assert!(client.is_ok());
        assert_eq!(*seen.borrow(), vec![sandbox("sb-0123456789ab")]);
    }

    #[test]
    fn main_without_hub_keeps_old_message() {
        let err = permission_hub_of(
            &AccountKey::Main,
            |_| None,
            || unreachable!("label không dùng cho Main"),
        )
        .err()
        .unwrap();
        assert_eq!(err, "Chưa đăng nhập agy hoặc hub chưa chạy");
    }

    #[test]
    fn request_without_new_fields_still_parses() {
        // Tương thích ngược: body cũ chỉ có provider và mode
        let req: PermissionModeRequest =
            serde_json::from_str(r#"{"provider":"agy","mode":"full"}"#).unwrap();
        assert_eq!(req.provider, "agy");
        assert!(req.account_id.is_none());
        assert!(req.conversation_id.is_none());
        let req: PermissionModeRequest = serde_json::from_str(
            r#"{"provider":"agy","mode":"ask","accountId":"sb-0123456789ab","conversationId":"c1"}"#,
        )
        .unwrap();
        assert_eq!(req.account_id.as_deref(), Some("sb-0123456789ab"));
        assert_eq!(req.conversation_id.as_deref(), Some("c1"));
    }

    #[test]
    fn query_without_new_fields_still_parses() {
        let q: PermissionModeQuery = serde_json::from_str(r#"{"provider":"agy"}"#).unwrap();
        assert_eq!(q.provider, "agy");
        assert!(q.account_id.is_empty());
        assert!(q.conversation_id.is_empty());
    }

    #[test]
    fn cli_permission_route_returns_account_id_and_shared_mode_without_falling_back_to_main() {
        use crate::cli_sandbox::CliKind;
        for (provider, kind) in [("claude", CliKind::Claude), ("codex", CliKind::Codex)] {
            // Main (rỗng / main) -> accountId rỗng, chế độ dùng chung
            let acc_main = resolve_cli_permission_account_with(kind, None, Some(""), |_| {
                unreachable!("Main không tra DB")
            });
            let v = cli_permission_get_value(provider, acc_main, Ok(true));
            assert_eq!(v["ok"], true);
            assert_eq!(v["provider"], provider);
            assert_eq!(v["mode"], "full");
            assert_eq!(v["accountId"], "");

            // Sandbox tồn tại -> trả đúng accountId + chế độ dùng chung (D6)
            let acc_sb =
                resolve_cli_permission_account_with(kind, None, Some("sb-0123456789ab"), |id| {
                    Ok(id == "sb-0123456789ab")
                });
            let v = cli_permission_get_value(provider, acc_sb, Ok(false));
            assert_eq!(v["ok"], true);
            assert_eq!(v["provider"], provider);
            assert_eq!(v["mode"], "ask");
            assert_eq!(v["accountId"], "sb-0123456789ab");
            assert_eq!(v["editable"], true);

            // Conversation đã gắn thắng accountId trên query
            let acc_linked = resolve_cli_permission_account_with(
                kind,
                Some("sb-111111111111"),
                Some("main"),
                |id| Ok(id == "sb-111111111111"),
            );
            assert_eq!(acc_linked.unwrap().as_deref(), Some("sb-111111111111"));

            // Sandbox không tồn tại -> lỗi tiếng Việt, KHÔNG rơi về Main
            let acc_missing =
                resolve_cli_permission_account_with(kind, None, Some("sb-000000000000"), |_| {
                    Ok(false)
                });
            let v = cli_permission_get_value(provider, acc_missing, Ok(true));
            assert_eq!(v["ok"], false);
            assert_eq!(v["editable"], false);
            assert!(
                v["error"]
                    .as_str()
                    .unwrap_or("")
                    .contains("Không tìm thấy tài khoản"),
                "{v}"
            );

            // Id không hợp lệ -> lỗi, không rơi về Main
            let acc_bad =
                resolve_cli_permission_account_with(kind, None, Some("../bad"), |_| unreachable!());
            assert!(acc_bad.is_err());
        }
    }

    #[test]
    fn chat_send_http_request_accepts_cli_account_id_without_affecting_agy() {
        // Claude nhận cliAccountId và bỏ qua agyAccountId lạc vào
        let req: ChatSendHttpRequest = serde_json::from_str(
            r#"{"prompt":"hi","model":"claude-cli:sonnet","cliAccountId":"sb-1","agyAccountId":"sb-agy"}"#,
        )
        .unwrap();
        let out = req.into_request();
        assert_eq!(out.agy_account_id.as_deref(), Some("sb-1"));

        // Codex nhận cliAccountId ("main" giữ nguyên để báo đổi về Main tường minh)
        let req: ChatSendHttpRequest = serde_json::from_str(
            r#"{"prompt":"hi","model":"codex:gpt-6-sol","cliAccountId":"main"}"#,
        )
        .unwrap();
        let out = req.into_request();
        assert_eq!(out.agy_account_id.as_deref(), Some("main"));

        // Claude không có cliAccountId nhưng có hậu tố @id -> để trống để normalize_account_model tách
        let req: ChatSendHttpRequest = serde_json::from_str(
            r#"{"prompt":"hi","model":"claude-cli:sonnet@sb-2","agyAccountId":"sb-agy"}"#,
        )
        .unwrap();
        let mut out = req.into_request();
        assert_eq!(out.agy_account_id, None);
        crate::chat::provider::normalize_account_model(&mut out);
        assert_eq!(out.model, "claude-cli:sonnet");
        assert_eq!(out.agy_account_id.as_deref(), Some("sb-2"));

        // Agy giữ nguyên agyAccountId, không bị cliAccountId ghi đè
        let req: ChatSendHttpRequest = serde_json::from_str(
            r#"{"prompt":"hi","model":"agy:gemini","agyAccountId":"sb-agy","cliAccountId":"sb-cli"}"#,
        )
        .unwrap();
        let out = req.into_request();
        assert_eq!(out.agy_account_id.as_deref(), Some("sb-agy"));

        // Payload cũ không có cliAccountId vẫn parse bình thường
        let req: ChatSendHttpRequest =
            serde_json::from_str(r#"{"prompt":"hi","model":"claude-cli:sonnet"}"#).unwrap();
        let out = req.into_request();
        assert_eq!(out.agy_account_id, None);
    }

    #[test]
    fn conversation_cli_account_update_handles_validation_409_404_and_success() {
        // Thiếu conversationId -> 400
        let err = update_conversation_cli_account_with(
            " ",
            Some("claude-cli"),
            Some("sb-0123456789ab"),
            || false,
            |_, _| Ok(true),
            |_, _, _| Ok(()),
            |_| Ok(()),
        )
        .unwrap_err();
        assert_eq!(err.0, StatusCode::BAD_REQUEST);

        // Id sandbox không hợp lệ -> 400
        let err = update_conversation_cli_account_with(
            "c1",
            Some("claude-cli"),
            Some("../bad"),
            || false,
            |_, _| Ok(true),
            |_, _, _| Ok(()),
            |_| Ok(()),
        )
        .unwrap_err();
        assert_eq!(err.0, StatusCode::BAD_REQUEST);

        // Thiếu provider khi gắn sandbox -> 400
        let err = update_conversation_cli_account_with(
            "c1",
            None,
            Some("sb-0123456789ab"),
            || false,
            |_, _| Ok(true),
            |_, _, _| Ok(()),
            |_| Ok(()),
        )
        .unwrap_err();
        assert_eq!(err.0, StatusCode::BAD_REQUEST);

        // Đang có lượt chạy -> 409 CONFLICT
        let err = update_conversation_cli_account_with(
            "c1",
            Some("claude-cli"),
            Some("sb-0123456789ab"),
            || true,
            |_, _| unreachable!("không kiểm DB khi đang có lượt chạy"),
            |_, _, _| unreachable!(),
            |_| unreachable!(),
        )
        .unwrap_err();
        assert_eq!(err.0, StatusCode::CONFLICT);

        // Tài khoản sandbox không tồn tại -> 404 NOT_FOUND
        let err = update_conversation_cli_account_with(
            "c1",
            Some("codex"),
            Some("sb-000000000000"),
            || false,
            |_, _| Ok(false),
            |_, _, _| unreachable!(),
            |_| unreachable!(),
        )
        .unwrap_err();
        assert_eq!(err.0, StatusCode::NOT_FOUND);

        // Gắn thành công (chấp nhận alias "claude" -> "claude-cli" và "codex")
        let linked = std::cell::RefCell::new(None);
        let ok = update_conversation_cli_account_with(
            "c1",
            Some("claude"),
            Some("sb-0123456789ab"),
            || false,
            |k, id| Ok(k == crate::cli_sandbox::CliKind::Claude && id == "sb-0123456789ab"),
            |cid, prov, acc| {
                *linked.borrow_mut() = Some((cid.to_string(), prov.to_string(), acc.to_string()));
                Ok(())
            },
            |_| unreachable!(),
        )
        .unwrap();
        assert_eq!(
            ok,
            (Some("claude-cli"), Some("sb-0123456789ab".to_string()))
        );
        assert_eq!(
            *linked.borrow(),
            Some((
                "c1".to_string(),
                "claude-cli".to_string(),
                "sb-0123456789ab".to_string()
            ))
        );

        // Gỡ về Main (rỗng hoặc "main")
        let cleared = Cell::new(false);
        let ok = update_conversation_cli_account_with(
            "c1",
            None,
            Some("main"),
            || false,
            |_, _| unreachable!(),
            |_, _, _| unreachable!(),
            |_| {
                cleared.set(true);
                Ok(())
            },
        )
        .unwrap();
        assert_eq!(ok, (None, None));
        assert!(cleared.get());
    }

    #[test]
    fn resolve_permission_target_cid_matches_direct_stream_request() {
        let (_layer, io) = socketioxide::SocketIo::new_layer();
        let state = AppState::new(io);
        state.active_streams.lock().unwrap().insert(
            "conv-sb".to_string(),
            ChatTurnStreamState {
                conversation_id: "conv-sb".to_string(),
                permission_request: Some(PermissionRequest {
                    request_id: "req-42".to_string(),
                    tool_name: "Bash".to_string(),
                    input: json!({}),
                    created_at: String::new(),
                }),
                ..Default::default()
            },
        );
        assert_eq!(
            resolve_permission_target_cid(&state, "conv-sb", "req-42"),
            "conv-sb"
        );
    }
}

#[cfg(test)]
mod send_status_tests {
    use super::*;

    fn record(status: &str, boot: &str, conv: &str) -> ClientMessageRecord {
        ClientMessageRecord {
            client_id: "m1".into(),
            conversation_id: conv.into(),
            status: status.into(),
            boot_id: boot.into(),
            error: if status == CLIENT_MSG_FAILED {
                "lỗi project".into()
            } else {
                String::new()
            },
            ..Default::default()
        }
    }

    fn response(ok: bool, error: &str) -> ChatSendResponse {
        ChatSendResponse {
            ok,
            conversation_id: String::new(),
            project_path: String::new(),
            error: error.into(),
            source: String::new(),
            delivery: String::new(),
        }
    }

    #[test]
    fn status_comes_from_the_stored_row() {
        let boot = store::process_boot_id();
        for (stored, want) in [
            (CLIENT_MSG_ACCEPTED, "accepted"),
            (CLIENT_MSG_PENDING, "pending"),
            (CLIENT_MSG_UNKNOWN, "unknown"),
            (CLIENT_MSG_FAILED, "failed"),
        ] {
            assert_eq!(
                status_of(&Ok(Some(record(stored, boot, ""))), true, ""),
                want
            );
        }
        // `pending` do lần chạy server khác để lại không còn ai chốt
        assert_eq!(
            status_of(
                &Ok(Some(record(CLIENT_MSG_PENDING, "boot-cũ", ""))),
                true,
                ""
            ),
            "unknown"
        );
    }

    #[test]
    fn without_a_row_the_status_follows_the_call() {
        assert_eq!(status_of(&Ok(None), true, ""), "accepted");
        assert_eq!(status_of(&Ok(None), false, ""), "failed");
        // DB đọc lỗi: không bịa trạng thái từ dòng, dựa vào kết quả của lần gọi
        assert_eq!(status_of(&Err("x".into()), false, ""), "failed");
    }

    #[test]
    fn conflict_and_unavailable_are_failures_of_this_call_whatever_the_row_says() {
        let boot = store::process_boot_id();
        let accepted = Ok(Some(record(CLIENT_MSG_ACCEPTED, boot, "c1")));
        assert_eq!(
            status_of(&accepted, false, "clientMessageConflict"),
            "failed"
        );
        assert_eq!(
            status_of(&accepted, false, "idempotencyUnavailable"),
            "failed"
        );
        assert_eq!(
            send_error_code(ERR_CLIENT_ID_CONFLICT),
            "clientMessageConflict"
        );
        assert_eq!(
            send_error_code(ERR_CLAIM_UNAVAILABLE),
            "idempotencyUnavailable"
        );
        assert_eq!(send_error_code(ERR_OUTCOME_UNKNOWN), "outcomeUnknown");
        assert_eq!(send_error_code("lỗi khác"), "");
    }

    #[test]
    fn send_json_carries_the_new_fields_and_the_old_ones() {
        let v = send_result_value("", &response(true, ""));
        for key in [
            "ok",
            "clientMessageId",
            "conversationId",
            "rootId",
            "projectPath",
            "source",
            "delivery",
            "status",
            "error",
            "errorCode",
            "retryable",
        ] {
            assert!(v.get(key).is_some(), "thiếu trường {key}");
        }
        assert_eq!(v["status"], "accepted");
        assert_eq!(v["retryable"], false);
        let v = send_result_value("", &response(false, "lỗi"));
        assert_eq!(
            (v["status"].as_str(), v["retryable"].as_bool()),
            (Some("failed"), Some(true))
        );
        let v = send_result_value("", &response(false, ERR_CLIENT_ID_CONFLICT));
        assert_eq!(v["errorCode"], "clientMessageConflict");
        assert_eq!(
            v["retryable"], false,
            "xung đột phải dùng mã mới, không gửi lại"
        );
    }

    #[test]
    fn lookup_reports_each_state_and_the_missing_and_db_error_cases() {
        let boot = store::process_boot_id();
        let v = message_status_value("m1", &Ok(Some(record(CLIENT_MSG_ACCEPTED, boot, ""))));
        assert_eq!(
            (v["status"].as_str(), v["found"].as_bool()),
            (Some("accepted"), Some(true))
        );
        let v = message_status_value("m1", &Ok(Some(record(CLIENT_MSG_PENDING, boot, ""))));
        assert_eq!(v["status"], "pending");
        assert_eq!(v["ok"], true);
        let v = message_status_value("m1", &Ok(Some(record(CLIENT_MSG_UNKNOWN, boot, ""))));
        assert_eq!(
            (v["status"].as_str(), v["errorCode"].as_str()),
            (Some("unknown"), Some("outcomeUnknown"))
        );
        assert_eq!(v["ok"], false);
        assert_eq!(v["retryable"], false);
        let v = message_status_value("m1", &Ok(Some(record(CLIENT_MSG_FAILED, boot, ""))));
        assert_eq!(
            (v["status"].as_str(), v["retryable"].as_bool()),
            (Some("failed"), Some(true))
        );
        assert_eq!(v["error"], "lỗi project");
        let v = message_status_value("m1", &Ok(None));
        assert_eq!(
            (v["status"].as_str(), v["found"].as_bool()),
            (Some("unknown"), Some(false))
        );
        let v = message_status_value("m1", &Err("disk".into()));
        assert_eq!(
            (v["ok"].as_bool(), v["errorCode"].as_str()),
            (Some(false), Some("statusUnavailable"))
        );
    }

    #[test]
    fn only_unsettled_rows_are_worth_waiting_for() {
        let boot = store::process_boot_id();
        assert!(is_in_flight(&record(CLIENT_MSG_PENDING, boot, "")));
        assert!(
            is_in_flight(&record(CLIENT_MSG_ACCEPTED, boot, "")),
            "đã nhận nhưng chưa có id"
        );
        assert!(!is_in_flight(&record(CLIENT_MSG_ACCEPTED, boot, "c1")));
        assert!(!is_in_flight(&record(CLIENT_MSG_FAILED, boot, "")));
        assert!(!is_in_flight(&record(CLIENT_MSG_UNKNOWN, boot, "")));
        assert!(
            !is_in_flight(&record(CLIENT_MSG_PENDING, "boot-cũ", "")),
            "unknown: không chờ"
        );
    }

    #[test]
    fn links_list_exposes_digest_and_status() {
        let boot = store::process_boot_id();
        let mut r = record(CLIENT_MSG_ACCEPTED, boot, "c1");
        r.prompt_digest = "abc".into();
        let v = message_links_value("c1", &[r]);
        assert_eq!(v["messages"][0]["promptDigest"], "abc");
        assert_eq!(v["messages"][0]["status"], "accepted");
        assert_eq!(v["messages"][0]["inThisProcess"], true);
    }

    #[test]
    fn pm_lock_error_is_flagged_and_not_retryable() {
        let res = ChatSendResponse {
            ok: false,
            conversation_id: String::new(),
            project_path: String::new(),
            error: "Kế hoạch PM đang chạy (Hoàn thành 1/2). Khung chat bị khóa.".into(),
            source: String::new(),
            delivery: String::new(),
        };
        let v = send_result_value("pm-lock-test-id", &res);
        assert_eq!(v["pmLocked"], true);
        assert_eq!(v["errorCode"], "pmLocked");
        assert_eq!(v["status"], "failed");
        assert_eq!(v["retryable"], false);
        let plain = send_result_value(
            "pm-lock-test-id",
            &ChatSendResponse {
                error: "Lỗi khác".into(),
                ..res
            },
        );
        assert!(plain.get("pmLocked").is_none());
        assert_eq!(plain["retryable"], true);
    }
}
