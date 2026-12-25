use crate::chat::AppState;
use crate::infra::app_version::app_version;
use crate::local_auth::verify::ProxyActorContext;
use crate::scanner;
use axum::{extract::State, response::IntoResponse, Extension, Json};
use chrono::Utc;
use serde_json::json;

pub async fn handle_ping(actor: Option<Extension<ProxyActorContext>>) -> impl IntoResponse {
    let hide_net = actor.is_some_and(|e| e.0.via_proxy)
        || std::env::var("MUOP_HIDE_NET_INFO")
            .ok()
            .is_some_and(|v| v == "1" || v.eq_ignore_ascii_case("true"));
    if hide_net {
        return Json(json!({
            "status": "ok",
            "app": "muop-agent-rust-server",
            "engine": "rust-axum-socketio",
            "serverVersion": app_version(),
            "timestamp": Utc::now().to_rfc3339(),
        }));
    }
    let ips = scanner::detect_lan_ips();
    let hostname = scanner::detect_hostname();
    Json(json!({
        "status": "ok",
        "app": "muop-agent-rust-server",
        "engine": "rust-axum-socketio",
        "serverVersion": app_version(),
        "hostname": hostname,
        "ips": ips,
        "port": scanner::DEFAULT_PORT,
        "timestamp": Utc::now().to_rfc3339(),
    }))
}

/// Metadata chung (project, model, máy chủ): `GET /api/meta`
pub async fn handle_meta(State(state): State<AppState>) -> impl IntoResponse {
    let streams = state
        .active_streams
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();
    let meta = tokio::task::spawn_blocking(move || {
        let sessions = scanner::scan_all_sessions(&streams, None, 500);
        scanner::build_meta(&sessions)
    })
    .await;
    match meta {
        Ok(m) => Json(serde_json::to_value(&m).unwrap_or_default()),
        Err(_) => Json(json!({ "error": "meta không sẵn sàng" })),
    }
}

/// Các lượt chat đang chạy: `GET /api/streams`
pub async fn handle_streams(State(state): State<AppState>) -> impl IntoResponse {
    let mut streams = state
        .active_streams
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();
    streams.extend(crate::bridge::active_peer_streams());
    streams.retain(|id, _| !crate::delegation::is_delegated_child(id));
    Json(json!({ "activeStreams": streams }))
}
