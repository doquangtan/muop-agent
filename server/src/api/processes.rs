//! API task manager: đọc danh sách tiến trình (REST, để đối soát sau mỗi thao tác) và dừng tiến trình.
//! Cập nhật định kỳ đi qua socket `process:update` (xem `processes::watch`).

use crate::models::{ProcessKillRequest, ProcessKillResponse, ProcessSnapshotResponse};
use axum::{extract::Query, http::StatusCode, response::IntoResponse, Json};
use serde::Deserialize;

#[derive(Deserialize)]
pub struct SnapshotQuery {
    #[serde(default, rename = "hostId")]
    pub host_id: i64,
}

/// Danh sách tiến trình hiện tại của máy (CPU, RAM từng tiến trình)
pub async fn handle_processes_snapshot(Query(q): Query<SnapshotQuery>) -> impl IntoResponse {
    match crate::processes::snapshot(q.host_id).await {
        Ok(snapshot) => (
            StatusCode::OK,
            Json(ProcessSnapshotResponse {
                ok: true,
                error: String::new(),
                snapshot: Some(snapshot),
            }),
        ),
        Err(e) => (
            StatusCode::BAD_REQUEST,
            Json(ProcessSnapshotResponse {
                ok: false,
                error: e,
                snapshot: None,
            }),
        ),
    }
}

/// Dừng tiến trình (TERM/KILL). Lỗi nghiệp vụ nằm trong `ok`/`error`, HTTP 200 để app hiện thông báo.
pub async fn handle_processes_kill(Json(req): Json<ProcessKillRequest>) -> impl IntoResponse {
    let res: ProcessKillResponse = crate::processes::kill(&req).await;
    (StatusCode::OK, Json(res))
}
