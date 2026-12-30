//! REST API cho nhận dạng giọng nói TinyASR:
//! - `GET /api/asr/status`
//! - `POST /api/asr/download`
//! - `POST /api/asr/language`
//! - `POST /api/asr/transcribe`

use crate::chat::AppState;
use axum::extract::State;
use axum::http::StatusCode;
use axum::Json;
use base64::Engine;
use serde::Deserialize;
use serde_json::{json, Value};

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
pub struct AsrDownloadRequest {
    pub language: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AsrLanguageRequest {
    pub language: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AsrTranscribeRequest {
    pub audio_base64: String,
    #[serde(default)]
    pub language: Option<String>,
}

pub async fn handle_asr_status(State(state): State<AppState>) -> Json<Value> {
    let asr = state.asr.clone();
    let status = tokio::task::spawn_blocking(move || asr.status())
        .await
        .unwrap_or_else(|_| state.asr.status());
    Json(serde_json::to_value(status).unwrap_or_else(|_| json!({})))
}

pub async fn handle_asr_download(
    State(state): State<AppState>,
    Json(req): Json<AsrDownloadRequest>,
) -> (StatusCode, Json<Value>) {
    match state.asr.start_download(req.language.as_deref()) {
        Ok(status) => (
            StatusCode::OK,
            Json(json!({ "ok": true, "status": status })),
        ),
        Err(error) => (
            StatusCode::BAD_REQUEST,
            Json(json!({ "ok": false, "error": error, "status": state.asr.status() })),
        ),
    }
}

pub async fn handle_asr_language(
    State(state): State<AppState>,
    Json(req): Json<AsrLanguageRequest>,
) -> (StatusCode, Json<Value>) {
    match state.asr.set_language(&req.language) {
        Ok(status) => (
            StatusCode::OK,
            Json(json!({ "ok": true, "status": status })),
        ),
        Err(error) => (
            StatusCode::BAD_REQUEST,
            Json(json!({ "ok": false, "error": error, "status": state.asr.status() })),
        ),
    }
}

pub async fn handle_asr_transcribe(
    State(state): State<AppState>,
    Json(req): Json<AsrTranscribeRequest>,
) -> (StatusCode, Json<Value>) {
    let raw = match base64::engine::general_purpose::STANDARD.decode(req.audio_base64.trim()) {
        Ok(b) if !b.is_empty() => b,
        Ok(_) => {
            return (
                StatusCode::BAD_REQUEST,
                Json(json!({
                    "ok": false,
                    "errorCode": "empty_audio",
                    "error": "Dữ liệu âm thanh rỗng."
                })),
            );
        }
        Err(e) => {
            return (
                StatusCode::BAD_REQUEST,
                Json(json!({
                    "ok": false,
                    "errorCode": "invalid_base64",
                    "error": format!("Dữ liệu base64 không hợp lệ: {e}")
                })),
            );
        }
    };

    let asr = state.asr.clone();
    let language = req.language.clone();
    let result = tokio::task::spawn_blocking(move || {
        asr.transcribe_offline(&raw, language.as_deref())
    })
    .await;

    match result {
        Ok(Ok((lang, text))) => (
            StatusCode::OK,
            Json(json!({
                "ok": true,
                "language": lang,
                "text": text,
            })),
        ),
        Ok(Err((code, error))) => {
            let status = if code == "model_not_installed" || code == "model_downloading" {
                StatusCode::PRECONDITION_FAILED
            } else {
                StatusCode::BAD_REQUEST
            };
            (
                status,
                Json(json!({
                    "ok": false,
                    "errorCode": code,
                    "error": error,
                })),
            )
        }
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({
                "ok": false,
                "errorCode": "internal_error",
                "error": format!("Lỗi xử lý nhận dạng giọng nói: {e}")
            })),
        ),
    }
}
