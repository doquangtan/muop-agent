use crate::chat::AppState;
use crate::infra::app_version::app_version;
use crate::local_auth::verify::ProxyActorContext;
use crate::scanner;
use axum::{extract::State, response::IntoResponse, Extension, Json};
use chrono::Utc;
use serde_json::{json, Value};
use std::collections::HashMap;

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

/// Chuyển danh sách model sandbox Claude/Codex sang mảng JSON cùng dạng với `agySandboxModels`,
/// kèm `modelLabels` cho từng model của tài khoản: `{ accountId, label, modelIds, modelLabels }`.
pub fn sandbox_models_to_json(items: &[scanner::SandboxCliModels]) -> Vec<Value> {
    items
        .iter()
        .map(|entry| {
            let model_ids: Vec<&str> = entry.models.iter().map(|m| m.id.as_str()).collect();
            let model_labels: HashMap<&str, &str> = entry
                .models
                .iter()
                .map(|m| (m.id.as_str(), m.label.as_str()))
                .collect();
            json!({
                "accountId": entry.account_id,
                "label": entry.label,
                "modelIds": model_ids,
                "modelLabels": model_labels,
            })
        })
        .collect()
}

/// Gắn `claudeSandboxModels` và `codexSandboxModels` vào JSON của `/api/meta`.
pub fn attach_sandbox_models(
    val: &mut Value,
    claude: &[scanner::SandboxCliModels],
    codex: &[scanner::SandboxCliModels],
) {
    if let Some(obj) = val.as_object_mut() {
        obj.insert(
            "claudeSandboxModels".to_string(),
            Value::Array(sandbox_models_to_json(claude)),
        );
        obj.insert(
            "codexSandboxModels".to_string(),
            Value::Array(sandbox_models_to_json(codex)),
        );
    }
}

/// Metadata chung (project, model, máy chủ): `GET /api/meta`
pub async fn handle_meta(State(state): State<AppState>) -> impl IntoResponse {
    scanner::refresh_opencode_catalog().await;
    let streams = state
        .active_streams
        .lock()
        .map(|g| g.clone())
        .unwrap_or_default();
    let meta = tokio::task::spawn_blocking(move || {
        let sessions = scanner::scan_all_sessions(&streams, None, 500);
        let mut val = serde_json::to_value(scanner::build_meta(&sessions)).unwrap_or_default();
        let claude = scanner::claude_sandbox_models();
        let codex = scanner::codex_sandbox_models();
        attach_sandbox_models(&mut val, &claude, &codex);
        val
    })
    .await;
    match meta {
        Ok(v) => Json(v),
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
    streams.retain(|id, _| !crate::delegation::is_delegated_child(id));
    Json(json!({ "activeStreams": streams }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn meta_attaches_claude_and_codex_sandbox_model_groups() {
        let mut val = json!({
            "availableModels": ["agy:gemini-test"],
            "agySandboxModels": []
        });
        let claude = vec![scanner::SandboxCliModels {
            account_id: "sb-000000000001".into(),
            label: "Claude Work".into(),
            models: vec![scanner::SandboxCliModel {
                id: "claude-cli:claude-sonnet-5-5-high".into(),
                label: "Claude Sonnet 5.5".into(),
            }],
        }];
        let codex = vec![scanner::SandboxCliModels {
            account_id: "sb-000000000002".into(),
            label: "Codex Dev".into(),
            models: vec![scanner::SandboxCliModel {
                id: "codex:gpt-5-high".into(),
                label: "GPT 5".into(),
            }],
        }];
        attach_sandbox_models(&mut val, &claude, &codex);

        let cm = &val["claudeSandboxModels"][0];
        assert_eq!(cm["accountId"], "sb-000000000001");
        assert_eq!(cm["label"], "Claude Work");
        assert_eq!(cm["modelIds"], json!(["claude-cli:claude-sonnet-5-5-high"]));
        assert_eq!(
            cm["modelLabels"]["claude-cli:claude-sonnet-5-5-high"],
            "Claude Sonnet 5.5"
        );

        let xm = &val["codexSandboxModels"][0];
        assert_eq!(xm["accountId"], "sb-000000000002");
        assert_eq!(xm["label"], "Codex Dev");
        assert_eq!(xm["modelIds"], json!(["codex:gpt-5-high"]));
        assert_eq!(xm["modelLabels"]["codex:gpt-5-high"], "GPT 5");
    }

    #[test]
    fn meta_attaches_empty_arrays_when_no_sandbox_models() {
        let mut val = json!({});
        attach_sandbox_models(&mut val, &[], &[]);
        assert_eq!(val["claudeSandboxModels"], json!([]));
        assert_eq!(val["codexSandboxModels"], json!([]));
    }
}
