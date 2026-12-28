//! Trạng thái, cấu hình, lựa chọn gói và núm cô lập cho dịch vụ cập nhật OTA.

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Duration;

use serde::{Deserialize, Serialize};

use crate::infra::app_version::app_version;
use crate::infra::{platform, store};
use crate::update::manifest::{asset_key, Asset, Manifest};

pub const SETTING_STATE: &str = "update.state";
pub const SETTING_AUTO_CHECK: &str = "update.auto_check";

pub const ERR_UNCONFIGURED_URL: &str = "Chưa cấu hình địa chỉ cập nhật";
pub const ERR_NO_COMPONENTS: &str =
    "Không phát hiện thành phần muop-agent nào được cài đặt bằng gói hệ thống trên máy này.";

pub const DEFAULT_INITIAL_CHECK_DELAY_SECS: u64 = 60;
pub const DEFAULT_CHECK_INTERVAL_SECS: u64 = 6 * 3600;

/// Giai đoạn trong máy trạng thái cập nhật OTA.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum UpdatePhase {
    #[default]
    Idle,
    Checking,
    Available,
    Downloading,
    Ready,
    Installing,
    Restarting,
    Failed,
}

/// Các thành phần đã cài đặt thật trên máy hiện tại.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct InstalledComponents {
    pub server: bool,
    pub ui: bool,
}

impl InstalledComponents {
    pub fn any(self) -> bool {
        self.server || self.ui
    }

    pub fn as_csv(self) -> String {
        match (self.server, self.ui) {
            (true, true) => "server,ui".to_string(),
            (true, false) => "server".to_string(),
            (false, true) => "ui".to_string(),
            (false, false) => String::new(),
        }
    }

    pub fn parse_csv(raw: &str) -> Self {
        let mut server = false;
        let mut ui = false;
        for part in raw.split(',') {
            match part.trim().to_ascii_lowercase().as_str() {
                "server" => server = true,
                "ui" => ui = true,
                _ => {}
            }
        }
        Self { server, ui }
    }
}

/// Tiến độ tải (chỉ giữ ở RAM, không ghi DB).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DownloadProgress {
    pub downloaded_bytes: u64,
    pub total_bytes: u64,
}

/// Cấu hình địa chỉ máy chủ cập nhật và tự động kiểm tra.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateConfig {
    pub url: String,
    pub auto_check: bool,
}

impl Default for UpdateConfig {
    fn default() -> Self {
        Self {
            url: default_update_url(),
            auto_check: true,
        }
    }
}

/// Thông tin một gói đã tải xong và xác minh SHA-256.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DownloadedAsset {
    pub key: String,
    pub file: String,
    pub size: u64,
    pub sha256: String,
}

/// Dữ liệu lưu bền vững trong `app_settings` (khóa `update.state`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct PersistedUpdateState {
    #[serde(default)]
    pub state: UpdatePhase,
    #[serde(default)]
    pub latest_version: Option<String>,
    #[serde(default)]
    pub notes: String,
    #[serde(default)]
    pub published_at: Option<String>,
    #[serde(default)]
    pub mandatory: bool,
    #[serde(default)]
    pub checked_at: Option<String>,
    #[serde(default)]
    pub error: Option<String>,
    #[serde(default)]
    pub manifest: Option<Manifest>,
    #[serde(default)]
    pub downloaded_version: Option<String>,
    #[serde(default)]
    pub downloaded_assets: Vec<DownloadedAsset>,
    #[serde(default)]
    pub apply_target_version: Option<String>,
    #[serde(default)]
    pub apply_result_file: Option<String>,
    #[serde(default)]
    pub apply_used_saved_password: bool,
}

/// Bản phát hành mới nhất cho app di động (Android/iOS), tách khỏi pha cập nhật của server + UI:
/// luôn lấy từ manifest đã xác minh, không phụ thuộc phiên bản máy chủ đang chạy.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MobileRelease {
    pub latest_version: Option<String>,
    pub published_at: Option<String>,
    pub notes: String,
    pub apk_url: Option<String>,
}

/// Dựng [`MobileRelease`] từ manifest đã lưu (rỗng khi chưa kiểm tra lần nào).
pub fn build_mobile_release(base_url: &str, manifest: Option<&Manifest>) -> MobileRelease {
    let Some(m) = manifest else {
        return MobileRelease::default();
    };
    MobileRelease {
        latest_version: Some(m.version.clone()),
        published_at: (!m.published_at.trim().is_empty())
            .then(|| m.published_at.trim().to_string()),
        notes: m.notes.clone(),
        apk_url: build_apk_url(base_url, Some(m)),
    }
}

/// Bản phát hành mới nhất cho ứng dụng trên THIẾT BỊ ĐANG KẾT NỐI (Android, iOS, Linux, macOS), tách khỏi
/// pha cập nhật của server + giao diện của máy chủ: luôn lấy từ manifest đã xác minh, không phụ thuộc
/// phiên bản máy chủ. Máy chỉ cài client (không có server tại chỗ) dùng các đường tải này để tự cập nhật.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ClientRelease {
    pub latest_version: Option<String>,
    pub published_at: Option<String>,
    pub notes: String,
    pub apk_url: Option<String>,
    pub linux_ui_url: Option<String>,
    pub macos_pkg_url: Option<String>,
}

/// URL tải một gói trong manifest: `<base>/assets/downloads/<file>`.
fn build_asset_url(base_url: &str, manifest: &Manifest, key: &str) -> Option<String> {
    let trimmed = base_url.trim().trim_end_matches('/');
    if trimmed.is_empty() {
        return None;
    }
    let asset = manifest.assets.get(key)?;
    Some(format!("{trimmed}/assets/downloads/{}", asset.file))
}

/// Dựng [`ClientRelease`] từ manifest đã lưu (rỗng khi chưa kiểm tra lần nào).
pub fn build_client_release(base_url: &str, manifest: Option<&Manifest>) -> ClientRelease {
    let Some(m) = manifest else {
        return ClientRelease::default();
    };
    ClientRelease {
        latest_version: Some(m.version.clone()),
        published_at: (!m.published_at.trim().is_empty())
            .then(|| m.published_at.trim().to_string()),
        notes: m.notes.clone(),
        apk_url: build_asset_url(base_url, m, "android-apk"),
        linux_ui_url: build_asset_url(base_url, m, "linux-amd64-ui"),
        macos_pkg_url: build_asset_url(base_url, m, "macos-arm64-pkg"),
    }
}

/// Đối tượng trạng thái OTA dùng chung cho REST và socket `update:status` (camelCase).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UpdateStatus {
    pub ok: bool,
    pub current_version: String,
    pub platform: String,
    pub components: InstalledComponents,
    pub state: UpdatePhase,
    pub latest_version: Option<String>,
    pub notes: String,
    pub published_at: Option<String>,
    pub mandatory: bool,
    pub checked_at: Option<String>,
    pub progress: Option<DownloadProgress>,
    pub error: Option<String>,
    pub blocked_reason: Option<String>,
    pub apk_url: Option<String>,
    pub install_command: Option<String>,
    /// Bản phát hành cho app di động, độc lập với `state`/`latestVersion` của nhóm server + UI.
    #[serde(default)]
    pub mobile: MobileRelease,
    /// Bản phát hành cho ứng dụng trên thiết bị đang kết nối (mọi nền tảng), độc lập với máy chủ.
    #[serde(default)]
    pub client: ClientRelease,
    pub config: UpdateConfig,
}

/// Các núm thử nghiệm chỉ có hiệu lực khi `MUOP_ISOLATED=1`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UpdateKnobs {
    pub isolated: bool,
    pub apply_script: Option<PathBuf>,
    pub fake_version: Option<String>,
    pub fake_components: Option<InstalledComponents>,
    pub check_secs: Option<u64>,
}

impl UpdateKnobs {
    pub fn from_env() -> Self {
        Self::read(|k| std::env::var(k).ok())
    }

    pub fn read(env_lookup: impl Fn(&str) -> Option<String>) -> Self {
        let isolated = env_lookup("MUOP_ISOLATED").as_deref() == Some("1");
        if !isolated {
            return Self {
                isolated: false,
                apply_script: None,
                fake_version: None,
                fake_components: None,
                check_secs: None,
            };
        }
        let apply_script = env_lookup("MUOP_UPDATE_APPLY_SCRIPT")
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .map(PathBuf::from);
        let fake_version = env_lookup("MUOP_UPDATE_FAKE_VERSION")
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let fake_components = env_lookup("MUOP_UPDATE_FAKE_COMPONENTS")
            .map(|raw| InstalledComponents::parse_csv(&raw));
        let check_secs = env_lookup("MUOP_UPDATE_CHECK_SECS")
            .and_then(|s| s.trim().parse::<u64>().ok())
            .filter(|&v| (1..=86_400).contains(&v));

        Self {
            isolated: true,
            apply_script,
            fake_version,
            fake_components,
            check_secs,
        }
    }

    pub fn current_version(&self) -> String {
        self.fake_version
            .clone()
            .unwrap_or_else(|| app_version().to_string())
    }

    pub fn initial_check_delay(&self) -> Duration {
        Duration::from_secs(self.check_secs.unwrap_or(DEFAULT_INITIAL_CHECK_DELAY_SECS))
    }

    pub fn check_interval(&self) -> Duration {
        Duration::from_secs(self.check_secs.unwrap_or(DEFAULT_CHECK_INTERVAL_SECS))
    }
}

/// Địa chỉ máy chủ cập nhật mặc định của bản build.
pub const DEFAULT_UPDATE_URL: &str = "https://agents.muop.vn";

/// Địa chỉ cập nhật CỐ ĐỊNH theo bản build: luôn là `https://agents.muop.vn`, chỉ đổi khi
/// biên dịch với biến môi trường `MUOP_UPDATE_URL`. Người dùng không sửa được trong app.
pub const BUILD_UPDATE_URL: &str = match option_env!("MUOP_UPDATE_URL") {
    Some(v) if !v.is_empty() => v,
    _ => DEFAULT_UPDATE_URL,
};

/// Địa chỉ cập nhật đang dùng (đã chuẩn hóa). Không đọc từ DB.
pub fn default_update_url() -> String {
    validate_and_normalize_url(BUILD_UPDATE_URL).unwrap_or_else(|_| DEFAULT_UPDATE_URL.to_string())
}

/// Kiểm tra và chuẩn hóa URL cập nhật: cho phép rỗng (xóa cấu hình) hoặc `http://` / `https://`,
/// bỏ dấu `/` cuối và từ chối ký tự điều khiển / ký tự shell nguy hiểm.
pub fn validate_and_normalize_url(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(String::new());
    }
    let lower = trimmed.to_ascii_lowercase();
    let rest = if let Some(r) = lower.strip_prefix("https://") {
        &trimmed["https://".len()..]
            .get(..r.len())
            .unwrap_or(&trimmed["https://".len()..])
    } else if let Some(r) = lower.strip_prefix("http://") {
        &trimmed["http://".len()..]
            .get(..r.len())
            .unwrap_or(&trimmed["http://".len()..])
    } else {
        return Err("Địa chỉ cập nhật phải bắt đầu bằng http:// hoặc https://.".to_string());
    };
    if rest.is_empty() || rest.starts_with('/') {
        return Err("Địa chỉ cập nhật thiếu tên máy chủ hợp lệ.".to_string());
    }
    if trimmed.chars().any(|c| {
        c.is_whitespace()
            || c.is_control()
            || matches!(c, '\'' | '"' | '`' | '$' | ';' | '|' | '&' | '<' | '>')
    }) {
        return Err("Địa chỉ cập nhật chứa ký tự không hợp lệ.".to_string());
    }
    let normalized = trimmed.trim_end_matches('/');
    // Đảm bảo sau khi bỏ `/` cuối vẫn còn host (tránh trường hợp "https:///")
    let after_scheme = normalized
        .split_once("://")
        .map(|(_, r)| r)
        .unwrap_or_default();
    if after_scheme.is_empty() {
        return Err("Địa chỉ cập nhật thiếu tên máy chủ hợp lệ.".to_string());
    }
    Ok(normalized.to_string())
}

/// Đọc cấu hình cập nhật: URL luôn lấy từ bản build (không đọc DB); `autoCheck` lưu trong `app_settings`.
pub fn load_config() -> UpdateConfig {
    let url = default_update_url();
    let auto_check = match store::get_app_setting(SETTING_AUTO_CHECK) {
        Some(v) => !matches!(v.trim().to_ascii_lowercase().as_str(), "0" | "false" | "no"),
        None => true,
    };
    UpdateConfig { url, auto_check }
}

/// Lưu cấu hình cập nhật vào `app_settings`.
pub fn save_config(cfg: &UpdateConfig) -> Result<(), String> {
    if !store::set_app_setting(SETTING_AUTO_CHECK, if cfg.auto_check { "1" } else { "0" }) {
        return Err("Không lưu được tùy chọn tự động kiểm tra vào cơ sở dữ liệu.".to_string());
    }
    Ok(())
}

/// Đọc trạng thái cập nhật bền vững từ `app_settings`.
pub fn load_persisted_state() -> PersistedUpdateState {
    store::get_app_setting(SETTING_STATE)
        .and_then(|raw| serde_json::from_str::<PersistedUpdateState>(&raw).ok())
        .unwrap_or_default()
}

/// Ghi trạng thái cập nhật bền vững vào `app_settings`.
pub fn save_persisted_state(state: &PersistedUpdateState) {
    if let Ok(json) = serde_json::to_string(state) {
        let _ = store::set_app_setting(SETTING_STATE, &json);
    }
}

/// Dò các thành phần đã cài thật trên máy.
/// Trong chế độ cô lập KHÔNG gọi `dpkg-query`/`pkgutil` thật: dùng `MUOP_UPDATE_FAKE_COMPONENTS`
/// (mặc định `server=true, ui=false` nếu không đặt biến).
pub fn detect_installed_components(knobs: &UpdateKnobs) -> InstalledComponents {
    if knobs.isolated {
        return knobs.fake_components.unwrap_or(InstalledComponents {
            server: true,
            ui: false,
        });
    }
    match platform::name() {
        "linux" => InstalledComponents {
            server: dpkg_installed("muop-agent-server"),
            ui: dpkg_installed("muop-agent-ui"),
        },
        "macos" => InstalledComponents {
            server: pkgutil_installed("vn.muop.agents.server"),
            ui: pkgutil_installed("vn.muop.agents.ui"),
        },
        _ => InstalledComponents::default(),
    }
}

pub fn is_dpkg_status_installed(raw: &str) -> bool {
    let status = raw.trim();
    matches!(
        status,
        "install ok installed"
            | "install ok half-configured"
            | "install ok triggers-pending"
            | "install ok triggers-awaited"
    )
}

fn dpkg_installed(pkg: &str) -> bool {
    Command::new("dpkg-query")
        .args(["-W", "-f=${Status}", pkg])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()
        .filter(|out| out.status.success())
        .is_some_and(|out| is_dpkg_status_installed(&String::from_utf8_lossy(&out.stdout)))
}

fn pkgutil_installed(pkg_id: &str) -> bool {
    Command::new("pkgutil")
        .args(["--pkg-info", pkg_id])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
}

/// Chọn các gói bắt buộc từ manifest dựa trên nền tảng và thành phần đã cài trên máy.
pub fn select_required_assets(
    platform_name: &str,
    components: InstalledComponents,
    manifest: &Manifest,
) -> Result<Vec<(String, Asset)>, String> {
    if !components.any() {
        return Err(ERR_NO_COMPONENTS.to_string());
    }
    match platform_name {
        "linux" => {
            let mut out = Vec::new();
            if components.server {
                let key = asset_key("linux", "server").unwrap();
                let asset = manifest.assets.get(key).cloned().ok_or_else(|| {
                    format!("Bản phát hành không có gói máy chủ cho Linux ({key}).")
                })?;
                out.push((key.to_string(), asset));
            }
            if components.ui {
                let key = asset_key("linux", "ui").unwrap();
                let asset = manifest.assets.get(key).cloned().ok_or_else(|| {
                    format!("Bản phát hành không có gói giao diện cho Linux ({key}).")
                })?;
                out.push((key.to_string(), asset));
            }
            Ok(out)
        }
        "macos" => {
            let key = asset_key("macos", "pkg").unwrap();
            let asset =
                manifest.assets.get(key).cloned().ok_or_else(|| {
                    format!("Bản phát hành không có gói cài đặt cho macOS ({key}).")
                })?;
            Ok(vec![(key.to_string(), asset)])
        }
        other => Err(format!("Nền tảng '{other}' chưa hỗ trợ cập nhật tự động.")),
    }
}

/// Xây dựng `installCommand` (`curl -fsSL <url>/install.sh | sh`) cho client khác máy.
pub fn build_install_command(base_url: &str) -> Option<String> {
    let trimmed = base_url.trim().trim_end_matches('/');
    if trimmed.is_empty() {
        None
    } else {
        Some(format!("curl -fsSL {trimmed}/install.sh | sh"))
    }
}

/// Xây dựng `apkUrl` từ `config.url` và manifest (nếu có asset `android-apk`).
pub fn build_apk_url(base_url: &str, manifest: Option<&Manifest>) -> Option<String> {
    let trimmed = base_url.trim().trim_end_matches('/');
    if trimmed.is_empty() {
        return None;
    }
    let apk_key = asset_key("android", "apk")?;
    let asset = manifest?.assets.get(apk_key)?;
    Some(format!("{trimmed}/assets/downloads/{}", asset.file))
}

/// Thư mục gốc chứa các gói cập nhật (`<app_data_dir>/updates`).
pub fn updates_dir() -> PathBuf {
    crate::infra::paths::app_data_dir().join("updates")
}

/// Kiểm tra danh sách gói đã tải có phủ đủ mọi thành phần bắt buộc hiện tại hay không.
/// Trả về danh sách khóa asset còn thiếu (rỗng nghĩa là đủ).
pub fn missing_required_assets(
    platform_name: &str,
    components: InstalledComponents,
    manifest: &Manifest,
    downloaded: &[DownloadedAsset],
) -> Vec<String> {
    let Ok(required) = select_required_assets(platform_name, components, manifest) else {
        return Vec::new();
    };
    required
        .into_iter()
        .map(|(k, _)| k)
        .filter(|k| !downloaded.iter().any(|d| d.key == *k))
        .collect()
}

/// Kiểm tra toàn bộ file đã tải còn tồn tại và khớp kích thước trên đĩa hay không.
pub fn downloaded_files_present(updates_root: &Path, persisted: &PersistedUpdateState) -> bool {
    let Some(ref version) = persisted.downloaded_version else {
        return false;
    };
    if persisted.downloaded_assets.is_empty() {
        return false;
    }
    let dir = updates_root.join(version);
    persisted.downloaded_assets.iter().all(|a| {
        let p = dir.join(&a.file);
        std::fs::metadata(&p)
            .map(|m| m.is_file() && m.len() == a.size)
            .unwrap_or(false)
    })
}

/// Dựng đối tượng `UpdateStatus` từ trạng thái bền vững, tiến độ RAM, cấu hình và điều kiện chặn.
#[allow(clippy::too_many_arguments)]
pub fn build_status(
    persisted: &PersistedUpdateState,
    progress: Option<DownloadProgress>,
    config: &UpdateConfig,
    current_version: &str,
    platform_name: &str,
    components: InstalledComponents,
    blocked_reason: Option<String>,
    ok_override: Option<bool>,
) -> UpdateStatus {
    let error = if persisted.error.is_some() {
        persisted.error.clone()
    } else if config.url.is_empty() && persisted.state == UpdatePhase::Idle {
        Some(ERR_UNCONFIGURED_URL.to_string())
    } else {
        None
    };

    let ok = ok_override.unwrap_or(persisted.state != UpdatePhase::Failed);

    UpdateStatus {
        ok,
        current_version: current_version.to_string(),
        platform: platform_name.to_string(),
        components,
        state: persisted.state,
        latest_version: persisted.latest_version.clone(),
        notes: persisted.notes.clone(),
        published_at: persisted.published_at.clone(),
        mandatory: persisted.mandatory,
        checked_at: persisted.checked_at.clone(),
        progress: if persisted.state == UpdatePhase::Downloading {
            progress
        } else {
            None
        },
        error,
        blocked_reason,
        apk_url: build_apk_url(&config.url, persisted.manifest.as_ref()),
        install_command: build_install_command(&config.url),
        mobile: build_mobile_release(&config.url, persisted.manifest.as_ref()),
        client: build_client_release(&config.url, persisted.manifest.as_ref()),
        config: config.clone(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeMap;

    fn sample_manifest() -> Manifest {
        let mut assets = BTreeMap::new();
        assets.insert(
            "linux-amd64-server".to_string(),
            Asset {
                file: "muop-agent-server_1.2.0-1_amd64.deb".to_string(),
                size: 1000,
                sha256: "a".repeat(64),
            },
        );
        assets.insert(
            "linux-amd64-ui".to_string(),
            Asset {
                file: "muop-agent-ui_1.2.0-1_amd64.deb".to_string(),
                size: 2000,
                sha256: "b".repeat(64),
            },
        );
        assets.insert(
            "macos-arm64-pkg".to_string(),
            Asset {
                file: "muop-agent-macos-1.2.0-1.pkg".to_string(),
                size: 3000,
                sha256: "c".repeat(64),
            },
        );
        assets.insert(
            "android-apk".to_string(),
            Asset {
                file: "muop-agent-1.2.0-1.apk".to_string(),
                size: 4000,
                sha256: "d".repeat(64),
            },
        );
        Manifest {
            schema: 1,
            version: "1.2.0-1".to_string(),
            published_at: "2026-12-25T10:00:00Z".to_string(),
            notes: "Ghi chú".to_string(),
            mandatory: false,
            min_supported_version: None,
            assets,
        }
    }

    #[test]
    fn url_validation_accepts_http_https_and_strips_trailing_slashes() {
        assert_eq!(validate_and_normalize_url("").unwrap(), "");
        assert_eq!(validate_and_normalize_url("   ").unwrap(), "");
        assert_eq!(
            validate_and_normalize_url("https://dl.muop.vn///").unwrap(),
            "https://dl.muop.vn"
        );
        assert_eq!(
            validate_and_normalize_url("http://127.0.0.1:9999/ota/").unwrap(),
            "http://127.0.0.1:9999/ota"
        );
        for bad in [
            "ftp://example.com",
            "example.com",
            "https://",
            "http:///",
            "https://dl.muop.vn/a;rm -rf /",
            "https://dl.muop.vn/a b",
            "https://dl.muop.vn/$(id)",
        ] {
            assert!(
                validate_and_normalize_url(bad).is_err(),
                "phải từ chối URL: {bad}"
            );
        }
    }

    #[test]
    fn select_assets_matches_platform_and_components() {
        let m = sample_manifest();

        // Linux: server only
        let res = select_required_assets(
            "linux",
            InstalledComponents {
                server: true,
                ui: false,
            },
            &m,
        )
        .unwrap();
        assert_eq!(res.len(), 1);
        assert_eq!(res[0].0, "linux-amd64-server");

        // Linux: ui only
        let res = select_required_assets(
            "linux",
            InstalledComponents {
                server: false,
                ui: true,
            },
            &m,
        )
        .unwrap();
        assert_eq!(res.len(), 1);
        assert_eq!(res[0].0, "linux-amd64-ui");

        // Linux: both
        let res = select_required_assets(
            "linux",
            InstalledComponents {
                server: true,
                ui: true,
            },
            &m,
        )
        .unwrap();
        assert_eq!(res.len(), 2);
        assert_eq!(res[0].0, "linux-amd64-server");
        assert_eq!(res[1].0, "linux-amd64-ui");

        // macOS: single pkg for server, ui, or both
        for comp in [
            InstalledComponents {
                server: true,
                ui: false,
            },
            InstalledComponents {
                server: false,
                ui: true,
            },
            InstalledComponents {
                server: true,
                ui: true,
            },
        ] {
            let res = select_required_assets("macos", comp, &m).unwrap();
            assert_eq!(res.len(), 1);
            assert_eq!(res[0].0, "macos-arm64-pkg");
        }

        // No components installed -> error
        let err = select_required_assets(
            "linux",
            InstalledComponents {
                server: false,
                ui: false,
            },
            &m,
        )
        .unwrap_err();
        assert!(err.contains("Không phát hiện thành phần"), "{err}");

        // Missing asset in manifest -> error
        let mut m_no_ui = m.clone();
        m_no_ui.assets.remove("linux-amd64-ui");
        assert!(select_required_assets(
            "linux",
            InstalledComponents {
                server: true,
                ui: true
            },
            &m_no_ui
        )
        .is_err());

        // Unsupported platform -> error
        assert!(select_required_assets(
            "other",
            InstalledComponents {
                server: true,
                ui: false
            },
            &m
        )
        .is_err());
    }

    #[test]
    fn knobs_have_no_effect_outside_isolation() {
        let knobs = UpdateKnobs::read(|name| match name {
            "MUOP_ISOLATED" => Some("0".to_string()),
            "MUOP_UPDATE_APPLY_SCRIPT" => Some("/tmp/fake.sh".to_string()),
            "MUOP_UPDATE_FAKE_VERSION" => Some("9.9.9-9".to_string()),
            "MUOP_UPDATE_FAKE_COMPONENTS" => Some("server,ui".to_string()),
            "MUOP_UPDATE_CHECK_SECS" => Some("2".to_string()),
            _ => None,
        });
        assert!(!knobs.isolated);
        assert!(knobs.apply_script.is_none());
        assert!(knobs.fake_version.is_none());
        assert!(knobs.fake_components.is_none());
        assert!(knobs.check_secs.is_none());
        assert_eq!(
            knobs.initial_check_delay(),
            Duration::from_secs(DEFAULT_INITIAL_CHECK_DELAY_SECS)
        );
        assert_eq!(
            knobs.check_interval(),
            Duration::from_secs(DEFAULT_CHECK_INTERVAL_SECS)
        );
    }

    #[test]
    fn knobs_apply_only_when_isolated_is_one() {
        let knobs = UpdateKnobs::read(|name| match name {
            "MUOP_ISOLATED" => Some("1".to_string()),
            "MUOP_UPDATE_APPLY_SCRIPT" => Some("/tmp/fake.sh".to_string()),
            "MUOP_UPDATE_FAKE_VERSION" => Some("1.0.0-1".to_string()),
            "MUOP_UPDATE_FAKE_COMPONENTS" => Some("server, ui".to_string()),
            "MUOP_UPDATE_CHECK_SECS" => Some("3".to_string()),
            _ => None,
        });
        assert!(knobs.isolated);
        assert_eq!(knobs.apply_script, Some(PathBuf::from("/tmp/fake.sh")));
        assert_eq!(knobs.current_version(), "1.0.0-1");
        assert_eq!(
            knobs.fake_components,
            Some(InstalledComponents {
                server: true,
                ui: true
            })
        );
        assert_eq!(knobs.initial_check_delay(), Duration::from_secs(3));
        assert_eq!(knobs.check_interval(), Duration::from_secs(3));
        assert_eq!(
            detect_installed_components(&knobs),
            InstalledComponents {
                server: true,
                ui: true
            }
        );
    }

    #[test]
    fn build_status_reports_unconfigured_url_and_builds_urls() {
        let persisted = PersistedUpdateState::default();
        let empty_cfg = UpdateConfig {
            url: String::new(),
            auto_check: true,
        };
        let st = build_status(
            &persisted,
            None,
            &empty_cfg,
            "1.1.22-22",
            "linux",
            InstalledComponents {
                server: true,
                ui: false,
            },
            None,
            None,
        );
        assert!(st.ok);
        assert_eq!(st.state, UpdatePhase::Idle);
        assert_eq!(st.error.as_deref(), Some(ERR_UNCONFIGURED_URL));
        assert_eq!(st.install_command, None);
        assert_eq!(st.apk_url, None);

        let mut with_manifest = persisted;
        with_manifest.state = UpdatePhase::Available;
        with_manifest.manifest = Some(sample_manifest());
        let cfg = UpdateConfig {
            url: "https://dl.muop.vn".to_string(),
            auto_check: true,
        };
        let st2 = build_status(
            &with_manifest,
            None,
            &cfg,
            "1.1.22-22",
            "linux",
            InstalledComponents {
                server: true,
                ui: true,
            },
            None,
            None,
        );
        assert_eq!(
            st2.install_command.as_deref(),
            Some("curl -fsSL https://dl.muop.vn/install.sh | sh")
        );
        assert_eq!(
            st2.apk_url.as_deref(),
            Some("https://dl.muop.vn/assets/downloads/muop-agent-1.2.0-1.apk")
        );
        assert_eq!(
            st2.mobile.latest_version.as_deref(),
            Some("1.2.0-1"),
            "mobile.latestVersion lấy từ manifest"
        );
        assert_eq!(st2.mobile.apk_url, st2.apk_url);
        assert_eq!(st2.client.latest_version, st2.mobile.latest_version);
        assert_eq!(st2.client.apk_url, st2.apk_url);
        assert_eq!(
            st2.client.linux_ui_url.as_deref(),
            Some("https://dl.muop.vn/assets/downloads/muop-agent-ui_1.2.0-1_amd64.deb")
        );
        assert_eq!(
            st2.client.macos_pkg_url.as_deref(),
            Some("https://dl.muop.vn/assets/downloads/muop-agent-macos-1.2.0-1.pkg")
        );
        assert_eq!(
            build_client_release("https://dl.muop.vn", None),
            ClientRelease::default(),
            "chưa có manifest thì khối client rỗng"
        );
        // Verify JSON camelCase contract
        let v = serde_json::to_value(&st2).unwrap();
        for key in [
            "ok",
            "currentVersion",
            "platform",
            "components",
            "state",
            "latestVersion",
            "notes",
            "publishedAt",
            "mandatory",
            "checkedAt",
            "progress",
            "error",
            "blockedReason",
            "apkUrl",
            "installCommand",
            "mobile",
            "client",
            "config",
        ] {
            assert!(v.get(key).is_some(), "thiếu trường JSON: {key}");
        }
    }

    #[test]
    fn dpkg_status_recognizes_installed_and_half_configured_only() {
        for ok in [
            "install ok installed",
            "install ok half-configured",
            "install ok triggers-pending",
            "install ok triggers-awaited",
            "  install ok half-configured\n",
        ] {
            assert!(is_dpkg_status_installed(ok), "phải coi là đã cài: {ok:?}");
        }
        for bad in [
            "",
            "unknown ok not-installed",
            "deinstall ok config-files",
            "purge ok not-installed",
            "install ok half-installed",
            "install ok unpacked",
            "hold ok not-installed",
        ] {
            assert!(
                !is_dpkg_status_installed(bad),
                "không được coi là đã cài: {bad:?}"
            );
        }
    }

    #[test]
    fn missing_required_assets_catches_ui_only_download_when_server_is_installed() {
        let m = sample_manifest();
        let ui_only = vec![DownloadedAsset {
            key: "linux-amd64-ui".to_string(),
            file: "muop-agent-ui_1.2.0-1_amd64.deb".to_string(),
            size: 2000,
            sha256: "b".repeat(64),
        }];
        let both = vec![
            DownloadedAsset {
                key: "linux-amd64-server".to_string(),
                file: "muop-agent-server_1.2.0-1_amd64.deb".to_string(),
                size: 1000,
                sha256: "a".repeat(64),
            },
            ui_only[0].clone(),
        ];
        assert_eq!(
            missing_required_assets(
                "linux",
                InstalledComponents {
                    server: true,
                    ui: true,
                },
                &m,
                &ui_only,
            ),
            vec!["linux-amd64-server".to_string()]
        );
        assert!(missing_required_assets(
            "linux",
            InstalledComponents {
                server: true,
                ui: true,
            },
            &m,
            &both,
        )
        .is_empty());
        assert!(missing_required_assets(
            "linux",
            InstalledComponents {
                server: false,
                ui: true,
            },
            &m,
            &ui_only,
        )
        .is_empty());
    }
}
