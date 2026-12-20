//! Cấu hình Telegram Bot và endpoint nhận webhook.
//!
//! - `GET  /api/telegram/state`        → trạng thái (token chỉ trả 4 ký tự cuối, người dùng và quyền)
//! - `POST /api/telegram/config`       → lưu BOT_TOKEN (để trống = giữ nguyên), URL, model
//! - `POST /api/telegram/bot/refresh`  → `getMe` bằng BOT_TOKEN đã lưu, lưu tên bot để hiện trong màn hình
//! - `POST /api/telegram/webhook/set`  → getMe, `setWebhook` tới `<URL>/api/telegram/webhook` và getWebhookInfo
//! - `POST /api/telegram/users/allow`  → cho phép hoặc tắt quyền tương tác của một người dùng
//! - `GET  /api/telegram/events`       → sự kiện webhook đã nhận, mới nhất trước (để gỡ lỗi)
//! - `POST /api/telegram/webhook`      → Telegram gọi tới đây (xác thực bằng `X-Telegram-Bot-Api-Secret-Token`)
//!
//! Lỗi nghiệp vụ trả HTTP 400/502 kèm `ok: false` và `error` tiếng Việt, cùng trạng thái hiện tại.

use crate::chat::AppState;
use crate::infra::store;
use crate::telegram::{self, api, webhook, TelegramBotState};
use crate::zalobot::Verification;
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
pub struct TelegramConfigRequest {
    #[serde(default)]
    pub token: String,
    #[serde(default)]
    pub url: String,
    #[serde(default)]
    pub model: String,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TelegramSetWebhookRequest {
    #[serde(default)]
    pub url: String,
    #[serde(default)]
    pub secret: String,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TelegramAllowRequest {
    #[serde(default)]
    pub user_id: String,
    #[serde(default)]
    pub allowed: bool,
}

/// Chạy việc đồng bộ (DB, curl) trên luồng blocking; lỗi join trả `None`
async fn run<T: Send + 'static>(f: impl FnOnce() -> T + Send + 'static) -> Option<T> {
    tokio::task::spawn_blocking(f).await.ok()
}

fn reply(status: StatusCode, st: TelegramBotState) -> (StatusCode, Json<TelegramBotState>) {
    (status, Json(st))
}

fn emit_update(state: &AppState) {
    if let Some(ns) = state.io.of("/") {
        let _ = ns.emit("telegram:update", &json!({}));
    }
}

async fn state_blocking(ok: bool, error: impl Into<String> + Send + 'static) -> TelegramBotState {
    let error = error.into();
    run(move || telegram::state(ok, error.clone()))
        .await
        .unwrap_or_else(|| telegram::state(false, "Lỗi nội bộ khi đọc cấu hình"))
}

/// `GET /api/telegram/state`
pub async fn handle_telegram_state() -> impl IntoResponse {
    let st = run(|| telegram::state(true, ""))
        .await
        .unwrap_or_else(|| telegram::state(false, "Lỗi nội bộ khi đọc cấu hình"));
    reply(StatusCode::OK, st)
}

/// `POST /api/telegram/config`: lưu token (nếu có), URL và model
pub async fn handle_telegram_config(Json(req): Json<TelegramConfigRequest>) -> impl IntoResponse {
    let outcome = run(move || -> Result<(), String> {
        let url = if req.url.trim().is_empty() {
            String::new()
        } else {
            crate::zalobot::validate_url(&req.url)?
        };
        let model = crate::zalobot::resolve_model(&req.model)?;
        if !req.token.trim().is_empty() && !telegram::save_token(&req.token) {
            return Err("Không lưu được BOT_TOKEN".to_string());
        }
        if !telegram::save_url(&url) || !telegram::save_model(&model) {
            return Err("Không lưu được cấu hình".to_string());
        }
        Ok(())
    })
    .await;
    match outcome {
        Some(Ok(())) => {
            telegram::spawn_sync_commands();
            reply(StatusCode::OK, state_blocking(true, "").await)
        }
        Some(Err(e)) => reply(StatusCode::BAD_REQUEST, state_blocking(false, e).await),
        None => reply(
            StatusCode::INTERNAL_SERVER_ERROR,
            state_blocking(false, "Lỗi nội bộ").await,
        ),
    }
}

/// `POST /api/telegram/webhook/set`: lấy tên bot, đăng ký webhook, rồi đọc lại trạng thái đăng ký.
/// URL và secret chỉ được lưu khi Telegram nhận yêu cầu.
pub async fn handle_telegram_set_webhook(
    Json(req): Json<TelegramSetWebhookRequest>,
) -> impl IntoResponse {
    let outcome = run(move || -> Result<TelegramBotState, (StatusCode, String)> {
        let cfg = telegram::load_config();
        if cfg.token.is_empty() {
            return Err((StatusCode::BAD_REQUEST, "Chưa nhập BOT_TOKEN".to_string()));
        }
        let url =
            crate::zalobot::validate_url(&req.url).map_err(|e| (StatusCode::BAD_REQUEST, e))?;
        telegram::validate_secret(&req.secret).map_err(|e| (StatusCode::BAD_REQUEST, e))?;
        let me = api::get_me(&cfg.token).map_err(|e| (StatusCode::BAD_GATEWAY, e))?;
        if let Some(err) = api::api_error(&me) {
            return Err((
                StatusCode::BAD_GATEWAY,
                format!("Telegram từ chối BOT_TOKEN: {err}"),
            ));
        }
        let bot = telegram::parse_bot_info(&me);
        let endpoint = telegram::webhook_endpoint(&url);
        // Telegram có thể gửi ngay các cập nhật đang chờ ngay khi đăng ký xong. Secret phải có trong cấu hình
        // TRƯỚC khi gọi setWebhook, nếu không webhook của chính server này trả 403 cho các cập nhật đó.
        let previous_secret = cfg.secret.clone();
        if !telegram::save_secret(&req.secret) {
            return Err((
                StatusCode::INTERNAL_SERVER_ERROR,
                "Không lưu được secret".to_string(),
            ));
        }
        let resp = match api::set_webhook(&cfg.token, &endpoint, &req.secret) {
            Ok(r) => r,
            Err(e) => {
                telegram::save_secret(&previous_secret);
                return Err((StatusCode::BAD_GATEWAY, e));
            }
        };
        if let Some(err) = api::api_error(&resp) {
            telegram::save_secret(&previous_secret);
            return Err((
                StatusCode::BAD_GATEWAY,
                format!("Telegram từ chối setWebhook: {err}"),
            ));
        }
        // Đọc lại từ Telegram để biết địa chỉ đã được ghi nhận và có lỗi gọi webhook hay không
        let verification = match api::get_webhook_info(&cfg.token) {
            Ok(info) => api::verification_of(&info, &endpoint, store::telegram_last_accepted_at()),
            Err(e) => Verification {
                ok: false,
                outcome: "unknown".to_string(),
                hint: e,
            },
        };
        if !telegram::save_url(&url)
            || !telegram::save_secret(&req.secret)
            || !telegram::save_bot_info(bot.as_ref())
            || !telegram::save_registration(&endpoint, &verification)
        {
            return Err((
                StatusCode::INTERNAL_SERVER_ERROR,
                "Telegram đã nhận webhook nhưng không lưu được cấu hình".to_string(),
            ));
        }
        Ok(telegram::state(true, ""))
    })
    .await;
    match outcome {
        Some(Ok(st)) => {
            telegram::spawn_sync_commands();
            reply(StatusCode::OK, st)
        }
        Some(Err((status, e))) => reply(status, state_blocking(false, e).await),
        None => reply(
            StatusCode::INTERNAL_SERVER_ERROR,
            state_blocking(false, "Lỗi nội bộ").await,
        ),
    }
}

/// `POST /api/telegram/bot/refresh`: gọi `getMe` bằng BOT_TOKEN đã lưu rồi lưu thông tin bot.
/// Lỗi (token sai, mạng) trả 400/502 kèm `ok: false`; thông tin cũ vẫn giữ nếu token chưa đổi.
pub async fn handle_telegram_bot_refresh() -> impl IntoResponse {
    let outcome = run(move || -> Result<(), (StatusCode, String)> {
        let cfg = telegram::load_config();
        if cfg.token.is_empty() {
            return Err((StatusCode::BAD_REQUEST, "Chưa nhập BOT_TOKEN".to_string()));
        }
        let resp = api::get_me(&cfg.token).map_err(|e| (StatusCode::BAD_GATEWAY, e))?;
        if let Some(err) = api::api_error(&resp) {
            return Err((
                StatusCode::BAD_GATEWAY,
                format!("Telegram từ chối BOT_TOKEN: {err}"),
            ));
        }
        let info = telegram::parse_bot_info(&resp).ok_or((
            StatusCode::BAD_GATEWAY,
            "Telegram không trả thông tin bot".to_string(),
        ))?;
        if !telegram::save_bot_info(Some(&info)) {
            return Err((
                StatusCode::INTERNAL_SERVER_ERROR,
                "Không lưu được thông tin bot".to_string(),
            ));
        }
        Ok(())
    })
    .await;
    match outcome {
        Some(Ok(())) => {
            telegram::spawn_sync_commands();
            reply(StatusCode::OK, state_blocking(true, "").await)
        }
        Some(Err((status, e))) => reply(status, state_blocking(false, e).await),
        None => reply(
            StatusCode::INTERNAL_SERVER_ERROR,
            state_blocking(false, "Lỗi nội bộ").await,
        ),
    }
}

/// `POST /api/telegram/users/allow`: bật hoặc tắt quyền tương tác của một người dùng
pub async fn handle_telegram_allow(
    State(state): State<AppState>,
    Json(req): Json<TelegramAllowRequest>,
) -> impl IntoResponse {
    let user_id = req.user_id.trim().to_string();
    let allowed = req.allowed;
    let outcome = run(move || -> Result<(), (StatusCode, String)> {
        if store::telegram_user_get(&user_id).is_none() {
            return Err((
                StatusCode::NOT_FOUND,
                "Người dùng này chưa nhắn tin với bot".to_string(),
            ));
        }
        if !store::telegram_user_set_allowed(&user_id, allowed) {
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
            reply(StatusCode::OK, state_blocking(true, "").await)
        }
        Some(Err((status, e))) => reply(status, state_blocking(false, e).await),
        None => reply(
            StatusCode::INTERNAL_SERVER_ERROR,
            state_blocking(false, "Lỗi nội bộ").await,
        ),
    }
}

/// `POST /api/telegram/webhook`: endpoint Telegram gọi. Xác thực secret, trả 200 ngay, xử lý ở nền.
pub async fn handle_telegram_webhook(
    State(state): State<AppState>,
    headers: HeaderMap,
    body: axum::body::Bytes,
) -> impl IntoResponse {
    let header = headers
        .get("x-telegram-bot-api-secret-token")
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
        .and_then(|v| {
            ["message", "edited_message", "callback_query"]
                .into_iter()
                .find(|k| v.get(*k).is_some())
        })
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
        "từ chối: sai hoặc thiếu X-Telegram-Bot-Api-Secret-Token"
    };
    let event_id = {
        let (name, chat, from, out, raw) = (
            event_name.clone(),
            chat_id.clone(),
            from_id.clone(),
            outcome.to_string(),
            raw.clone(),
        );
        run(move || store::insert_telegram_event(authorized, &name, &chat, &from, &out, &raw))
            .await
            .flatten()
    };
    if !authorized {
        return (
            StatusCode::FORBIDDEN,
            Json(json!({ "ok": false, "description": "Unauthorized" })),
        );
    }
    let Some(payload) = parsed else {
        if let Some(id) = event_id {
            store::set_telegram_event_outcome(id, "lỗi: body không phải JSON");
        }
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({ "ok": false, "description": "Body không phải JSON" })),
        );
    };
    tokio::spawn(webhook::handle_event(state, payload, event_id));
    (StatusCode::OK, Json(webhook::ack_body()))
}

/// `GET /api/telegram/events?limit=` → các sự kiện webhook đã lưu, mới nhất trước.
pub async fn handle_telegram_events(
    axum::extract::Query(params): axum::extract::Query<std::collections::HashMap<String, String>>,
) -> impl IntoResponse {
    let limit = params
        .get("limit")
        .and_then(|v| v.parse::<i64>().ok())
        .unwrap_or(50)
        .clamp(1, 500);
    let rows = run(move || store::list_telegram_events(limit))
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
