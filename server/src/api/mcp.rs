//! Danh mục tool MCP của máy này cho menu "/" của app. Chỉ đọc danh mục tĩnh, không gọi ra ngoài.

use axum::{response::IntoResponse, Json};
use serde_json::json;

pub async fn handle_mcp_tools() -> impl IntoResponse {
    Json(json!({ "items": crate::mcp::catalog() }))
}
