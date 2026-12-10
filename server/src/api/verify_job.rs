//! REST của job kiểm tra (`verify_*`), dùng bởi tool MCP trên cùng máy và bởi máy phụ khi project là mount.
//! Route mới, không thay đổi route nào khác. Lỗi nghiệp vụ trả trong JSON `{ok:false, error}`, HTTP 200.

use axum::{extract::Query, response::IntoResponse, Json};
use serde::Deserialize;

use crate::verify_job::route;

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
    Json(route::start_routed(body.project_path).await)
}

pub async fn handle_status(Query(q): Query<IdQuery>) -> impl IntoResponse {
    Json(route::status_routed(q.id).await)
}

pub async fn handle_cancel(Json(body): Json<CancelBody>) -> impl IntoResponse {
    Json(route::cancel_routed(body.id).await)
}
