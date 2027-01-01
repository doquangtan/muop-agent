//! API cấu hình OpenCode. Chỉ truy vấn model mới cần khởi động serve.
use crate::{
    chat::AppState,
    infra::tools,
    opencode::{config as settings, process},
};
use axum::{
    body::Bytes,
    extract::{rejection::BytesRejection, State},
    http::StatusCode,
    Json,
};
use serde::Serialize;
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    path::PathBuf,
    process::Stdio,
    time::{Duration, Instant},
};
use tokio::{sync::Mutex, task::spawn_blocking};

type Error = (StatusCode, Json<Value>);
type Reply<T> = Result<Json<T>, Error>;

fn error(code: StatusCode, message: impl Into<String>) -> Error {
    (code, Json(json!({"error":message.into()})))
}
fn internal(_: tokio::task::JoinError) -> Error {
    error(
        StatusCode::INTERNAL_SERVER_ERROR,
        "Không xử lý được yêu cầu OpenCode",
    )
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Status {
    installed: bool,
    binary_path: Option<PathBuf>,
    version: Option<String>,
    server_running: bool,
    config_path: PathBuf,
    config_exists: bool,
}

pub async fn status() -> Reply<Status> {
    let mut info = spawn_blocking(|| {
        let binary_path = tools::resolve("opencode");
        let version = binary_path.as_ref().and_then(|bin| {
            let output = std::process::Command::new(bin)
                .arg("--version")
                .stdin(Stdio::null())
                .stderr(Stdio::null())
                .output()
                .ok()?;
            let text = std::str::from_utf8(&output.stdout).ok()?.trim();
            output.status.success().then(|| {
                text.trim_start_matches("opencode ")
                    .trim_start_matches('v')
                    .to_string()
            })
        });
        let config_path = settings::path()?;
        Ok::<_, String>(Status {
            installed: binary_path.is_some(),
            binary_path,
            version,
            server_running: false,
            config_exists: config_path.is_file(),
            config_path,
        })
    })
    .await
    .map_err(internal)?
    .map_err(|e| error(StatusCode::INTERNAL_SERVER_ERROR, e))?;
    info.server_running = process::running().await.is_some();
    Ok(Json(info))
}

pub async fn config() -> Reply<settings::View> {
    spawn_blocking(settings::read)
        .await
        .map_err(internal)?
        .map(Json)
        .map_err(|e| error(StatusCode::INTERNAL_SERVER_ERROR, e))
}

type Body = Result<Bytes, BytesRejection>;

async fn prepare(body: Body, save: bool) -> Result<settings::View, Error> {
    let bytes = body.map_err(|e| error(e.status(), "Không đọc được dữ liệu cấu hình"))?;
    spawn_blocking(move || settings::update(&settings::path()?, &bytes, save))
        .await
        .map_err(internal)?
        .map_err(|e| error(StatusCode::BAD_REQUEST, e))
}

pub async fn validate(body: Body) -> Reply<Value> {
    let view = prepare(body, false).await?;
    Ok(Json(
        json!({"ok":true,"valid":true,"errors":[],"warnings":view.warnings}),
    ))
}

pub async fn save(State(state): State<AppState>, body: Body) -> Reply<settings::View> {
    // Hoàn tất ghi, reload và thông báo cả khi kết nối HTTP đã đóng.
    tokio::spawn(async move {
        static WRITER: Mutex<()> = Mutex::const_new(());
        let _guard = WRITER.lock().await;
        let mut view = prepare(body, true).await?;
        if let Some(client) = process::running().await {
            if let Err(e) = client.post("/api/location/reload", &json!({})).await {
                view.warnings
                    .push(format!("Đã lưu nhưng chưa tải lại được cấu hình. {e}"));
            }
        }
        *MODELS.lock().await = None;
        if let Some(ns) = state.io.of("/") {
            let _ = ns.emit("opencode:config:update", &json!({}));
        }
        Ok(Json(view))
    })
    .await
    .map_err(internal)?
}

#[derive(Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Model {
    id: String,
    provider_id: String,
    model_id: String,
    name: String,
    provider: String,
}

static MODELS: Mutex<Option<(Instant, Vec<Model>)>> = Mutex::const_new(None);

fn catalog(models: &[Value], providers: &[Value]) -> Vec<Model> {
    let names: HashMap<_, _> = providers
        .iter()
        .filter_map(|p| Some((p["id"].as_str()?, p["name"].as_str()?)))
        .collect();
    models
        .iter()
        .filter_map(|m| {
            let pid = m["providerID"].as_str()?;
            let mid = m["modelID"].as_str()?;
            Some(Model {
                id: format!("opencode:{pid}/{mid}"),
                provider_id: pid.into(),
                model_id: mid.into(),
                name: m["name"].as_str().unwrap_or(mid).into(),
                provider: names.get(pid).copied().unwrap_or(pid).into(),
            })
        })
        .collect()
}

pub async fn models() -> Reply<Vec<Model>> {
    let mut cache = MODELS.lock().await;
    if let Some((at, models)) = cache.as_ref() {
        if at.elapsed() < Duration::from_secs(30) && process::running().await.is_some() {
            return Ok(Json(models.clone()));
        }
    }
    let client = process::shared()
        .await
        .map_err(|e| error(StatusCode::SERVICE_UNAVAILABLE, e))?;
    // Sau khởi động hoặc reload, các plugin nạp lần lượt. Kể cả danh
    // sách không rỗng cũng có thể còn thiếu provider vừa cập nhật.
    let mut entries = Vec::new();
    *cache = None;
    for delay in [0, 250, 500, 750, 1000, 1000] {
        if delay > 0 {
            tokio::time::sleep(Duration::from_millis(delay)).await;
        }
        let (models, providers) = tokio::try_join!(client.list_models(), client.list_providers())
            .map_err(|e| error(StatusCode::BAD_GATEWAY, e))?;
        let next = catalog(&models, &providers);
        if !next.is_empty() && entries == next {
            *cache = Some((Instant::now(), entries.clone()));
            break;
        }
        entries = next;
    }
    Ok(Json(entries))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn catalog_uses_provider_and_model_ids() {
        let items = catalog(
            &[json!({"id":"custom/a/b","providerID":"custom","modelID":"a/b","name":"Demo"})],
            &[json!({"id":"custom","name":"Local"})],
        );
        assert_eq!(items[0].id, "opencode:custom/a/b");
        assert_eq!(items[0].provider, "Local");
    }
}
