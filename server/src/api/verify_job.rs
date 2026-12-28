//! REST của job kiểm tra (`verify_*`), dùng bởi tool MCP trên cùng máy.
//! Route mới, không thay đổi route nào khác. Lỗi nghiệp vụ trả trong JSON `{ok:false, error}`, HTTP 200.

use axum::{extract::Query, response::IntoResponse, Json};
use serde::Deserialize;

use crate::verify_job::{cancel_local, start_local, status_local};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StartBody {
    #[serde(default)]
    pub project_path: String,
}

#[derive(Deserialize)]
pub struct IdQuery {
    #[serde(default)]
    pub id: String,
}

#[derive(Deserialize)]
pub struct CancelBody {
    #[serde(default)]
    pub id: String,
}

pub async fn handle_start(Json(body): Json<StartBody>) -> impl IntoResponse {
    let result = tokio::task::spawn_blocking(move || start_local(&body.project_path))
        .await
        .unwrap_or_else(
            |e| serde_json::json!({ "ok": false, "error": format!("lỗi nội bộ: {e}") }),
        );
    Json(result)
}

pub async fn handle_status(Query(q): Query<IdQuery>) -> impl IntoResponse {
    Json(status_local(&q.id))
}

pub async fn handle_cancel(Json(body): Json<CancelBody>) -> impl IntoResponse {
    Json(cancel_local(&body.id))
}
