//! Mount project của máy khác về máy này (cùng bước tự chạy khi nhận lượt chat có `remoteProject`).

use axum::{extract::State, http::StatusCode, response::IntoResponse, Json};
use serde::Deserialize;
use serde_json::json;

use crate::chat::AppState;
use crate::fsmount;
use crate::models::RemoteProject;

/// Mount `remoteProject` về máy này và trả về điểm mount. Dùng để kiểm tra thủ công.
pub async fn handle_ensure(Json(req): Json<RemoteProject>) -> impl IntoResponse {
    match fsmount::resolve_chat_project(&req).await {
        Ok(m) => (
            StatusCode::OK,
            Json(json!({
                "ok": true,
                "mountPoint": m.mount_point.to_string_lossy(),
                "origin": m.origin,
            })),
        ),
        Err(e) => (
            StatusCode::SERVICE_UNAVAILABLE,
            Json(json!({ "ok": false, "error": e })),
        ),
    }
}

/// Máy chính đăng ký khi được thêm vào cầu nối: kiểm tra FUSE và kết nối tới máy chính (không mount).
pub async fn handle_register(Json(req): Json<RemoteProject>) -> impl IntoResponse {
    match tokio::task::spawn_blocking(move || fsmount::register_origin(&req)).await {
        Ok(Ok(origin)) => (
            StatusCode::OK,
            Json(json!({ "ok": true, "origin": origin })),
        ),
        Ok(Err(e)) => (
            StatusCode::SERVICE_UNAVAILABLE,
            Json(json!({ "ok": false, "error": e })),
        ),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "ok": false, "error": format!("lỗi nội bộ: {e}") })),
        ),
    }
}

/// Danh sách điểm mount của máy này (đang gắn và đã gỡ nhưng còn nhớ máy gốc)
pub async fn handle_list() -> impl IntoResponse {
    match tokio::task::spawn_blocking(fsmount::list_mounts).await {
        Ok(mounts) => (
            StatusCode::OK,
            Json(json!({ "ok": true, "mounts": mounts })),
        ),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "ok": false, "error": format!("lỗi nội bộ: {e}") })),
        ),
    }
}

/// Body của gỡ / mount lại: đường dẫn điểm mount (phải thuộc danh sách của máy này)
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MountPointRequest {
    pub mount_point: String,
}

/// Gỡ mount thủ công. Từ chối (409) khi có lượt chạy đang dùng project trên điểm mount này.
pub async fn handle_unmount(
    State(state): State<AppState>,
    Json(req): Json<MountPointRequest>,
) -> impl IntoResponse {
    let mount_point = req.mount_point.trim().to_string();
    let busy = {
        let streams = state
            .active_streams
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        streams
            .values()
            .any(|s| s.is_running && fsmount::stream_uses_mount(&s.project_path, &mount_point))
    };
    if busy {
        return (
            StatusCode::CONFLICT,
            Json(json!({
                "ok": false,
                "error": "Đang có lượt chạy trên project này. Hãy dừng lượt đó trước khi gỡ mount.",
            })),
        );
    }
    let mp = mount_point.clone();
    let result = tokio::task::spawn_blocking(move || fsmount::unmount(&mp)).await;
    tokio::task::spawn_blocking(fsmount::emit_list).await.ok();
    match result {
        Ok(Ok(())) => (
            StatusCode::OK,
            Json(json!({ "ok": true, "mountPoint": mount_point })),
        ),
        Ok(Err(e)) => (
            StatusCode::SERVICE_UNAVAILABLE,
            Json(json!({ "ok": false, "error": e })),
        ),
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(json!({ "ok": false, "error": format!("lỗi nội bộ: {e}") })),
        ),
    }
}
