//! Công tắc cài đặt hệ thống của máy chủ.

use crate::chat::AppState;
use crate::infra::{platform, tools};
use crate::local_auth::verify::ProxyActorContext;
use crate::screen::uinput_install::{
    inspect_uinput_status, install_with_sudo_password, run_sudo_bash, uninstall_with_sudo_password,
    SudoCommandError,
};
use crate::update::apply::{self, PasswordPlan};
use axum::{body::Bytes, extract::State, http::StatusCode, Extension, Json};
use serde::{Deserialize, Serialize};
use std::fmt;
use std::process::Command;
use std::sync::Mutex;

const NO_ETHERNET: &str =
    "Không tìm thấy kết nối mạng dây (Ethernet) đang hoạt động qua NetworkManager.";
const UNSUPPORTED_WOL: &str = "Không đọc được cấu hình Wake-on-LAN trên máy chủ này.";
const WOL_PROPERTY: &str = "802-3-ethernet.wake-on-lan";
const STATUS_ERROR: &str = "Không kiểm tra được trạng thái cài đặt hệ thống.";

// Xếp tuần tự các thao tác sudo và đọc mật khẩu để GET không ghi lại bản cũ
// trong lúc POST lưu/xóa mật khẩu qua dòng "Máy này".
static SUDO_SETTINGS_LOCK: Mutex<()> = Mutex::new(());

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SystemToggleItem {
    id: String,
    label: String,
    description: String,
    enabled: bool,
    supported: bool,
    requires_sudo: bool,
    state: String,
    detail: String,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SystemTogglesStatus {
    ok: bool,
    platform: String,
    has_saved_sudo_password: bool,
    needs_sudo_password: bool,
    items: Vec<SystemToggleItem>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SystemToggleRequest {
    id: String,
    enabled: bool,
    #[serde(default)]
    password: Option<String>,
    #[serde(default)]
    save_password: bool,
}

impl fmt::Debug for SystemToggleRequest {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SystemToggleRequest")
            .field("id", &self.id)
            .field("enabled", &self.enabled)
            .field("password", &"[REDACTED]")
            .field("save_password", &self.save_password)
            .finish()
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SystemToggleResponse {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    needs_password: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    password_kind: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
    status: SystemTogglesStatus,
}

fn enabled_state(enabled: bool) -> &'static str {
    if enabled {
        "enabled"
    } else {
        "disabled"
    }
}

fn parse_nmcli_active_ethernet(output: &str) -> Option<(String, String)> {
    output.lines().find_map(|line| {
        let mut fields = vec![String::new()];
        let mut chars = line.chars();
        while let Some(ch) = chars.next() {
            match ch {
                ':' => fields.push(String::new()),
                '\\' => fields.last_mut()?.push(chars.next()?),
                _ => fields.last_mut()?.push(ch),
            }
        }
        let [name, kind, device] = fields.try_into().ok()?;
        if name.is_empty() || device.is_empty() || device == "--" || kind != "802-3-ethernet" {
            return None;
        }
        Some((name, device))
    })
}

fn parse_nmcli_wol_enabled(output: &str) -> bool {
    output
        .split(|ch: char| ch.is_whitespace() || matches!(ch, '(' | ')' | ','))
        .any(|flag| flag == "magic")
}

fn parse_pmset_womp(output: &str) -> Option<bool> {
    match crate::wake::parse_macos_pmset_womp(output) {
        "enabled" => Some(true),
        "disabled" => Some(false),
        _ => None,
    }
}

fn read_tool_output(tool: &std::path::Path, args: &[&str]) -> Option<String> {
    let output = Command::new(tool)
        .env("LC_ALL", "C")
        .args(args)
        .output()
        .ok()?;
    output
        .status
        .success()
        .then(|| String::from_utf8_lossy(&output.stdout).into_owned())
}

fn active_ethernet(nmcli: &std::path::Path) -> Option<(String, String)> {
    read_tool_output(
        nmcli,
        &["-t", "-f", "NAME,TYPE,DEVICE", "con", "show", "--active"],
    )
    .and_then(|output| parse_nmcli_active_ethernet(&output))
}

fn read_wol_enabled() -> Result<bool, &'static str> {
    if platform::IS_LINUX {
        let nmcli = tools::locate_uncached("nmcli").ok_or(NO_ETHERNET)?;
        let (name, _) = active_ethernet(&nmcli).ok_or(NO_ETHERNET)?;
        return read_tool_output(&nmcli, &["-g", WOL_PROPERTY, "con", "show", "id", &name])
            .filter(|output| !output.trim().is_empty())
            .map(|output| parse_nmcli_wol_enabled(&output))
            .ok_or(UNSUPPORTED_WOL);
    }
    if platform::IS_MACOS {
        return tools::locate_uncached("pmset")
            .and_then(|pmset| read_tool_output(&pmset, &["-g"]))
            .and_then(|output| parse_pmset_womp(&output))
            .ok_or(UNSUPPORTED_WOL);
    }
    Err(UNSUPPORTED_WOL)
}

fn wol_item() -> SystemToggleItem {
    let result = read_wol_enabled();
    let enabled = result == Ok(true);
    let (state, detail) = match result {
        Ok(true) => ("enabled", "Máy chủ đã bật Wake-on-LAN."),
        Ok(false) => ("disabled", "Máy chủ đang tắt Wake-on-LAN."),
        Err(error) => ("unsupported", error),
    };
    SystemToggleItem {
        id: "wol".into(),
        label: "Đánh thức qua mạng (Wake-on-LAN)".into(),
        description: "Bật nhận gói magic packet để đánh thức máy chủ từ xa khi máy đang ngủ."
            .into(),
        enabled,
        supported: result.is_ok(),
        requires_sudo: true,
        state: state.into(),
        detail: detail.into(),
    }
}

fn collect_status(state: &AppState) -> SystemTogglesStatus {
    let (has_saved_sudo_password, needs_sudo_password) = {
        let _lock = SUDO_SETTINGS_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        (
            !apply::load_local_sudo_password().1.is_empty(),
            apply::needs_sudo_password(),
        )
    };
    let screen = state.screen.status();
    let detail = if screen.streaming {
        "Máy chủ đang chia sẻ màn hình.".into()
    } else if screen.starting {
        "Đang mở chia sẻ màn hình…".into()
    } else if !screen.error.is_empty() {
        screen.error
    } else {
        "Máy chủ đang tắt chia sẻ màn hình.".into()
    };
    let mut items = vec![SystemToggleItem {
        id: "screen_stream".into(),
        label: "Chia sẻ màn hình".into(),
        description: "Cho phép xem và điều khiển màn hình máy chủ từ xa.".into(),
        enabled: screen.streaming,
        supported: true,
        requires_sudo: false,
        state: enabled_state(screen.streaming).into(),
        detail,
    }];
    if platform::IS_LINUX {
        let u = inspect_uinput_status();
        items.push(SystemToggleItem {
            id: "uinput".into(),
            label: "Mở khóa màn hình từ xa (uinput)".into(),
            description:
                "Dịch vụ systemd muop-wake cho phép nhập mật khẩu mở khóa GNOME qua uinput.".into(),
            enabled: u.state == "ready",
            supported: u.supported,
            requires_sudo: true,
            state: u.state,
            detail: u.detail,
        });
    }
    if platform::IS_LINUX || platform::IS_MACOS {
        items.push(wol_item());
    }
    SystemTogglesStatus {
        ok: true,
        platform: platform::name().into(),
        has_saved_sudo_password,
        needs_sudo_password,
        items,
    }
}

async fn read_status(state: AppState) -> SystemTogglesStatus {
    tokio::task::spawn_blocking(move || collect_status(&state))
        .await
        .unwrap_or_else(|_| SystemTogglesStatus {
            ok: false,
            platform: platform::name().into(),
            has_saved_sudo_password: false,
            needs_sudo_password: false,
            items: Vec::new(),
        })
}

fn set_wol(password: &str, enabled: bool) -> Result<(), SudoCommandError> {
    use SudoCommandError::Failed;
    let tool = |name| {
        tools::locate_uncached(name)
            .ok_or_else(|| Failed(format!("Không tìm thấy công cụ {name}.")))
    };
    let path_str = |path: std::path::PathBuf| {
        path.into_os_string()
            .into_string()
            .map_err(|_| Failed("Đường dẫn công cụ không hợp lệ.".into()))
    };
    if platform::IS_LINUX {
        let nmcli = tool("nmcli")?;
        let (name, device) = active_ethernet(&nmcli).ok_or_else(|| Failed(NO_ETHERNET.into()))?;
        let nmcli = path_str(nmcli)?;
        let mode = if enabled { "magic" } else { "ignore" };
        return run_sudo_bash(
            password,
            r#""$1" con modify id "$2" 802-3-ethernet.wake-on-lan "$3" && "$1" con up id "$2" ifname "$4""#,
            &[&nmcli, &name, mode, &device],
        )
        .map(drop);
    }
    if platform::IS_MACOS {
        let pmset = path_str(tool("pmset")?)?;
        return run_sudo_bash(
            password,
            r#""$1" -a womp "$2""#,
            &[&pmset, if enabled { "1" } else { "0" }],
        )
        .map(drop);
    }
    Err(Failed(UNSUPPORTED_WOL.into()))
}

enum ToggleError {
    NeedsPassword(String),
    Failed(String),
}

fn set_with_sudo(req: SystemToggleRequest) -> Result<(), ToggleError> {
    let _lock = SUDO_SETTINGS_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let (host_id, saved_pw) = apply::load_local_sudo_password();
    let plan = apply::resolve_password_plan(
        req.password.as_deref(),
        req.save_password,
        &saved_pw,
        apply::needs_sudo_password(),
    );
    let PasswordPlan::Ready {
        password,
        save_to_db,
        used_saved,
    } = plan
    else {
        return Err(ToggleError::NeedsPassword(
            "Cần mật khẩu sudo để thay đổi cài đặt này.".into(),
        ));
    };
    let result = match (req.id.as_str(), req.enabled) {
        ("uinput", true) => install_with_sudo_password(&password),
        ("uinput", false) => uninstall_with_sudo_password(&password),
        _ => set_wol(&password, req.enabled),
    };
    match result {
        Ok(()) => {
            if save_to_db && !password.is_empty() {
                let _ = apply::save_local_sudo_password(host_id, &password);
            }
            Ok(())
        }
        Err(SudoCommandError::WrongPassword(message)) => {
            // Kế hoạch OTA cũng đánh dấu mật khẩu vừa nhập khi chọn lưu.
            if used_saved && password == saved_pw {
                apply::clear_local_sudo_password();
            }
            Err(ToggleError::NeedsPassword(message))
        }
        Err(SudoCommandError::Failed(message)) => Err(ToggleError::Failed(message)),
    }
}

pub async fn handle_get_system_toggles(
    State(state): State<AppState>,
) -> (StatusCode, Json<SystemTogglesStatus>) {
    let status = read_status(state).await;
    let code = if status.ok {
        StatusCode::OK
    } else {
        StatusCode::INTERNAL_SERVER_ERROR
    };
    (code, Json(status))
}

pub async fn handle_set_system_toggle(
    State(state): State<AppState>,
    actor: Option<Extension<ProxyActorContext>>,
    body: Bytes,
) -> (StatusCode, Json<SystemToggleResponse>) {
    let (mut code, result) = if actor.is_some_and(|Extension(ctx)| ctx.role == "viewer") {
        (
            StatusCode::FORBIDDEN,
            Err(ToggleError::Failed(
                "Vai trò viewer không được phép thay đổi cài đặt hệ thống.".into(),
            )),
        )
    } else {
        match serde_json::from_slice::<SystemToggleRequest>(&body) {
            Ok(req) => apply_toggle(&state, req).await,
            Err(_) => (
                StatusCode::BAD_REQUEST,
                Err(ToggleError::Failed("Dữ liệu JSON không hợp lệ.".into())),
            ),
        }
    };
    let status = read_status(state).await;
    let (needs_password, error) = match result {
        Ok(()) if status.ok => (None, None),
        Ok(()) => {
            code = StatusCode::INTERNAL_SERVER_ERROR;
            (None, Some(STATUS_ERROR.into()))
        }
        Err(ToggleError::NeedsPassword(message)) => (Some(true), Some(message)),
        Err(ToggleError::Failed(message)) => (None, Some(message)),
    };
    (
        code,
        Json(SystemToggleResponse {
            ok: error.is_none(),
            needs_password,
            password_kind: needs_password.map(|_| "sudo".into()),
            error,
            status,
        }),
    )
}

async fn apply_toggle(
    state: &AppState,
    req: SystemToggleRequest,
) -> (StatusCode, Result<(), ToggleError>) {
    match req.id.as_str() {
        "screen_stream" => {
            if !req.enabled {
                state.screen.stop().await;
                return (StatusCode::OK, Ok(()));
            }
            let screen = state.screen.status();
            if !screen.streaming && !screen.starting {
                state.screen.start().await;
            }
            let screen = state.screen.status();
            if !screen.streaming && !screen.starting {
                let message = if screen.error.is_empty() {
                    "Không bật được chia sẻ màn hình.".into()
                } else {
                    screen.error
                };
                return (StatusCode::OK, Err(ToggleError::Failed(message)));
            }
            (StatusCode::OK, Ok(()))
        }
        "uinput" | "wol" => match tokio::task::spawn_blocking(move || set_with_sudo(req)).await {
            Ok(result) => (StatusCode::OK, result),
            Err(_) => (
                StatusCode::INTERNAL_SERVER_ERROR,
                Err(ToggleError::Failed(
                    "Không thực thi được yêu cầu thay đổi cài đặt hệ thống.".into(),
                )),
            ),
        },
        _ => (
            StatusCode::BAD_REQUEST,
            Err(ToggleError::Failed("Mục cài đặt không hợp lệ.".into())),
        ),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::{
        body::{to_bytes, Body},
        http::{Method, Request},
    };
    use serde_json::{json, Value};
    use socketioxide::SocketIo;
    use tower::Service;

    #[test]
    fn parses_active_ethernet_and_nmcli_escapes() {
        let active = concat!(
            "Wi-Fi home:802-11-wireless:wlp3s0\n",
            "lo:loopback:lo\n",
            "Docker bridge:bridge:docker0\n",
            "Inactive:802-3-ethernet:\n",
            "Unavailable:802-3-ethernet:--\n",
            "Wired office:802-3-ethernet:enp1s0\n",
            "Other wired:802-3-ethernet:enp2s0\n",
        );
        assert_eq!(
            parse_nmcli_active_ethernet(active),
            Some(("Wired office".into(), "enp1s0".into()))
        );
        assert_eq!(
            parse_nmcli_active_ethernet(r"Wired\: floor \\ 1:802-3-ethernet:enp1s0"),
            Some((r"Wired: floor \ 1".into(), "enp1s0".into()))
        );
        assert_eq!(
            parse_nmcli_active_ethernet("Wi-Fi:802-11-wireless:wlan0\nlo:loopback:lo"),
            None
        );
        assert_eq!(
            parse_nmcli_active_ethernet("invalid:802-3-ethernet:eth0:"),
            None
        );
    }

    #[test]
    fn parses_nmcli_wol_flags() {
        for enabled in ["magic", "phy,magic\n", "64 (magic)", "66 (phy, magic)"] {
            assert!(parse_nmcli_wol_enabled(enabled), "{enabled}");
        }
        for disabled in ["ignore", "default", "0 (default)", "phy", "not-magic", ""] {
            assert!(!parse_nmcli_wol_enabled(disabled), "{disabled}");
        }
    }

    #[test]
    fn parses_pmset_womp_setting() {
        assert_eq!(
            parse_pmset_womp("Currently in use:\n    womp    1\n  sleep 0\n"),
            Some(true)
        );
        assert_eq!(parse_pmset_womp(" \twomp\t0 \r\n"), Some(false));
        assert_eq!(parse_pmset_womp("womp_extra 1\nsleep 0"), None);
        assert_eq!(parse_pmset_womp("womp 2"), None);
        assert_eq!(parse_pmset_womp("womp"), None);
    }

    #[test]
    fn request_deserializes_camel_case_and_redacts_password_in_debug() {
        let req: SystemToggleRequest = serde_json::from_value(json!({
            "id": "wol", "enabled": true, "password": "secret-test-password", "savePassword": true
        }))
        .unwrap();
        assert!(req.save_password);
        assert_eq!(req.password.as_deref(), Some("secret-test-password"));
        let debug = format!("{req:?}");
        assert!(debug.contains("[REDACTED]"));
        assert!(!debug.contains("secret-test-password"));

        let req: SystemToggleRequest =
            serde_json::from_value(json!({"id": "uinput", "enabled": false})).unwrap();
        assert!(!req.save_password);
        assert!(req.password.is_none());
    }

    async fn call(method: Method, body: &'static str) -> (StatusCode, Value) {
        let (_, io) = SocketIo::new_layer();
        let mut app = crate::api::router().with_state::<()>(AppState::new(io));
        let request = Request::builder()
            .uri("/api/server/system-toggles")
            .method(method)
            .header("content-type", "application/json")
            .body(Body::from(body))
            .unwrap();
        let response = app.call(request).await.unwrap();
        let code = response.status();
        let bytes = to_bytes(response.into_body(), 16 * 1024).await.unwrap();
        (code, serde_json::from_slice(&bytes).unwrap())
    }

    fn assert_status_contract(status: &Value) {
        assert_eq!(status["ok"], true);
        assert_eq!(status["platform"], platform::name());
        assert!(status["hasSavedSudoPassword"].is_boolean());
        assert!(status["needsSudoPassword"].is_boolean());
        assert!(status.get("has_saved_sudo_password").is_none());
        assert!(status.get("needs_sudo_password").is_none());

        let items = status["items"].as_array().unwrap();
        let ids: Vec<_> = items
            .iter()
            .map(|item| item["id"].as_str().unwrap())
            .collect();
        let expected: &[_] = match platform::name() {
            "linux" => &["screen_stream", "uinput", "wol"],
            "macos" => &["screen_stream", "wol"],
            _ => &["screen_stream"],
        };
        assert_eq!(ids, expected);
        assert_eq!(items[0]["enabled"], false);
        assert_eq!(items[0]["state"], "disabled");
        assert_eq!(items[0]["supported"], true);
        for (index, item) in items.iter().enumerate() {
            assert_eq!(item["requiresSudo"], index > 0);
            assert!(item.get("requires_sudo").is_none());
            assert!(item["supported"].is_boolean());
            assert!(item["enabled"].is_boolean());
            for name in ["label", "description", "state", "detail"] {
                assert!(!item[name].as_str().unwrap().is_empty());
            }
        }
    }

    #[tokio::test]
    async fn get_status_through_router_uses_camel_case() {
        let (code, body) = call(Method::GET, "").await;
        assert_eq!(code, StatusCode::OK);
        assert_status_contract(&body);
    }

    #[tokio::test]
    async fn set_rejects_invalid_json_with_status() {
        let (code, body) = call(Method::POST, "{broken-json").await;
        assert_eq!(code, StatusCode::BAD_REQUEST);
        assert_eq!(body["ok"], false);
        assert_eq!(body["error"], "Dữ liệu JSON không hợp lệ.");
        assert!(body.get("needsPassword").is_none());
        assert!(body.get("passwordKind").is_none());
        assert_status_contract(&body["status"]);
    }

    #[tokio::test]
    async fn set_rejects_unknown_toggle_with_status() {
        let (code, body) = call(Method::POST, r#"{"id":"missing","enabled":true}"#).await;
        assert_eq!(code, StatusCode::BAD_REQUEST);
        assert_eq!(body["ok"], false);
        assert_eq!(body["error"], "Mục cài đặt không hợp lệ.");
        assert_status_contract(&body["status"]);
    }

    #[tokio::test]
    async fn set_disables_screen_stream_without_sudo_password() {
        let (code, body) = call(Method::POST, r#"{"id":"screen_stream","enabled":false}"#).await;
        assert_eq!(code, StatusCode::OK);
        assert_eq!(body["ok"], true);
        assert!(body.get("error").is_none());
        assert!(body.get("needsPassword").is_none());
        assert_status_contract(&body["status"]);
    }

    #[test]
    fn password_prompt_serializes_camel_case() {
        let response = SystemToggleResponse {
            ok: false,
            needs_password: Some(true),
            password_kind: Some("sudo".into()),
            error: Some(apply::WRONG_PASSWORD_PHRASE.into()),
            status: SystemTogglesStatus {
                ok: true,
                platform: "linux".into(),
                has_saved_sudo_password: false,
                needs_sudo_password: true,
                items: vec![],
            },
        };
        let json = serde_json::to_value(response).unwrap();
        assert_eq!(json["needsPassword"], true);
        assert_eq!(json["passwordKind"], "sudo");
        assert!(json.get("needs_password").is_none());
        assert!(json.get("password_kind").is_none());
    }
}
