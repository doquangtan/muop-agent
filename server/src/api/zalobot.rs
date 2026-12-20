//! Cấu hình Zalo Bot và endpoint nhận webhook.
//!
//! - `GET  /api/zalobot/state`        → trạng thái (token chỉ trả 4 ký tự cuối, nhóm, danh sách user)
//! - `POST /api/zalobot/config`       → lưu BOT_TOKEN (để trống = giữ nguyên), URL, model
//! - `POST /api/zalobot/bot/refresh`  → `getMe` bằng BOT_TOKEN đã lưu, lưu tên bot để hiện trong màn hình
//! - `POST /api/zalobot/webhook/set`  → `setWebhook` tới `<URL>/api/zalobot/webhook` với secret
//! - `POST /api/zalobot/users/allow`  → bật/tắt quyền tương tác của một người dùng (mọi chat của họ)
//! - `POST /api/zalobot/webhook`      → Zalo gọi tới đây (xác thực bằng `X-Bot-Api-Secret-Token`)
//!
//! Lỗi nghiệp vụ trả HTTP 400/502 kèm `ok: false` và `error` tiếng Việt, cùng trạng thái hiện tại.

use crate::chat::AppState;
use crate::infra::store;
use crate::zalobot::{self, bot_api, webhook, Verification, ZaloBotState};
use axum::{
    extract::State,
    http::{HeaderMap, StatusCode},
    response::IntoResponse,
    Json,
};
use serde::Deserialize;
use serde_json::{json, Value};

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ZaloConfigRequest {
    #[serde(default)]
    pub token: String,
    #[serde(default)]
    pub url: String,
    #[serde(default)]
    pub model: String,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ZaloSetWebhookRequest {
    #[serde(default)]
    pub url: String,
    #[serde(default)]
    pub secret: String,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ZaloAllowRequest {
    #[serde(default)]
    pub user_id: String,
    #[serde(default)]
    pub allowed: bool,
}

/// Chạy việc đồng bộ (DB, curl) trên luồng blocking; lỗi join trả `None`
async fn run<T: Send + 'static>(f: impl FnOnce() -> T + Send + 'static) -> Option<T> {
    tokio::task::spawn_blocking(f).await.ok()
}

fn reply(status: StatusCode, st: ZaloBotState) -> (StatusCode, Json<ZaloBotState>) {
    (status, Json(st))
}

fn emit_update(state: &AppState) {
    if let Some(ns) = state.io.of("/") {
        let _ = ns.emit("zalobot:update", &json!({}));
    }
}

/// `GET /api/zalobot/state`
pub async fn handle_zalobot_state() -> impl IntoResponse {
    let st = run(|| zalobot::state(true, ""))
        .await
        .unwrap_or_else(|| zalobot::state(false, "Lỗi nội bộ khi đọc cấu hình"));
    reply(StatusCode::OK, st)
}

/// `POST /api/zalobot/config`: lưu token (nếu có), URL và model
pub async fn handle_zalobot_config(Json(req): Json<ZaloConfigRequest>) -> impl IntoResponse {
    let outcome = run(move || -> Result<(), String> {
        let url = if req.url.trim().is_empty() {
            String::new()
        } else {
            zalobot::validate_url(&req.url)?
        };
        let model = zalobot::resolve_model(&req.model)?;
        if !req.token.trim().is_empty() && !zalobot::save_token(&req.token) {
            return Err("Không lưu được BOT_TOKEN".to_string());
        }
        if !zalobot::save_url(&url) || !zalobot::save_model(&model) {
            return Err("Không lưu được cấu hình".to_string());
        }
        Ok(())
    })
    .await;
    match outcome {
        Some(Ok(())) => reply(StatusCode::OK, zalobot_state_blocking(true, "").await),
        Some(Err(e)) => reply(
            StatusCode::BAD_REQUEST,
            zalobot_state_blocking(false, e).await,
        ),
        None => reply(
            StatusCode::INTERNAL_SERVER_ERROR,
            zalobot_state_blocking(false, "Lỗi nội bộ").await,
        ),
    }
}

/// `POST /api/zalobot/bot/refresh`: gọi `getMe` bằng BOT_TOKEN đã lưu rồi lưu thông tin bot.
/// Lỗi (token sai, mạng) trả 400/502 kèm `ok: false`; thông tin cũ vẫn giữ nếu token chưa đổi.
pub async fn handle_zalobot_bot_refresh() -> impl IntoResponse {
    let outcome = run(move || -> Result<(), (StatusCode, String)> {
        let cfg = zalobot::load_config();
        if cfg.token.is_empty() {
            return Err((StatusCode::BAD_REQUEST, "Chưa nhập BOT_TOKEN".to_string()));
        }
        let resp = bot_api::get_me(&cfg.token).map_err(|e| (StatusCode::BAD_GATEWAY, e))?;
        if let Some(err) = bot_api::api_error(&resp) {
            return Err((
                StatusCode::BAD_GATEWAY,
                format!("Zalo từ chối BOT_TOKEN: {err}"),
            ));
        }
        let info = zalobot::parse_bot_info(&resp).ok_or((
            StatusCode::BAD_GATEWAY,
            "Zalo không trả thông tin bot".to_string(),
        ))?;
        if !zalobot::save_bot_info(Some(&info)) {
            return Err((
                StatusCode::INTERNAL_SERVER_ERROR,
                "Không lưu được thông tin bot".to_string(),
            ));
        }
        Ok(())
    })
    .await;
    match outcome {
        Some(Ok(())) => reply(StatusCode::OK, zalobot_state_blocking(true, "").await),
        Some(Err((status, e))) => reply(status, zalobot_state_blocking(false, e).await),
        None => reply(
            StatusCode::INTERNAL_SERVER_ERROR,
            zalobot_state_blocking(false, "Lỗi nội bộ").await,
        ),
    }
}

async fn zalobot_state_blocking(
    ok: bool,
    error: impl Into<String> + Send + 'static,
) -> ZaloBotState {
    let error = error.into();
    run(move || zalobot::state(ok, error.clone()))
        .await
        .unwrap_or_else(|| zalobot::state(false, "Lỗi nội bộ khi đọc cấu hình"))
}

/// Kết quả kiểm tra từ phản hồi `setWebhook` (`result.verification`)
fn verification_of(resp: &Value) -> Verification {
    resp.pointer("/result/verification")
        .and_then(|v| serde_json::from_value::<Verification>(v.clone()).ok())
        .unwrap_or(Verification {
            ok: false,
            outcome: "unknown".to_string(),
            hint: "Zalo không trả kết quả kiểm tra endpoint".to_string(),
        })
}

/// `POST /api/zalobot/webhook/set`: đăng ký webhook. URL và secret chỉ được lưu khi Zalo nhận yêu cầu.
pub async fn handle_zalobot_set_webhook(
    Json(req): Json<ZaloSetWebhookRequest>,
) -> impl IntoResponse {
    let outcome = run(move || -> Result<ZaloBotState, (StatusCode, String)> {
        let cfg = zalobot::load_config();
        if cfg.token.is_empty() {
            return Err((StatusCode::BAD_REQUEST, "Chưa nhập BOT_TOKEN".to_string()));
        }
        let url = zalobot::validate_url(&req.url).map_err(|e| (StatusCode::BAD_REQUEST, e))?;
        zalobot::validate_secret(&req.secret).map_err(|e| (StatusCode::BAD_REQUEST, e))?;
        let endpoint = zalobot::webhook_endpoint(&url);
        let resp = bot_api::set_webhook(&cfg.token, &endpoint, &req.secret)
            .map_err(|e| (StatusCode::BAD_GATEWAY, e))?;
        if let Some(err) = bot_api::api_error(&resp) {
            return Err((
                StatusCode::BAD_GATEWAY,
                format!("Zalo từ chối setWebhook: {err}"),
            ));
        }
        let verification = verification_of(&resp);
        if !zalobot::save_url(&url)
            || !zalobot::save_secret(&req.secret)
            || !zalobot::save_registration(&endpoint, &verification)
        {
            return Err((
                StatusCode::INTERNAL_SERVER_ERROR,
                "Zalo đã nhận webhook nhưng không lưu được cấu hình".to_string(),
            ));
        }
        Ok(zalobot::state(true, ""))
    })
    .await;
    match outcome {
        Some(Ok(st)) => reply(StatusCode::OK, st),
        Some(Err((status, e))) => reply(status, zalobot_state_blocking(false, e).await),
        None => reply(
            StatusCode::INTERNAL_SERVER_ERROR,
            zalobot_state_blocking(false, "Lỗi nội bộ").await,
        ),
    }
}

/// `POST /api/zalobot/users/allow`: bật hoặc tắt quyền tương tác của một người dùng Zalo
pub async fn handle_zalobot_allow(
    State(state): State<AppState>,
    Json(req): Json<ZaloAllowRequest>,
) -> impl IntoResponse {
    let user_id = req.user_id.trim().to_string();
    let allowed = req.allowed;
    let outcome = run(move || -> Result<(), (StatusCode, String)> {
        if !store::zalo_user_known(&user_id) {
            return Err((
                StatusCode::NOT_FOUND,
                "Người dùng này chưa nhắn tin với bot".to_string(),
            ));
        }
        if !store::zalo_user_set_allowed(&user_id, allowed) {
            return Err((
                StatusCode::INTERNAL_SERVER_ERROR,
                "Không lưu được quyền của người dùng".to_string(),
            ));
        }
        Ok(())
    })
    .await;
    match outcome {
        Some(Ok(())) => {
            emit_update(&state);
            reply(StatusCode::OK, zalobot_state_blocking(true, "").await)
        }
        Some(Err((status, e))) => reply(status, zalobot_state_blocking(false, e).await),
        None => reply(
            StatusCode::INTERNAL_SERVER_ERROR,
            zalobot_state_blocking(false, "Lỗi nội bộ").await,
        ),
    }
}

/// `POST /api/zalobot/webhook`: endpoint Zalo gọi. Xác thực secret, trả 200 ngay, xử lý ở nền.
pub async fn handle_zalobot_webhook(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: axum::body::Bytes,
) -> impl IntoResponse {
    let header = headers
        .get("x-bot-api-secret-token")
        .and_then(|v| v.to_str().ok())
        .map(str::to_string);
    let raw = String::from_utf8_lossy(&body).into_owned();
    let authorized = run(move || webhook::secret_matches(header.as_deref()))
        .await
        .unwrap_or(false);
    // Lưu mọi request trước khi xử lý (kể cả bị từ chối hoặc không đọc được JSON), để không mất sự kiện
    let parsed = serde_json::from_str::<Value>(&raw).ok();
    let event_name = parsed
        .as_ref()
        .and_then(|v| v.get("event_name"))
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let chat_id = parsed
        .as_ref()
        .and_then(|v| v.pointer("/message/chat/id"))
        .map(|v| v.to_string().trim_matches('"').to_string())
        .unwrap_or_default();
    let from_id = parsed
        .as_ref()
        .and_then(|v| v.pointer("/message/from/id"))
        .map(|v| v.to_string().trim_matches('"').to_string())
        .unwrap_or_default();
    let outcome = if authorized {
        "nhận"
    } else {
        "từ chối: sai hoặc thiếu X-Bot-Api-Secret-Token"
    };
    let event_id = {
        let (name, chat, from, out, raw) = (
            event_name.clone(),
            chat_id.clone(),
            from_id.clone(),
            outcome.to_string(),
            raw.clone(),
        );
        run(move || store::insert_zalo_event(authorized, &name, &chat, &from, &out, &raw))
            .await
            .flatten()
    };
    if !authorized {
        return (
            StatusCode::FORBIDDEN,
            Json(json!({ "message": "Unauthorized" })),
        );
    }
    let Some(payload) = parsed else {
        if let Some(id) = event_id {
            store::set_zalo_event_outcome(id, "lỗi: body không phải JSON");
        }
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({ "message": "Body không phải JSON" })),
        );
    };
    tokio::spawn(webhook::handle_event(state, payload, event_id));
    (StatusCode::OK, Json(webhook::ack_body()))
}

/// `GET /api/zalobot/events?limit=` → các sự kiện webhook đã lưu, mới nhất trước.
pub async fn handle_zalobot_events(
    axum::extract::Query(params): axum::extract::Query<std::collections::HashMap<String, String>>,
) -> impl IntoResponse {
    let limit = params
        .get("limit")
        .and_then(|v| v.parse::<i64>().ok())
        .unwrap_or(50)
        .clamp(1, 500);
    let rows = run(move || store::list_zalo_events(limit))
        .await
        .unwrap_or_default();
    let events: Vec<Value> = rows
        .into_iter()
        .map(|r| {
            json!({
                "id": r.id,
                "receivedAt": r.received_at,
                "authorized": r.authorized,
                "eventName": r.event_name,
                "chatId": r.chat_id,
                "fromId": r.from_id,
                "outcome": r.outcome,
                "payload": serde_json::from_str::<Value>(&r.payload_json)
                    .unwrap_or(Value::String(r.payload_json)),
            })
        })
        .collect();
    Json(json!({ "ok": true, "events": events }))
}
