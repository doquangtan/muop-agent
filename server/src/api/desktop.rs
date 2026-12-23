//! Điều khiển desktop qua REST cho MCP và ứng dụng Flutter.

use crate::chat::AppState;
use crate::desktop::{self, accessibility, ledger, policy, shell, types::*};
#[cfg(not(target_os = "macos"))]
use crate::infra::tools;
use crate::local_auth::verify::ProxyActorContext;
use axum::{
    extract::{rejection::QueryRejection, FromRequest, Query, Request, State},
    http::{Method, StatusCode},
    middleware::{self, Next},
    response::{IntoResponse, Response},
    routing::{get, post},
    Json, Router,
};
use serde::{de::DeserializeOwned, Deserialize, Serialize};
use serde_json::{json, Value};
use std::{future::Future, time::Duration};
use tokio::{task::spawn_blocking, time::timeout};

const LIMIT: Duration = Duration::from_secs(12);
const UNSUPPORTED: &str = "Điều khiển desktop chưa hỗ trợ trên hệ điều hành này";

pub(super) fn router() -> Router<AppState> {
    Router::new()
        .route("/status", get(status))
        .route("/a11y/enable", post(enable_a11y))
        .route("/apps", get(apps))
        .route("/tree", post(tree))
        .route("/find", post(find))
        .route("/act", post(act))
        .route("/text", post(text))
        .route("/launch", post(launch))
        .route("/open", post(open))
        .route("/notify", post(notify))
        .route("/dialog", post(dialog))
        .route("/media", post(media))
        .route("/policy", get(get_policy).post(set_policy))
        .route_layer(middleware::from_fn(guard))
}

fn error(message: &str) -> Json<Value> {
    Json(json!({"ok": false, "error": message}))
}

pub(super) const VIEWER_ERROR: &str = "Vai trò viewer không được phép điều khiển desktop.";

fn check_access(req: &Request, supported: bool) -> Option<Response> {
    if req.method() != Method::GET
        && req
            .extensions()
            .get::<ProxyActorContext>()
            .is_some_and(|ctx| ctx.role == "viewer")
    {
        return Some((StatusCode::FORBIDDEN, error(VIEWER_ERROR)).into_response());
    }
    (!supported).then(|| error(UNSUPPORTED).into_response())
}

async fn guard(req: Request, next: Next) -> Response {
    if let Some(response) = check_access(&req, desktop::supported()) {
        return response;
    }
    next.run(req).await
}

/// Không phản chiếu nội dung đầu vào khi serde từ chối dữ liệu.
struct Input<T>(T);

#[axum::async_trait]
impl<S: Send + Sync, T: DeserializeOwned> FromRequest<S> for Input<T> {
    type Rejection = Json<Value>;

    async fn from_request(req: Request, state: &S) -> Result<Self, Self::Rejection> {
        Json::<T>::from_request(req, state)
            .await
            .map(|Json(body)| Input(body))
            .map_err(|_| error("Dữ liệu JSON thiếu trường hoặc không hợp lệ"))
    }
}

/// Một hạn chờ cho toàn bộ thao tác, kể cả khi phải gọi D-Bus nhiều lần.
async fn run<T: Serialize>(
    limit: Duration,
    work: impl Future<Output = Result<T, String>>,
) -> Json<Value> {
    match timeout(limit, work).await {
        Err(_) => error("Quá thời gian chờ thao tác desktop"),
        Ok(Err(message)) => error(&message),
        Ok(Ok(result)) => {
            let mut body = json!(result);
            body["ok"] = json!(true);
            Json(body)
        }
    }
}

#[cfg(any(not(target_os = "macos"), test))]
fn capabilities(has_tool: impl Fn(&str) -> bool, atspi: bool, mpris: bool) -> Vec<String> {
    let mut names: Vec<_> = ["zenity", "gio", "notify-send"]
        .into_iter()
        .filter(|name| has_tool(name))
        .map(String::from)
        .collect();
    if atspi {
        names.push("atspi".into());
    }
    if mpris {
        names.push("mpris".into());
    }
    names
}

async fn status() -> Json<Value> {
    run(LIMIT, async {
        #[cfg(target_os = "macos")]
        {
            let a11y_enabled = accessibility::a11y_enabled().await?;
            return Ok(DesktopStatus {
                ok: true,
                supported: true,
                session: desktop::session_kind().into(),
                a11y_enabled,
                capabilities: vec!["axui".into()],
                pointer_events_last_10_min: ledger::recent_count(Duration::from_secs(600)),
                pointer_policy: policy::current().await?,
                hints: if a11y_enabled {
                    vec!["Chọn một ứng dụng có cửa sổ. Các nút và ô chữ tùy vào hỗ trợ trợ năng của ứng dụng.".into()]
                } else {
                    vec![crate::screen::mac_input::ACCESSIBILITY_MSG.into()]
                },
            });
        }

        #[cfg(not(target_os = "macos"))]
        {
        // Trợ năng có thể đang tắt dù dịch vụ AT-SPI có mặt.
        let (a11y, media) = tokio::join!(accessibility::a11y_enabled(), shell::media(None, "list"));
        let has_atspi = a11y.is_ok();
        let has_player = media
            .as_ref()
            .ok()
            .and_then(|v| v["players"].as_array())
            .is_some_and(|players| !players.is_empty());
        let (capabilities, pointer_policy) = spawn_blocking(move || {
            let caps = capabilities(|name| tools::resolve(name).is_some(), has_atspi, has_player);
            (caps, policy::get())
        })
        .await
        .map_err(|_| "Không đọc được cấu hình desktop")?;

        let session = desktop::session_kind();
        let mut hints = Vec::new();
        if has_atspi {
            hints.push(
                "Nếu cây rỗng, gọi desk_status với enableA11y=true rồi mở lại ứng dụng.".into(),
            );
        } else {
            hints.push(
                "Không truy cập được AT-SPI. Hãy kiểm tra dịch vụ trợ năng của phiên desktop."
                    .into(),
            );
        }
        if session == "wayland" {
            hints.push(
                "Trên Wayland, bounds có thể tính theo cửa sổ. Kiểm tra bounds.space.".into(),
            );
        }
        Ok(DesktopStatus {
            ok: true,
            supported: true,
            session: session.into(),
            a11y_enabled: a11y.unwrap_or(false),
            capabilities,
            pointer_events_last_10_min: ledger::recent_count(Duration::from_secs(600)),
            pointer_policy,
            hints,
        })
        }
    })
    .await
}

async fn enable_a11y() -> Json<Value> {
    run(LIMIT, async {
        Ok(json!({"a11yEnabled": accessibility::enable_a11y().await?}))
    })
    .await
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AppsQuery {
    #[serde(default)]
    only_with_windows: bool,
}

async fn apps(query: Result<Query<AppsQuery>, QueryRejection>) -> Json<Value> {
    let Ok(Query(q)) = query else {
        return error("onlyWithWindows phải là true hoặc false");
    };
    run(LIMIT, async {
        Ok(json!({"apps": accessibility::list_apps_filtered(q.only_with_windows).await?}))
    })
    .await
}

async fn tree(Input(req): Input<TreeRequest>) -> Json<Value> {
    run(LIMIT, async {
        let mut result = accessibility::tree(req).await?;
        shorten_nodes(&mut result.nodes);
        Ok(result)
    })
    .await
}

async fn find(Input(req): Input<FindRequest>) -> Json<Value> {
    run(LIMIT, async {
        let mut nodes = accessibility::find(req).await?;
        shorten_nodes(&mut nodes);
        Ok(json!({"nodes": nodes}))
    })
    .await
}

async fn act(Input(req): Input<ActRequest>) -> Json<Value> {
    tracing::info!("REST POST /api/desktop/act");
    run(LIMIT, accessibility::act(req)).await
}

async fn text(Input(req): Input<TextRequest>) -> Json<Value> {
    if req.op != TextOp::Get {
        tracing::info!(op = ?req.op, "REST POST /api/desktop/text");
    }
    run(LIMIT, accessibility::text(req)).await
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct LaunchRequest {
    app: String,
    args: Option<Vec<String>>,
}

async fn launch(Input(req): Input<LaunchRequest>) -> Json<Value> {
    tracing::info!("REST POST /api/desktop/launch");
    run(
        LIMIT,
        shell::launch(&req.app, req.args.as_deref().unwrap_or_default()),
    )
    .await
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct OpenRequest {
    target: String,
}

async fn open(Input(req): Input<OpenRequest>) -> Json<Value> {
    tracing::info!("REST POST /api/desktop/open");
    run(LIMIT, async {
        shell::open(&req.target).await?;
        Ok(json!({}))
    })
    .await
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct NotifyRequest {
    title: String,
    body: Option<String>,
    urgency: Option<String>,
}

async fn notify(Input(req): Input<NotifyRequest>) -> Json<Value> {
    run(LIMIT, async {
        let id = shell::notify(
            &req.title,
            req.body.as_deref().unwrap_or_default(),
            req.urgency.as_deref().unwrap_or("normal"),
        )
        .await?;
        Ok(json!({"id": id}))
    })
    .await
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DialogRequest {
    kind: Option<String>,
    title: Option<String>,
    text: String,
    default: Option<String>,
    options: Option<Vec<String>>,
    timeout_secs: Option<u64>,
}

async fn dialog(Input(req): Input<DialogRequest>) -> Json<Value> {
    let secs = req.timeout_secs.unwrap_or(60);
    if !(1..=120).contains(&secs) {
        return error("timeoutSecs phải từ 1 đến 120 giây");
    }
    run(
        Duration::from_secs(secs + 5),
        shell::dialog(
            req.kind.as_deref().unwrap_or("question"),
            req.title.as_deref().unwrap_or("Mướp Agent"),
            &req.text,
            req.default.as_deref(),
            req.options.as_deref().unwrap_or_default(),
            secs,
        ),
    )
    .await
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MediaRequest {
    player: Option<String>,
    op: String,
}

async fn media(Input(req): Input<MediaRequest>) -> Json<Value> {
    run(LIMIT, shell::media(req.player.as_deref(), &req.op)).await
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PolicyRequest {
    policy: policy::PointerPolicy,
}

async fn get_policy() -> Json<Value> {
    run(LIMIT, async {
        Ok(json!({"policy": policy::current().await?}))
    })
    .await
}

pub(crate) fn policy_payload(policy: policy::PointerPolicy) -> Value {
    json!({
        "policy": policy,
        "pointerEventsLast10Min": ledger::recent_count(Duration::from_secs(600)),
    })
}

async fn set_policy(
    State(state): State<AppState>,
    Input(req): Input<PolicyRequest>,
) -> Json<Value> {
    // Giữ đúng thứ tự lưu, thu hồi và phát sự kiện khi nhiều máy cùng đổi chính sách.
    static UPDATE: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
    run(LIMIT, async {
        let _update = UPDATE.lock().await;
        if !spawn_blocking(move || policy::set(req.policy))
            .await
            .unwrap_or(false)
        {
            return Err("Không lưu được chính sách con trỏ".into());
        }
        if let Some(ns) = state.io.of("/") {
            let _ = ns.emit("desktop:policy", &policy_payload(req.policy));
        }
        Ok(json!({"policy": req.policy}))
    })
    .await
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::{to_bytes, Body};
    use axum::extract::ConnectInfo;
    use std::net::SocketAddr;
    use tower::Service;

    #[test]
    fn capabilities_reflect_tools_and_bus_probes() {
        assert!(capabilities(|_| false, false, false).is_empty());
        assert_eq!(capabilities(|s| s == "gio", true, false), ["gio", "atspi"]);
        assert_eq!(
            capabilities(|s| s != "gio", false, true),
            ["zenity", "notify-send", "mpris"]
        );
    }

    #[test]
    fn business_error_is_json_with_http_200() {
        let body = error("Không có ứng dụng");
        assert_eq!(body.0, json!({"ok": false, "error": "Không có ứng dụng"}));
        assert_eq!(body.into_response().status(), StatusCode::OK);
    }

    #[tokio::test]
    async fn propagates_backend_errors_and_limits_pending_operations() {
        let failure = run::<Value>(LIMIT, async { Err("Lỗi bus".into()) }).await;
        assert_eq!(failure.0, error("Lỗi bus").0);
        let expired = run::<Value>(Duration::from_millis(1), std::future::pending()).await;
        assert_eq!(expired.0["ok"], false);
        assert!(expired.0["error"]
            .as_str()
            .unwrap()
            .contains("Quá thời gian"));
    }

    async fn request(
        method: &str,
        path: &str,
        peer: &str,
        body: &str,
        viewer: bool,
    ) -> (StatusCode, Value) {
        let mut req = Request::builder()
            .uri(format!("/api/desktop/{path}"))
            .method(method)
            .extension(ConnectInfo(peer.parse::<SocketAddr>().unwrap()))
            .header("content-type", "application/json")
            .body(Body::from(body.to_owned()))
            .unwrap();
        if viewer {
            req.extensions_mut().insert(ProxyActorContext {
                via_proxy: true,
                role: "viewer".into(),
                device_id: "test".into(),
            });
        }
        let (_, io) = socketioxide::SocketIo::new_layer();
        let mut app = crate::api::router().with_state::<()>(AppState::new(io));
        let res = app.call(req).await.unwrap();
        let status = res.status();
        let bytes = to_bytes(res.into_body(), 65536).await.unwrap();
        (status, serde_json::from_slice(&bytes).unwrap())
    }

    #[tokio::test]
    async fn viewer_can_read_but_cannot_control_desktop() {
        let peer = "127.0.0.1:42";
        for path in "a11y/enable tree find act text launch open notify dialog media policy"
            .split_whitespace()
        {
            let (status, body) = request("POST", path, peer, "{", true).await;
            assert_eq!(status, StatusCode::FORBIDDEN, "{path}");
            assert_eq!(body, error(VIEWER_ERROR).0);
        }
        for path in ["status", "apps", "policy"] {
            let (status, body) = request("GET", path, peer, "", true).await;
            assert_eq!(status, StatusCode::OK, "{path}");
            assert_ne!(body, error(VIEWER_ERROR).0);
        }
    }

    #[tokio::test]
    async fn lan_peer_can_reach_desktop_handlers() {
        let (status, body) = request("POST", "act", "192.168.0.1:42", "{", false).await;
        assert_eq!(status, StatusCode::OK);
        if desktop::supported() {
            assert_eq!(body, error("Dữ liệu JSON thiếu trường hoặc không hợp lệ").0);
        } else {
            assert_eq!(body, error(UNSUPPORTED).0);
        }
    }

    #[tokio::test]
    async fn unsupported_desktop_has_vietnamese_error() {
        let res = check_access(&Request::new(Body::empty()), false).unwrap();
        assert_eq!(res.status(), StatusCode::OK);
        let bytes = to_bytes(res.into_body(), 1024).await.unwrap();
        assert_eq!(
            serde_json::from_slice::<Value>(&bytes).unwrap(),
            json!({"ok": false, "error": "Điều khiển desktop chưa hỗ trợ trên hệ điều hành này"})
        );
    }

    #[tokio::test]
    async fn local_invalid_policy_never_changes_settings() {
        let (status, body) = request(
            "POST",
            "policy",
            "[::ffff:127.0.0.1]:42",
            r#"{"policy":"other"}"#,
            false,
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(body["ok"], false);
        if desktop::supported() {
            assert_ne!(body["error"], UNSUPPORTED);
        } else {
            assert_eq!(body, error(UNSUPPORTED).0);
        }
    }

    #[tokio::test]
    #[ignore = "Cần HOME và DB thử nghiệm riêng với MUOP_ISOLATED=1"]
    async fn isolated_status_and_policy() {
        use crate::infra::isolation;
        assert!(isolation::is_isolated());
        isolation::validate().unwrap();
        let peer = "127.0.0.1:42";
        let (code, saved) = request("POST", "policy", peer, r#"{"policy":"deny"}"#, false).await;
        assert_eq!(code, StatusCode::OK);
        let (_, policy) = request("GET", "policy", peer, "", false).await;
        assert_eq!(saved, policy);
        ledger::record_pointer("Kiểm thử", "screen_click");
        let (code, body) = request("GET", "status", peer, "", false).await;
        assert_eq!(code, StatusCode::OK);
        if !desktop::supported() {
            assert_eq!(policy, error(UNSUPPORTED).0);
            assert_eq!(body, error(UNSUPPORTED).0);
            return;
        }
        assert_eq!(policy, json!({"ok": true, "policy": "deny"}));
        let status: DesktopStatus = serde_json::from_value(body).unwrap();
        assert!(status.ok && status.supported);
        assert_eq!(status.pointer_policy, policy::PointerPolicy::Deny);
        assert!(status.pointer_events_last_10_min >= 1);
        for tool in ["zenity", "gio", "notify-send"] {
            assert_eq!(
                status.capabilities.iter().any(|s| s == tool),
                tools::resolve(tool).is_some()
            );
        }
    }
}
