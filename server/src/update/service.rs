//! Dịch vụ cập nhật OTA phía máy chủ: máy trạng thái, kiểm tra định kỳ, tải nền,
//! áp dụng tách rời và đồng bộ thời gian thực qua Socket.IO (`update:status`).

use std::cmp::Ordering;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use chrono::Utc;
use socketioxide::extract::SocketRef;
use socketioxide::SocketIo;

use crate::chat::AppState;
use crate::infra::app_version::compare_versions;
use crate::infra::platform;
use crate::update::apply::{
    self, ApplyInvocation, ApplyRequest, ApplyResponse, ApplyResultFile, PasswordPlan,
    LOG_FILE_NAME, RESULT_FILE_NAME,
};
use crate::update::download::{
    self, DownloadError, DownloadHandle, MAX_MANIFEST_BYTES, MAX_SIG_BYTES,
};
use crate::update::manifest::{active_pubkey, is_mandatory, is_newer, parse_and_verify, Manifest};
use crate::update::state::{
    build_status, detect_installed_components, downloaded_files_present, load_config,
    load_persisted_state, missing_required_assets, save_config, save_persisted_state,
    select_required_assets, updates_dir, DownloadProgress, InstalledComponents,
    PersistedUpdateState, UpdateConfig, UpdateKnobs, UpdatePhase, UpdateStatus, ERR_NO_COMPONENTS,
    ERR_UNCONFIGURED_URL,
};

static SERVICE: OnceLock<Arc<UpdateService>> = OnceLock::new();

struct ServiceInner {
    persisted: PersistedUpdateState,
    config: UpdateConfig,
    progress: Option<DownloadProgress>,
    download_handle: Option<Arc<DownloadHandle>>,
    knobs: UpdateKnobs,
    platform: String,
    components: InstalledComponents,
    updates_root: PathBuf,
    result_watcher_active: bool,
    #[cfg(test)]
    persist_to_db: bool,
    #[cfg(test)]
    test_pubkey: Option<ed25519_dalek::VerifyingKey>,
}

pub struct UpdateService {
    inner: Mutex<ServiceInner>,
    io: Mutex<Option<SocketIo>>,
    app_state: Mutex<Option<AppState>>,
}

/// Kết quả khi áp dụng nội dung `apply-result.json` vào trạng thái.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ReconcileOutcome {
    Success,
    Failed { clear_saved_password: bool },
}

/// Áp dụng manifest đã xác minh chữ ký vào trạng thái (hàm thuần trên `persisted` + `updates_root`).
pub fn apply_manifest_to_state(
    persisted: &mut PersistedUpdateState,
    manifest: Manifest,
    current_version: &str,
    platform_name: &str,
    components: InstalledComponents,
    updates_root: &Path,
    now_rfc3339: String,
) -> Result<(), String> {
    let published_at = (!manifest.published_at.trim().is_empty())
        .then(|| manifest.published_at.trim().to_string());

    if !is_newer(current_version, &manifest) {
        // Phiên bản bằng nhau hoặc cũ hơn (từ chối hạ cấp): coi như đã mới nhất.
        persisted.state = UpdatePhase::Idle;
        persisted.latest_version = Some(current_version.to_string());
        persisted.notes = manifest.notes.clone();
        persisted.published_at = published_at;
        persisted.mandatory = false;
        persisted.checked_at = Some(now_rfc3339);
        persisted.manifest = Some(manifest);
        persisted.downloaded_version = None;
        persisted.downloaded_assets.clear();
        if !components.any() {
            persisted.error = Some(ERR_NO_COMPONENTS.to_string());
            return Err(ERR_NO_COMPONENTS.to_string());
        }
        persisted.error = None;
        return Ok(());
    }

    let mandatory = is_mandatory(current_version, &manifest);
    let version = manifest.version.clone();
    let notes = manifest.notes.clone();

    if let Err(err) = select_required_assets(platform_name, components, &manifest) {
        persisted.state = UpdatePhase::Failed;
        persisted.latest_version = Some(version);
        persisted.notes = notes;
        persisted.published_at = published_at;
        persisted.mandatory = mandatory;
        persisted.checked_at = Some(now_rfc3339);
        persisted.manifest = Some(manifest);
        persisted.error = Some(err.clone());
        return Err(err);
    }

    let already_ready = persisted.downloaded_version.as_deref() == Some(version.as_str())
        && downloaded_files_present(updates_root, persisted)
        && missing_required_assets(
            platform_name,
            components,
            &manifest,
            &persisted.downloaded_assets,
        )
        .is_empty();

    persisted.state = if already_ready {
        UpdatePhase::Ready
    } else {
        UpdatePhase::Available
    };
    persisted.latest_version = Some(version);
    persisted.notes = notes;
    persisted.published_at = published_at;
    persisted.mandatory = mandatory;
    persisted.checked_at = Some(now_rfc3339);
    persisted.manifest = Some(manifest);
    persisted.error = None;
    Ok(())
}

/// Áp dụng nội dung `apply-result.json` vào trạng thái sau khi `apply.sh` hoàn tất (hoặc server khởi động lại).
pub fn reconcile_apply_result_into_state(
    persisted: &mut PersistedUpdateState,
    result: &ApplyResultFile,
    current_version: &str,
    components: InstalledComponents,
    updates_root: &Path,
) -> ReconcileOutcome {
    match result.status.as_str() {
        "success" => {
            let target = persisted
                .apply_target_version
                .clone()
                .filter(|s| !s.is_empty())
                .or_else(|| (!result.version.is_empty()).then(|| result.version.clone()));
            let server_mismatch = components.server
                && !current_version.is_empty()
                && target
                    .as_deref()
                    .is_some_and(|t| compare_versions(current_version, t) == Ordering::Less);
            if server_mismatch {
                let target_ver = target.unwrap_or_default();
                persisted.state = UpdatePhase::Failed;
                persisted.latest_version = Some(target_ver.clone());
                persisted.error = Some(format!(
                    "Cập nhật chưa hoàn tất: máy chủ vẫn ở phiên bản {current_version} thay vì {target_ver}. Vui lòng tải và cập nhật lại."
                ));
                persisted.downloaded_version = None;
                persisted.downloaded_assets.clear();
                persisted.apply_target_version = None;
                persisted.apply_result_file = None;
                persisted.apply_used_saved_password = false;
                return ReconcileOutcome::Failed {
                    clear_saved_password: false,
                };
            }
            if let Some(ref ver) = target {
                if let Err(e) = apply::promote_to_current(updates_root, ver) {
                    tracing::warn!("Không chuyển được thư mục gói sang current/: {e}");
                }
            }
            let effective_version = if !current_version.is_empty() {
                current_version.to_string()
            } else {
                target.unwrap_or_default()
            };
            persisted.state = UpdatePhase::Idle;
            persisted.latest_version = (!effective_version.is_empty()).then_some(effective_version);
            persisted.mandatory = false;
            persisted.error = None;
            persisted.downloaded_version = None;
            persisted.downloaded_assets.clear();
            persisted.apply_target_version = None;
            persisted.apply_result_file = None;
            persisted.apply_used_saved_password = false;
            ReconcileOutcome::Success
        }
        _ => {
            let clear_saved_password = persisted.apply_used_saved_password
                && apply::is_wrong_password_error(&result.error);
            let msg = if result.error.trim().is_empty() {
                if result.status == "rolledback" {
                    "Cập nhật thất bại và đã khôi phục về phiên bản trước đó.".to_string()
                } else {
                    "Cài đặt bản cập nhật thất bại.".to_string()
                }
            } else {
                result.error.trim().to_string()
            };
            persisted.state = UpdatePhase::Failed;
            persisted.error = Some(msg);
            persisted.apply_target_version = None;
            persisted.apply_result_file = None;
            persisted.apply_used_saved_password = false;
            // Giữ lại downloaded_version và downloaded_assets để lần apply sau (sau khi nhập lại mật khẩu)
            // không cần tải lại gói.
            ReconcileOutcome::Failed {
                clear_saved_password,
            }
        }
    }
}

/// Đối soát trạng thái khi server khởi động lại (trả `true` nếu cần chờ `apply-result.json`).
pub fn reconcile_startup_state(
    persisted: &mut PersistedUpdateState,
    current_version: &str,
    platform_name: &str,
    components: InstalledComponents,
    updates_root: &Path,
) -> (bool, bool) {
    let mut clear_saved_password = false;
    let mut needs_result_watch = false;

    match persisted.state {
        UpdatePhase::Installing | UpdatePhase::Restarting => {
            let result_path = persisted
                .apply_result_file
                .as_deref()
                .map(PathBuf::from)
                .unwrap_or_else(|| updates_root.join(RESULT_FILE_NAME));
            if let Some(res) = apply::read_result_file(&result_path) {
                let outcome = reconcile_apply_result_into_state(
                    persisted,
                    &res,
                    current_version,
                    components,
                    updates_root,
                );
                let _ = fs::remove_file(&result_path);
                if let ReconcileOutcome::Failed {
                    clear_saved_password: clear,
                } = outcome
                {
                    clear_saved_password = clear;
                }
            } else {
                // `apply.sh` có thể đang chờ `/api/ping` của chính server mới khởi động này trước khi ghi result-file.
                needs_result_watch = true;
            }
        }
        UpdatePhase::Checking | UpdatePhase::Downloading => {
            persisted.state = fallback_phase_for_manifest(persisted, current_version);
        }
        UpdatePhase::Ready => {
            let still_newer = persisted
                .manifest
                .as_ref()
                .is_some_and(|m| is_newer(current_version, m));
            let assets_complete = persisted.manifest.as_ref().is_none_or(|m| {
                missing_required_assets(platform_name, components, m, &persisted.downloaded_assets)
                    .is_empty()
            });
            if !still_newer {
                persisted.state = UpdatePhase::Idle;
                persisted.latest_version = Some(current_version.to_string());
                persisted.mandatory = false;
                persisted.downloaded_version = None;
                persisted.downloaded_assets.clear();
            } else if !downloaded_files_present(updates_root, persisted) || !assets_complete {
                persisted.state = UpdatePhase::Available;
                persisted.downloaded_version = None;
                persisted.downloaded_assets.clear();
            }
        }
        UpdatePhase::Available => {
            let still_newer = persisted
                .manifest
                .as_ref()
                .is_some_and(|m| is_newer(current_version, m));
            if !still_newer {
                persisted.state = UpdatePhase::Idle;
                persisted.latest_version = Some(current_version.to_string());
                persisted.mandatory = false;
            }
        }
        UpdatePhase::Idle | UpdatePhase::Failed => {}
    }

    (needs_result_watch, clear_saved_password)
}

fn fallback_phase_for_manifest(
    persisted: &PersistedUpdateState,
    current_version: &str,
) -> UpdatePhase {
    if persisted
        .manifest
        .as_ref()
        .is_some_and(|m| is_newer(current_version, m))
    {
        UpdatePhase::Available
    } else {
        UpdatePhase::Idle
    }
}

/// Khởi tạo singleton `UpdateService` (nên gọi trong `spawn_blocking` lúc khởi động server).
pub fn init_on_startup(state: AppState) {
    let svc = get_or_init();
    if let Ok(mut io_slot) = svc.io.lock() {
        *io_slot = Some(state.io.clone());
    }
    if let Ok(mut st_slot) = svc.app_state.lock() {
        *st_slot = Some(state);
    };
}

/// Gắn `SocketIo` từ `socket::setup_socket_handlers` (đảm bảo luôn có socket ngay cả trong test).
pub fn attach_socket(io: SocketIo) {
    let svc = get_or_init();
    if let Ok(mut io_slot) = svc.io.lock() {
        *io_slot = Some(io);
    };
}

/// Trả về singleton `UpdateService`, khởi tạo từ DB và đối soát trạng thái lần đầu.
pub fn get_or_init() -> Arc<UpdateService> {
    SERVICE
        .get_or_init(|| {
            let knobs = UpdateKnobs::from_env();
            let platform_name = platform::name().to_string();
            let components = detect_installed_components(&knobs);
            let config = load_config();
            let updates_root = updates_dir();
            let mut persisted = load_persisted_state();
            let current_ver = knobs.current_version();

            let (_needs_watch, clear_pw) = reconcile_startup_state(
                &mut persisted,
                &current_ver,
                &platform_name,
                components,
                &updates_root,
            );
            if clear_pw {
                apply::clear_local_sudo_password();
            }
            save_persisted_state(&persisted);

            Arc::new(UpdateService {
                inner: Mutex::new(ServiceInner {
                    persisted,
                    config,
                    progress: None,
                    download_handle: None,
                    knobs,
                    platform: platform_name,
                    components,
                    updates_root,
                    result_watcher_active: false,
                    #[cfg(test)]
                    persist_to_db: true,
                    #[cfg(test)]
                    test_pubkey: None,
                }),
                io: Mutex::new(None),
                app_state: Mutex::new(None),
            })
        })
        .clone()
}

/// Khởi chạy các tác vụ nền sau khi HTTP listener đã sẵn sàng (`/api/ping` đã mở):
/// 1. Watcher đọc `apply-result.json` nếu vừa khởi động lại từ `installing`/`restarting`.
/// 2. Vòng kiểm tra cập nhật định kỳ (sau 60 giây rồi mỗi 6 giờ; trong cô lập theo `MUOP_UPDATE_CHECK_SECS`).
pub fn spawn_background_tasks(state: AppState) {
    init_on_startup(state);
    let svc = get_or_init();

    // Nếu vừa khởi động lại trong lúc apply.sh đang chạy healthcheck, theo dõi result-file ngay.
    let needs_watch = svc
        .inner
        .lock()
        .map(|g| {
            matches!(
                g.persisted.state,
                UpdatePhase::Installing | UpdatePhase::Restarting
            )
        })
        .unwrap_or(false);
    if needs_watch {
        svc.ensure_result_watcher();
    }

    // Vòng kiểm tra định kỳ (vẫn chạy trong chế độ cô lập, không chạm dpkg/pkgutil thật).
    let (initial_delay, check_interval) = svc
        .inner
        .lock()
        .map(|g| (g.knobs.initial_check_delay(), g.knobs.check_interval()))
        .unwrap_or((Duration::from_secs(60), Duration::from_secs(6 * 3600)));

    let bg_svc = svc.clone();
    tokio::spawn(async move {
        tokio::time::sleep(initial_delay).await;
        loop {
            let should_check = bg_svc
                .inner
                .lock()
                .map(|g| {
                    g.config.auto_check
                        && !g.config.url.is_empty()
                        && !matches!(
                            g.persisted.state,
                            UpdatePhase::Checking
                                | UpdatePhase::Downloading
                                | UpdatePhase::Installing
                                | UpdatePhase::Restarting
                        )
                })
                .unwrap_or(false);
            if should_check {
                let s = bg_svc.clone();
                let _ = tokio::task::spawn_blocking(move || s.check_now_blocking()).await;
            }
            tokio::time::sleep(check_interval).await;
        }
    });
}

/// Gọi khi server nhận tín hiệu dừng (SIGTERM/SIGINT): nếu đang `installing`, chuyển sang `restarting`
/// để UI và trạng thái DB phản ánh đúng giai đoạn khởi động lại.
pub fn on_server_shutdown() {
    let Some(svc) = SERVICE.get() else {
        return;
    };
    let status = {
        let Ok(mut g) = svc.inner.lock() else {
            return;
        };
        if g.persisted.state != UpdatePhase::Installing {
            return;
        }
        g.persisted.state = UpdatePhase::Restarting;
        save_persisted_state(&g.persisted);
        let ver = g.knobs.current_version();
        build_status(
            &g.persisted,
            None,
            &g.config,
            &ver,
            &g.platform,
            g.components,
            None,
            None,
        )
    };
    svc.broadcast(&status);
}

/// Gửi `update:status` cho client Socket.IO vừa kết nối (chạy nền trên `spawn_blocking`).
pub fn emit_status_to_socket(socket: SocketRef) {
    let svc = get_or_init();
    tokio::task::spawn_blocking(move || {
        let status = svc.status_blocking(None);
        if socket.connected() {
            let _ = socket.emit("update:status", &status);
        }
    });
}

impl UpdateService {
    fn blocked_reason(&self, state_override: Option<&AppState>) -> Option<String> {
        if let Some(st) = state_override {
            return apply::collect_blocked_reason(st);
        }
        let cloned = self.app_state.lock().ok().and_then(|g| g.clone());
        cloned.as_ref().and_then(apply::collect_blocked_reason)
    }

    /// Quét lại các thành phần đã cài trên hệ thống (tránh cache sai khi server khởi động lại
    /// ngay trong lúc `postinst` của dpkg chưa chuyển trạng thái sang `installed`).
    /// Gọi ngoài mutex để không giữ lock khi chạy `dpkg-query`/`pkgutil`.
    fn refresh_components(&self) -> InstalledComponents {
        let knobs = {
            let g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            if g.knobs.isolated {
                return g.knobs.fake_components.unwrap_or(g.components);
            }
            g.knobs.clone()
        };
        let fresh = detect_installed_components(&knobs);
        let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if g.components != fresh {
            tracing::info!(
                "update: cập nhật thành phần đã cài {:?} -> {:?}",
                g.components,
                fresh
            );
            g.components = fresh;
        }
        fresh
    }

    pub fn broadcast(&self, status: &UpdateStatus) {
        let io = self.io.lock().ok().and_then(|g| g.clone());
        if let Some(io) = io {
            if let Some(ns) = io.of("/") {
                let _ = ns.emit("update:status", status);
            }
        }
    }

    /// Đọc trạng thái đã lưu (không gọi mạng). Gọi trong `spawn_blocking`.
    pub fn status_blocking(&self, state_override: Option<&AppState>) -> UpdateStatus {
        let blocked = self.blocked_reason(state_override);
        let _ = self.refresh_components();
        let g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let ver = g.knobs.current_version();
        build_status(
            &g.persisted,
            g.progress.clone(),
            &g.config,
            &ver,
            &g.platform,
            g.components,
            blocked,
            None,
        )
    }

    /// Đọc cấu hình cập nhật hiện tại.
    pub fn config(&self) -> UpdateConfig {
        self.inner
            .lock()
            .map(|g| g.config.clone())
            .unwrap_or_default()
    }

    /// Lưu `autoCheck` vào DB và phát `update:status`. URL cập nhật cố định theo bản build,
    /// không đổi được từ API/app. Gọi trong `spawn_blocking`.
    pub fn set_config_blocking(
        &self,
        auto_check: Option<bool>,
        state_override: Option<&AppState>,
    ) -> Result<(UpdateConfig, UpdateStatus), String> {
        let blocked = self.blocked_reason(state_override);
        let (cfg, status) = {
            let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            let mut next_cfg = g.config.clone();
            if let Some(ac) = auto_check {
                next_cfg.auto_check = ac;
            }
            save_config(&next_cfg)?;
            g.config = next_cfg.clone();

            // Xóa thông báo "Chưa cấu hình địa chỉ cập nhật" nếu người dùng vừa cấu hình URL.
            if !next_cfg.url.is_empty()
                && g.persisted.error.as_deref() == Some(ERR_UNCONFIGURED_URL)
            {
                g.persisted.error = None;
                save_persisted_state(&g.persisted);
            }
            let ver = g.knobs.current_version();
            let st = build_status(
                &g.persisted,
                g.progress.clone(),
                &g.config,
                &ver,
                &g.platform,
                g.components,
                blocked,
                None,
            );
            (next_cfg, st)
        };
        self.broadcast(&status);
        Ok((cfg, status))
    }

    /// Kiểm tra bản cập nhật trên VPS (`latest.json` + `latest.json.sig`). Gọi trong `spawn_blocking`.
    pub fn check_now_blocking(&self) -> UpdateStatus {
        let blocked = self.blocked_reason(None);
        let _ = self.refresh_components();

        let (
            base_url,
            prev_state,
            current_ver,
            platform_name,
            components,
            updates_root,
            pubkey_res,
        ) = {
            let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            let ver = g.knobs.current_version();

            if matches!(
                g.persisted.state,
                UpdatePhase::Downloading | UpdatePhase::Installing | UpdatePhase::Restarting
            ) {
                return build_status(
                    &g.persisted,
                    g.progress.clone(),
                    &g.config,
                    &ver,
                    &g.platform,
                    g.components,
                    blocked,
                    Some(false),
                );
            }

            if g.config.url.is_empty() {
                g.persisted.error = Some(ERR_UNCONFIGURED_URL.to_string());
                persist_if_enabled(&g);
                let st = build_status(
                    &g.persisted,
                    None,
                    &g.config,
                    &ver,
                    &g.platform,
                    g.components,
                    blocked,
                    Some(false),
                );
                drop(g);
                self.broadcast(&st);
                return st;
            }

            if g.persisted.state == UpdatePhase::Checking {
                return build_status(
                    &g.persisted,
                    None,
                    &g.config,
                    &ver,
                    &g.platform,
                    g.components,
                    blocked,
                    Some(true),
                );
            }

            let prev = g.persisted.state;
            g.persisted.state = UpdatePhase::Checking;
            let checking_status = build_status(
                &g.persisted,
                None,
                &g.config,
                &ver,
                &g.platform,
                g.components,
                blocked.clone(),
                Some(true),
            );
            #[cfg(test)]
            let pk = g.test_pubkey.map(Ok).unwrap_or_else(active_pubkey);
            #[cfg(not(test))]
            let pk = active_pubkey();
            let tuple = (
                g.config.url.clone(),
                prev,
                ver,
                g.platform.clone(),
                g.components,
                g.updates_root.clone(),
                pk,
            );
            drop(g);
            self.broadcast(&checking_status);
            tuple
        };

        let fetch_result = pubkey_res.and_then(|pk| fetch_and_verify_manifest(&base_url, &pk));
        let now = Utc::now().to_rfc3339();
        let blocked_after = self.blocked_reason(None);

        let status = {
            let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            match fetch_result {
                Ok(manifest) => {
                    let ok = apply_manifest_to_state(
                        &mut g.persisted,
                        manifest,
                        &current_ver,
                        &platform_name,
                        components,
                        &updates_root,
                        now,
                    )
                    .is_ok();
                    persist_if_enabled(&g);
                    build_status(
                        &g.persisted,
                        None,
                        &g.config,
                        &current_ver,
                        &platform_name,
                        components,
                        blocked_after,
                        Some(ok),
                    )
                }
                Err(err) => {
                    // Lỗi mạng / chữ ký sai: giữ nguyên state idle/available/ready cũ, ghi error, không crash.
                    g.persisted.state = prev_state;
                    g.persisted.error = Some(err);
                    persist_if_enabled(&g);
                    build_status(
                        &g.persisted,
                        None,
                        &g.config,
                        &current_ver,
                        &platform_name,
                        components,
                        blocked_after,
                        Some(false),
                    )
                }
            }
        };

        self.broadcast(&status);
        status
    }

    /// Bắt đầu tải nền các gói của phiên bản mới nhất, trả về ngay với `state = downloading`.
    pub fn start_download_blocking(
        self: &Arc<Self>,
        state_override: Option<&AppState>,
    ) -> Result<UpdateStatus, UpdateStatus> {
        let blocked = self.blocked_reason(state_override);
        let _ = self.refresh_components();

        let (base_url, version, assets, updates_root, handle, status_now) = {
            let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            let ver = g.knobs.current_version();

            if g.persisted.state == UpdatePhase::Downloading {
                return Ok(build_status(
                    &g.persisted,
                    g.progress.clone(),
                    &g.config,
                    &ver,
                    &g.platform,
                    g.components,
                    blocked,
                    Some(true),
                ));
            }
            if matches!(
                g.persisted.state,
                UpdatePhase::Installing | UpdatePhase::Restarting
            ) {
                let mut st = build_status(
                    &g.persisted,
                    None,
                    &g.config,
                    &ver,
                    &g.platform,
                    g.components,
                    blocked,
                    Some(false),
                );
                st.error = Some("Đang cài đặt bản cập nhật, không thể tải thêm.".to_string());
                return Err(st);
            }
            if g.config.url.is_empty() {
                let mut st = build_status(
                    &g.persisted,
                    None,
                    &g.config,
                    &ver,
                    &g.platform,
                    g.components,
                    blocked,
                    Some(false),
                );
                st.error = Some(ERR_UNCONFIGURED_URL.to_string());
                return Err(st);
            }

            let Some(manifest) = g.persisted.manifest.clone() else {
                let mut st = build_status(
                    &g.persisted,
                    None,
                    &g.config,
                    &ver,
                    &g.platform,
                    g.components,
                    blocked,
                    Some(false),
                );
                st.error = Some("Chưa kiểm tra bản cập nhật nào để tải.".to_string());
                return Err(st);
            };

            if !is_newer(&ver, &manifest) {
                let mut st = build_status(
                    &g.persisted,
                    None,
                    &g.config,
                    &ver,
                    &g.platform,
                    g.components,
                    blocked,
                    Some(false),
                );
                st.error = Some("Phiên bản hiện tại đã mới nhất, không cần tải.".to_string());
                return Err(st);
            }

            let assets = match select_required_assets(&g.platform, g.components, &manifest) {
                Ok(a) => a,
                Err(e) => {
                    g.persisted.state = UpdatePhase::Failed;
                    g.persisted.error = Some(e);
                    save_persisted_state(&g.persisted);
                    let st = build_status(
                        &g.persisted,
                        None,
                        &g.config,
                        &ver,
                        &g.platform,
                        g.components,
                        blocked,
                        Some(false),
                    );
                    drop(g);
                    self.broadcast(&st);
                    return Err(st);
                }
            };

            let total_bytes: u64 = assets.iter().map(|(_, a)| a.size).sum();
            let handle = DownloadHandle::new();
            g.download_handle = Some(handle.clone());
            g.progress = Some(DownloadProgress {
                downloaded_bytes: 0,
                total_bytes,
            });
            g.persisted.state = UpdatePhase::Downloading;
            g.persisted.error = None;
            save_persisted_state(&g.persisted);

            let st = build_status(
                &g.persisted,
                g.progress.clone(),
                &g.config,
                &ver,
                &g.platform,
                g.components,
                blocked,
                Some(true),
            );
            (
                g.config.url.clone(),
                manifest.version,
                assets,
                g.updates_root.clone(),
                handle,
                st,
            )
        };

        self.broadcast(&status_now);

        let svc = self.clone();
        tokio::task::spawn_blocking(move || {
            let progress_svc = svc.clone();
            let result = download::download_assets(
                &base_url,
                &version,
                &assets,
                &updates_root,
                &handle,
                move |prog| {
                    let status = {
                        let mut g = progress_svc.inner.lock().unwrap_or_else(|e| e.into_inner());
                        if g.persisted.state != UpdatePhase::Downloading {
                            return;
                        }
                        g.progress = Some(prog);
                        let ver = g.knobs.current_version();
                        build_status(
                            &g.persisted,
                            g.progress.clone(),
                            &g.config,
                            &ver,
                            &g.platform,
                            g.components,
                            None,
                            Some(true),
                        )
                    };
                    progress_svc.broadcast(&status);
                },
            );

            let blocked_after = svc.blocked_reason(None);
            let final_status = {
                let mut g = svc.inner.lock().unwrap_or_else(|e| e.into_inner());
                let ver = g.knobs.current_version();
                // Chỉ dọn handle nếu đúng job hiện tại (tránh ghi đè job khác).
                let is_current_job = g
                    .download_handle
                    .as_ref()
                    .is_some_and(|h| Arc::ptr_eq(h, &handle));
                if is_current_job {
                    g.download_handle = None;
                    g.progress = None;
                }

                match result {
                    Ok(downloaded_assets) => {
                        g.persisted.state = UpdatePhase::Ready;
                        g.persisted.downloaded_version = Some(version.clone());
                        g.persisted.downloaded_assets = downloaded_assets;
                        g.persisted.error = None;
                    }
                    Err(DownloadError::Cancelled) => {
                        download::remove_part_files(&updates_root.join(&version));
                        g.persisted.state = fallback_phase_for_manifest(&g.persisted, &ver);
                        g.persisted.error = None;
                    }
                    Err(DownloadError::Failed(msg)) => {
                        download::remove_part_files(&updates_root.join(&version));
                        g.persisted.state = UpdatePhase::Failed;
                        g.persisted.error = Some(msg);
                    }
                }
                save_persisted_state(&g.persisted);
                build_status(
                    &g.persisted,
                    None,
                    &g.config,
                    &ver,
                    &g.platform,
                    g.components,
                    blocked_after,
                    None,
                )
            };

            svc.broadcast(&final_status);
        });

        Ok(status_now)
    }

    /// Hủy quá trình tải đang chạy hoặc hủy bản cập nhật ở trạng thái `ready`.
    pub fn cancel_blocking(
        &self,
        state_override: Option<&AppState>,
    ) -> Result<UpdateStatus, UpdateStatus> {
        let blocked = self.blocked_reason(state_override);
        let (to_cancel, remove_dir, status) = {
            let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            let ver = g.knobs.current_version();

            if matches!(
                g.persisted.state,
                UpdatePhase::Installing | UpdatePhase::Restarting
            ) {
                let mut st = build_status(
                    &g.persisted,
                    None,
                    &g.config,
                    &ver,
                    &g.platform,
                    g.components,
                    blocked,
                    Some(false),
                );
                st.error = Some("Đang cài đặt bản cập nhật, không thể hủy.".to_string());
                return Err(st);
            }

            let handle = g.download_handle.take();
            let mut dir_to_remove = None;

            match g.persisted.state {
                UpdatePhase::Downloading => {
                    g.progress = None;
                    g.persisted.state = fallback_phase_for_manifest(&g.persisted, &ver);
                    g.persisted.error = None;
                }
                UpdatePhase::Ready => {
                    if let Some(ref dl_ver) = g.persisted.downloaded_version {
                        dir_to_remove = Some(g.updates_root.join(dl_ver));
                    }
                    g.persisted.downloaded_version = None;
                    g.persisted.downloaded_assets.clear();
                    g.persisted.state = fallback_phase_for_manifest(&g.persisted, &ver);
                    g.persisted.error = None;
                }
                _ => {}
            }

            save_persisted_state(&g.persisted);
            let st = build_status(
                &g.persisted,
                None,
                &g.config,
                &ver,
                &g.platform,
                g.components,
                blocked,
                Some(true),
            );
            (handle, dir_to_remove, st)
        };

        if let Some(h) = to_cancel {
            h.cancel();
        }
        if let Some(dir) = remove_dir {
            let _ = fs::remove_dir_all(dir);
        }

        self.broadcast(&status);
        Ok(status)
    }

    /// Thực hiện `POST /api/update/apply`: kiểm tra điều kiện chặn, mật khẩu sudo, sao chép `apply.sh`,
    /// ghi file mật khẩu 0600 và khởi chạy tách rời. Trả `(status_code, ApplyResponse)`.
    pub fn apply_blocking(
        self: &Arc<Self>,
        req: ApplyRequest,
        state: &AppState,
    ) -> (axum::http::StatusCode, ApplyResponse) {
        use axum::http::StatusCode;

        let blocked = apply::collect_blocked_reason(state);
        let _ = self.refresh_components();

        // 1. Kiểm tra trạng thái hiện tại & gói sẵn sàng trên đĩa.
        let (target_version, assets, updates_root, base_url, platform_name, components, knobs) = {
            let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            let ver = g.knobs.current_version();

            if matches!(
                g.persisted.state,
                UpdatePhase::Installing | UpdatePhase::Restarting
            ) {
                let st = build_status(
                    &g.persisted,
                    None,
                    &g.config,
                    &ver,
                    &g.platform,
                    g.components,
                    blocked,
                    Some(false),
                );
                return (
                    StatusCode::CONFLICT,
                    ApplyResponse {
                        ok: false,
                        needs_password: None,
                        password_kind: None,
                        blocked_reason: None,
                        error: Some("Đang cài đặt bản cập nhật.".to_string()),
                        status: st,
                    },
                );
            }

            // Cho phép apply khi ở trạng thái `ready` hoặc thử lại từ `failed` (ví dụ sau khi sai mật khẩu)
            // miễn là gói đã tải vẫn còn nguyên vẹn trên đĩa.
            let can_apply = matches!(g.persisted.state, UpdatePhase::Ready | UpdatePhase::Failed)
                && downloaded_files_present(&g.updates_root, &g.persisted);

            if !can_apply {
                let st = build_status(
                    &g.persisted,
                    g.progress.clone(),
                    &g.config,
                    &ver,
                    &g.platform,
                    g.components,
                    blocked,
                    Some(false),
                );
                return (
                    StatusCode::BAD_REQUEST,
                    ApplyResponse {
                        ok: false,
                        needs_password: None,
                        password_kind: None,
                        blocked_reason: None,
                        error: Some("Chưa có gói cập nhật nào sẵn sàng để cài đặt.".to_string()),
                        status: st,
                    },
                );
            }

            if let Some(ref manifest) = g.persisted.manifest {
                let missing = missing_required_assets(
                    &g.platform,
                    g.components,
                    manifest,
                    &g.persisted.downloaded_assets,
                );
                if !missing.is_empty() {
                    let msg = format!(
                        "Gói đã tải thiếu thành phần cần cập nhật ({}). Vui lòng tải lại bản cập nhật.",
                        missing.join(", ")
                    );
                    g.persisted.state = fallback_phase_for_manifest(&g.persisted, &ver);
                    g.persisted.downloaded_version = None;
                    g.persisted.downloaded_assets.clear();
                    g.persisted.error = Some(msg.clone());
                    persist_if_enabled(&g);
                    let st = build_status(
                        &g.persisted,
                        None,
                        &g.config,
                        &ver,
                        &g.platform,
                        g.components,
                        blocked,
                        Some(false),
                    );
                    drop(g);
                    self.broadcast(&st);
                    return (
                        StatusCode::BAD_REQUEST,
                        ApplyResponse {
                            ok: false,
                            needs_password: None,
                            password_kind: None,
                            blocked_reason: None,
                            error: Some(msg),
                            status: st,
                        },
                    );
                }
            }

            // 2. Kiểm tra điều kiện chặn (lượt chat / kế hoạch PM đang chạy) trừ khi `force = true`.
            if !req.force {
                if let Some(ref reason) = blocked {
                    let st = build_status(
                        &g.persisted,
                        None,
                        &g.config,
                        &ver,
                        &g.platform,
                        g.components,
                        blocked.clone(),
                        Some(false),
                    );
                    return (
                        StatusCode::CONFLICT,
                        ApplyResponse {
                            ok: false,
                            needs_password: None,
                            password_kind: None,
                            blocked_reason: Some(reason.clone()),
                            error: Some(reason.clone()),
                            status: st,
                        },
                    );
                }
            }

            (
                g.persisted.downloaded_version.clone().unwrap_or_default(),
                g.persisted.downloaded_assets.clone(),
                g.updates_root.clone(),
                g.config.url.clone(),
                g.platform.clone(),
                g.components,
                g.knobs.clone(),
            )
        };

        // 3. Kiểm tra & lấy mật khẩu sudo (cùng cột mật khẩu dòng "Máy này" trong ssh_hosts).
        let (local_host_id, saved_password) = apply::load_local_sudo_password();
        let sudo_needs_pw = apply::needs_sudo_password();
        let plan = apply::resolve_password_plan(
            req.password.as_deref(),
            req.save_password,
            &saved_password,
            sudo_needs_pw,
        );

        let (password, save_to_db, used_saved) = match plan {
            PasswordPlan::NeedsPassword => {
                let st = self.status_blocking(Some(state));
                return (
                    StatusCode::OK,
                    ApplyResponse {
                        ok: false,
                        needs_password: Some(true),
                        password_kind: Some("sudo".to_string()),
                        blocked_reason: None,
                        error: Some("Cần mật khẩu sudo để cài đặt bản cập nhật.".to_string()),
                        status: st,
                    },
                );
            }
            PasswordPlan::Ready {
                password,
                save_to_db,
                used_saved,
            } => (password, save_to_db, used_saved),
        };

        if save_to_db {
            if let Err(err) = apply::save_local_sudo_password(local_host_id, &password) {
                let st = self.status_blocking(Some(state));
                return (
                    StatusCode::INTERNAL_SERVER_ERROR,
                    ApplyResponse {
                        ok: false,
                        needs_password: None,
                        password_kind: None,
                        blocked_reason: None,
                        error: Some(err),
                        status: st,
                    },
                );
            }
        }

        // 4. Chuẩn bị script, tệp mật khẩu 0600 và tham số cho `apply.sh`.
        let version_dir = updates_root.join(&target_version);
        let script_source = apply::resolve_apply_script(&platform_name, &knobs);
        let script_copy = match apply::stage_apply_script(&version_dir, &script_source) {
            Ok(p) => p,
            Err(err) => {
                let st = self.mark_apply_failed(err.clone(), Some(state));
                return (
                    StatusCode::INTERNAL_SERVER_ERROR,
                    ApplyResponse {
                        ok: false,
                        needs_password: None,
                        password_kind: None,
                        blocked_reason: None,
                        error: Some(err),
                        status: st,
                    },
                );
            }
        };

        let password_file = match apply::write_password_file(&updates_root, &password) {
            Ok(p) => p,
            Err(err) => {
                let st = self.mark_apply_failed(err.clone(), Some(state));
                return (
                    StatusCode::INTERNAL_SERVER_ERROR,
                    ApplyResponse {
                        ok: false,
                        needs_password: None,
                        password_kind: None,
                        blocked_reason: None,
                        error: Some(err),
                        status: st,
                    },
                );
            }
        };

        let result_file = updates_root.join(RESULT_FILE_NAME);
        let log_file = updates_root.join(LOG_FILE_NAME);
        let prev_dir = updates_root.join("current");
        let _ = fs::remove_file(&result_file);

        let (server_deb, ui_deb, macos_pkg) =
            apply::map_downloaded_paths(&updates_root, &target_version, &assets);
        let port = crate::scanner::listen_port();
        let inv = ApplyInvocation {
            unit_suffix: Utc::now().timestamp().to_string(),
            script_copy,
            result_file: result_file.clone(),
            log_file,
            prev_dir,
            target_version: target_version.clone(),
            base_url,
            health_url: format!("http://127.0.0.1:{port}/api/ping"),
            password_file: password_file.clone(),
            server_deb,
            ui_deb,
            macos_pkg,
            components,
        };

        // 5. Chuyển trạng thái -> `installing`, lưu DB trước khi spawn (để còn sau restart).
        let installing_status = {
            let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            g.persisted.state = UpdatePhase::Installing;
            g.persisted.error = None;
            g.persisted.apply_target_version = Some(target_version);
            g.persisted.apply_result_file = Some(result_file.to_string_lossy().into_owned());
            g.persisted.apply_used_saved_password = used_saved;
            save_persisted_state(&g.persisted);
            let ver = g.knobs.current_version();
            build_status(
                &g.persisted,
                None,
                &g.config,
                &ver,
                &g.platform,
                g.components,
                blocked,
                Some(true),
            )
        };
        self.broadcast(&installing_status);

        // 6. Khởi chạy script cài tách rời khỏi cây tiến trình server.
        if let Err(err) = apply::spawn_detached(&platform_name, &inv) {
            let _ = fs::remove_file(&password_file);
            let st = self.mark_apply_failed(err.clone(), Some(state));
            return (
                StatusCode::INTERNAL_SERVER_ERROR,
                ApplyResponse {
                    ok: false,
                    needs_password: None,
                    password_kind: None,
                    blocked_reason: None,
                    error: Some(err),
                    status: st,
                },
            );
        }

        // Theo dõi result-file cho trường hợp chỉ cập nhật UI hoặc script lỗi sớm (sai mật khẩu)
        // mà server không bị khởi động lại.
        self.ensure_result_watcher();

        (
            StatusCode::OK,
            ApplyResponse {
                ok: true,
                needs_password: None,
                password_kind: None,
                blocked_reason: None,
                error: None,
                status: installing_status,
            },
        )
    }

    fn mark_apply_failed(&self, err: String, state_override: Option<&AppState>) -> UpdateStatus {
        let blocked = self.blocked_reason(state_override);
        let st = {
            let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            g.persisted.state = UpdatePhase::Failed;
            g.persisted.error = Some(err);
            g.persisted.apply_target_version = None;
            g.persisted.apply_result_file = None;
            g.persisted.apply_used_saved_password = false;
            save_persisted_state(&g.persisted);
            let ver = g.knobs.current_version();
            build_status(
                &g.persisted,
                None,
                &g.config,
                &ver,
                &g.platform,
                g.components,
                blocked,
                Some(false),
            )
        };
        self.broadcast(&st);
        st
    }

    /// Đảm bảo có đúng một tác vụ theo dõi `apply-result.json` khi trạng thái là `installing` / `restarting`.
    fn ensure_result_watcher(self: &Arc<Self>) {
        {
            let mut g = self.inner.lock().unwrap_or_else(|e| e.into_inner());
            if g.result_watcher_active {
                return;
            }
            g.result_watcher_active = true;
        }
        let svc = self.clone();
        tokio::spawn(async move {
            let deadline = tokio::time::Instant::now() + Duration::from_secs(180);
            loop {
                let (still_active, result_path) = {
                    let g = svc.inner.lock().unwrap_or_else(|e| e.into_inner());
                    let active = matches!(
                        g.persisted.state,
                        UpdatePhase::Installing | UpdatePhase::Restarting
                    );
                    let path = g
                        .persisted
                        .apply_result_file
                        .as_deref()
                        .map(PathBuf::from)
                        .unwrap_or_else(|| g.updates_root.join(RESULT_FILE_NAME));
                    (active, path)
                };
                if !still_active {
                    break;
                }

                let path_clone = result_path.clone();
                let parsed =
                    tokio::task::spawn_blocking(move || apply::read_result_file(&path_clone))
                        .await
                        .ok()
                        .flatten();

                if let Some(res) = parsed {
                    let s = svc.clone();
                    let _ = tokio::task::spawn_blocking(move || {
                        let fresh_components = s.refresh_components();
                        let status = {
                            let mut g = s.inner.lock().unwrap_or_else(|e| e.into_inner());
                            let ver = g.knobs.current_version();
                            let root = g.updates_root.clone();
                            let outcome = reconcile_apply_result_into_state(
                                &mut g.persisted,
                                &res,
                                &ver,
                                fresh_components,
                                &root,
                            );
                            let _ = fs::remove_file(&result_path);
                            if let ReconcileOutcome::Failed {
                                clear_saved_password: true,
                            } = outcome
                            {
                                apply::clear_local_sudo_password();
                            }
                            save_persisted_state(&g.persisted);
                            build_status(
                                &g.persisted,
                                None,
                                &g.config,
                                &ver,
                                &g.platform,
                                g.components,
                                None,
                                None,
                            )
                        };
                        s.broadcast(&status);
                    })
                    .await;
                    break;
                }

                if tokio::time::Instant::now() >= deadline {
                    let s = svc.clone();
                    let _ = tokio::task::spawn_blocking(move || {
                        let fresh_components = s.refresh_components();
                        let status = {
                            let mut g = s.inner.lock().unwrap_or_else(|e| e.into_inner());
                            let ver = g.knobs.current_version();
                            if g.persisted.apply_target_version.as_deref() == Some(ver.as_str()) {
                                let fake_ok = ApplyResultFile {
                                    status: "success".to_string(),
                                    version: ver.clone(),
                                    error: String::new(),
                                    finished_at: Utc::now().to_rfc3339(),
                                };
                                let root = g.updates_root.clone();
                                reconcile_apply_result_into_state(
                                    &mut g.persisted,
                                    &fake_ok,
                                    &ver,
                                    fresh_components,
                                    &root,
                                );
                            } else {
                                g.persisted.state = UpdatePhase::Failed;
                                g.persisted.error = Some(
                                    "Quá thời gian chờ kết quả cài đặt bản cập nhật.".to_string(),
                                );
                                g.persisted.apply_target_version = None;
                                g.persisted.apply_result_file = None;
                                g.persisted.apply_used_saved_password = false;
                            }
                            save_persisted_state(&g.persisted);
                            build_status(
                                &g.persisted,
                                None,
                                &g.config,
                                &ver,
                                &g.platform,
                                g.components,
                                None,
                                None,
                            )
                        };
                        s.broadcast(&status);
                    })
                    .await;
                    break;
                }

                tokio::time::sleep(Duration::from_millis(500)).await;
            }
            if let Ok(mut g) = svc.inner.lock() {
                g.result_watcher_active = false;
            }
        });
    }
}

/// Tải `latest.json` và `latest.json.sig` rồi xác minh chữ ký Ed25519.
fn fetch_and_verify_manifest(
    base_url: &str,
    pubkey: &ed25519_dalek::VerifyingKey,
) -> Result<Manifest, String> {
    let base = base_url.trim().trim_end_matches('/');
    let manifest_url = format!("{base}/assets/downloads/latest.json");
    let sig_url = format!("{base}/assets/downloads/latest.json.sig");

    let json_bytes = download::fetch_url_bytes(&manifest_url, MAX_MANIFEST_BYTES)?;
    let sig_bytes = download::fetch_url_bytes(&sig_url, MAX_SIG_BYTES)?;
    let sig_str = std::str::from_utf8(&sig_bytes)
        .map_err(|_| "Tệp chữ ký manifest không phải văn bản UTF-8 hợp lệ.".to_string())?;
    parse_and_verify(&json_bytes, sig_str, pubkey)
}

fn persist_if_enabled(g: &ServiceInner) {
    #[cfg(test)]
    if !g.persist_to_db {
        return;
    }
    save_persisted_state(&g.persisted);
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::update::manifest::Asset;
    use std::collections::BTreeMap;

    struct TempDir(PathBuf);
    impl TempDir {
        fn new(prefix: &str) -> Self {
            let dir = std::env::temp_dir().join(format!("{prefix}-{}", uuid::Uuid::new_v4()));
            fs::create_dir_all(&dir).unwrap();
            Self(dir)
        }
    }
    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn manifest_with_version(ver: &str) -> Manifest {
        let mut assets = BTreeMap::new();
        assets.insert(
            "linux-amd64-server".to_string(),
            Asset {
                file: format!("muop-agent-server_{ver}_amd64.deb"),
                size: 128,
                sha256: "a".repeat(64),
            },
        );
        Manifest {
            schema: 1,
            version: ver.to_string(),
            published_at: "2026-12-25T10:00:00Z".to_string(),
            notes: "Release notes".to_string(),
            mandatory: false,
            min_supported_version: None,
            assets,
        }
    }

    #[test]
    fn state_machine_rejects_downgrade_and_marks_equal_as_idle_latest() {
        let tmp = TempDir::new("muop-upd-sm-down");
        let comp = InstalledComponents {
            server: true,
            ui: false,
        };

        // Phiên bản bằng nhau -> idle và latestVersion == currentVersion
        let mut st = PersistedUpdateState::default();
        apply_manifest_to_state(
            &mut st,
            manifest_with_version("1.1.22-22"),
            "1.1.22-22",
            "linux",
            comp,
            &tmp.0,
            "2026-12-25T10:00:00Z".to_string(),
        )
        .unwrap();
        assert_eq!(st.state, UpdatePhase::Idle);
        assert_eq!(st.latest_version.as_deref(), Some("1.1.22-22"));
        assert_eq!(st.error, None);

        // Hạ cấp (manifest cũ hơn current) -> từ chối, giữ idle và latestVersion == currentVersion
        apply_manifest_to_state(
            &mut st,
            manifest_with_version("1.1.20-1"),
            "1.1.22-22",
            "linux",
            comp,
            &tmp.0,
            "2026-12-25T10:01:00Z".to_string(),
        )
        .unwrap();
        assert_eq!(st.state, UpdatePhase::Idle);
        assert_eq!(st.latest_version.as_deref(), Some("1.1.22-22"));
        assert_eq!(st.error, None);

        // Phiên bản mới hơn -> available
        apply_manifest_to_state(
            &mut st,
            manifest_with_version("1.2.0-1"),
            "1.1.22-22",
            "linux",
            comp,
            &tmp.0,
            "2026-12-25T10:02:00Z".to_string(),
        )
        .unwrap();
        assert_eq!(st.state, UpdatePhase::Available);
        assert_eq!(st.latest_version.as_deref(), Some("1.2.0-1"));
        assert_eq!(st.error, None);
    }

    #[test]
    fn startup_reads_result_file_for_success_failed_and_wrong_password() {
        let tmp = TempDir::new("muop-upd-startup");
        fs::create_dir_all(tmp.0.join("1.2.0-1")).unwrap();
        fs::write(
            tmp.0.join("1.2.0-1/muop-agent-server_1.2.0-1_amd64.deb"),
            b"deb",
        )
        .unwrap();

        let result_path = tmp.0.join(RESULT_FILE_NAME);
        fs::write(
            &result_path,
            r#"{"status":"success","version":"1.2.0-1","error":"","finishedAt":"2026-12-25T11:00:00Z"}"#,
        )
        .unwrap();

        let mut st = PersistedUpdateState {
            state: UpdatePhase::Restarting,
            apply_target_version: Some("1.2.0-1".to_string()),
            apply_result_file: Some(result_path.to_string_lossy().into_owned()),
            ..Default::default()
        };

        let (needs_watch, clear_pw) = reconcile_startup_state(
            &mut st,
            "1.2.0-1",
            "linux",
            InstalledComponents {
                server: true,
                ui: false,
            },
            &tmp.0,
        );
        assert!(!needs_watch);
        assert!(!clear_pw);
        assert_eq!(st.state, UpdatePhase::Idle);
        assert_eq!(st.latest_version.as_deref(), Some("1.2.0-1"));
        assert_eq!(st.error, None);
        assert!(!result_path.exists());
        assert!(
            tmp.0
                .join("current/muop-agent-server_1.2.0-1_amd64.deb")
                .is_file(),
            "phải chuyển gói vừa cài sang updates/current/"
        );

        // Trường hợp sai mật khẩu -> failed + clear_saved_password=true
        fs::write(
            &result_path,
            r#"{"status":"failed","version":"1.2.0-1","error":"Mật khẩu không đúng","finishedAt":"2026-12-25T11:05:00Z"}"#,
        )
        .unwrap();
        let mut st_bad_pw = PersistedUpdateState {
            state: UpdatePhase::Installing,
            apply_target_version: Some("1.2.0-1".to_string()),
            apply_result_file: Some(result_path.to_string_lossy().into_owned()),
            apply_used_saved_password: true,
            downloaded_version: Some("1.2.0-1".to_string()),
            ..Default::default()
        };
        let (needs_watch2, clear_pw2) = reconcile_startup_state(
            &mut st_bad_pw,
            "1.1.22-22",
            "linux",
            InstalledComponents {
                server: true,
                ui: false,
            },
            &tmp.0,
        );
        assert!(!needs_watch2);
        assert!(clear_pw2, "mật khẩu đã lưu sai phải bị yêu cầu xóa");
        assert_eq!(st_bad_pw.state, UpdatePhase::Failed);
        assert_eq!(st_bad_pw.error.as_deref(), Some("Mật khẩu không đúng"));
        assert_eq!(
            st_bad_pw.downloaded_version.as_deref(),
            Some("1.2.0-1"),
            "phải giữ bản đã tải để apply lại không cần tải lại"
        );
    }

    #[test]
    fn startup_requests_watcher_when_restarting_and_result_file_missing() {
        let tmp = TempDir::new("muop-upd-wait");
        let mut st = PersistedUpdateState {
            state: UpdatePhase::Restarting,
            apply_target_version: Some("1.2.0-1".to_string()),
            apply_result_file: Some(tmp.0.join(RESULT_FILE_NAME).to_string_lossy().into_owned()),
            ..Default::default()
        };
        let (needs_watch, clear_pw) = reconcile_startup_state(
            &mut st,
            "1.2.0-1",
            "linux",
            InstalledComponents {
                server: true,
                ui: false,
            },
            &tmp.0,
        );
        assert!(needs_watch);
        assert!(!clear_pw);
        assert_eq!(st.state, UpdatePhase::Restarting);
    }

    #[test]
    fn reconcile_success_rejects_stale_server_version_and_downgrades_incomplete_ready() {
        let tmp = TempDir::new("muop-upd-mismatch");
        fs::create_dir_all(tmp.0.join("1.1.25-25")).unwrap();
        fs::write(
            tmp.0.join("1.1.25-25/muop-agent-ui_1.1.25-25_amd64.deb"),
            b"ui",
        )
        .unwrap();

        let mut assets = BTreeMap::new();
        assets.insert(
            "linux-amd64-server".to_string(),
            Asset {
                file: "muop-agent-server_1.1.25-25_amd64.deb".to_string(),
                size: 128,
                sha256: "a".repeat(64),
            },
        );
        assets.insert(
            "linux-amd64-ui".to_string(),
            Asset {
                file: "muop-agent-ui_1.1.25-25_amd64.deb".to_string(),
                size: 2,
                sha256: "b".repeat(64),
            },
        );
        let manifest = Manifest {
            schema: 1,
            version: "1.1.25-25".to_string(),
            published_at: "2026-12-25T15:00:00Z".to_string(),
            notes: "1.1.25".to_string(),
            mandatory: false,
            min_supported_version: None,
            assets,
        };
        let ui_only = vec![crate::update::state::DownloadedAsset {
            key: "linux-amd64-ui".to_string(),
            file: "muop-agent-ui_1.1.25-25_amd64.deb".to_string(),
            size: 2,
            sha256: "b".repeat(64),
        }];

        // 1. Khi startup thấy Ready nhưng thiếu gói server -> hạ về Available và xóa tải dở
        let mut st_ready = PersistedUpdateState {
            state: UpdatePhase::Ready,
            manifest: Some(manifest.clone()),
            downloaded_version: Some("1.1.25-25".to_string()),
            downloaded_assets: ui_only.clone(),
            ..Default::default()
        };
        reconcile_startup_state(
            &mut st_ready,
            "1.1.24-24",
            "linux",
            InstalledComponents {
                server: true,
                ui: true,
            },
            &tmp.0,
        );
        assert_eq!(st_ready.state, UpdatePhase::Available);
        assert!(st_ready.downloaded_version.is_none());
        assert!(st_ready.downloaded_assets.is_empty());

        // 2. Khi apply.sh trả success nhưng server vẫn 1.1.24-24 < 1.1.25-25 -> báo Failed, không promote
        let mut st_apply = PersistedUpdateState {
            state: UpdatePhase::Installing,
            apply_target_version: Some("1.1.25-25".to_string()),
            downloaded_version: Some("1.1.25-25".to_string()),
            downloaded_assets: ui_only,
            ..Default::default()
        };
        let res = ApplyResultFile {
            status: "success".to_string(),
            version: "1.1.25-25".to_string(),
            error: String::new(),
            finished_at: "2026-12-25T15:25:00Z".to_string(),
        };
        let outcome = reconcile_apply_result_into_state(
            &mut st_apply,
            &res,
            "1.1.24-24",
            InstalledComponents {
                server: true,
                ui: true,
            },
            &tmp.0,
        );
        assert_eq!(
            outcome,
            ReconcileOutcome::Failed {
                clear_saved_password: false
            }
        );
        assert_eq!(st_apply.state, UpdatePhase::Failed);
        assert_eq!(st_apply.latest_version.as_deref(), Some("1.1.25-25"));
        assert!(
            st_apply
                .error
                .as_deref()
                .is_some_and(|e| e.contains("1.1.24-24") && e.contains("1.1.25-25")),
            "{:?}",
            st_apply.error
        );
        assert!(!tmp.0.join("current").exists());

        // 3. Máy chỉ cài UI (server=false) -> success vẫn về Idle như cũ
        let mut st_ui_only = PersistedUpdateState {
            state: UpdatePhase::Installing,
            apply_target_version: Some("1.1.25-25".to_string()),
            ..Default::default()
        };
        let outcome_ui = reconcile_apply_result_into_state(
            &mut st_ui_only,
            &res,
            "1.1.24-24",
            InstalledComponents {
                server: false,
                ui: true,
            },
            &tmp.0,
        );
        assert_eq!(outcome_ui, ReconcileOutcome::Success);
        assert_eq!(st_ui_only.state, UpdatePhase::Idle);
    }

    #[test]
    fn service_check_bad_sig_keeps_previous_state_and_apply_blocks_with_409() {
        use base64::{engine::general_purpose::STANDARD, Engine};
        use ed25519_dalek::{Signer, SigningKey};
        use sha2::{Digest, Sha256};
        use std::io::{Read, Write};
        use std::net::TcpListener;

        let tmp = TempDir::new("muop-upd-svc-e2e");
        let sk = SigningKey::from_bytes(&[11u8; 32]);
        let vk = sk.verifying_key();

        let payload = b"fake deb bytes for service test".to_vec();
        let sha = hex::encode(Sha256::digest(&payload));
        let manifest_json = serde_json::to_vec(&serde_json::json!({
            "schema": 1,
            "version": "1.2.0-1",
            "publishedAt": "2026-12-25T10:00:00Z",
            "notes": "Cập nhật mới",
            "mandatory": false,
            "assets": {
                "linux-amd64-server": {
                    "file": "muop-agent-server_1.2.0-1_amd64.deb",
                    "size": payload.len(),
                    "sha256": sha
                }
            }
        }))
        .unwrap();
        let good_sig = STANDARD.encode(sk.sign(&manifest_json).to_bytes());
        let bad_sig = STANDARD.encode([0u8; 64]);

        let sig_slot = Arc::new(Mutex::new(good_sig));
        let sig_srv = sig_slot.clone();
        let manifest_srv = manifest_json.clone();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        std::thread::spawn(move || {
            for stream in listener.incoming().take(10) {
                let Ok(mut s) = stream else { break };
                let mut buf = [0u8; 2048];
                let n = s.read(&mut buf).unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]);
                let path = req
                    .lines()
                    .next()
                    .and_then(|l| l.split_whitespace().nth(1))
                    .unwrap_or("/");
                let body: Vec<u8> = match path {
                    "/assets/downloads/latest.json" => manifest_srv.clone(),
                    "/assets/downloads/latest.json.sig" => {
                        sig_srv.lock().unwrap().as_bytes().to_vec()
                    }
                    _ => Vec::new(),
                };
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    body.len()
                );
                let _ = s.write_all(resp.as_bytes());
                let _ = s.write_all(&body);
            }
        });

        let (_layer, io) = socketioxide::SocketIo::builder().build_layer();
        let app_state = AppState::new(io.clone());

        let svc = Arc::new(UpdateService {
            inner: Mutex::new(ServiceInner {
                persisted: PersistedUpdateState::default(),
                config: UpdateConfig {
                    url: format!("http://{addr}"),
                    auto_check: true,
                },
                progress: None,
                download_handle: None,
                knobs: UpdateKnobs {
                    isolated: true,
                    apply_script: None,
                    fake_version: Some("1.1.22-22".to_string()),
                    fake_components: Some(InstalledComponents {
                        server: true,
                        ui: false,
                    }),
                    check_secs: None,
                },
                platform: "linux".to_string(),
                components: InstalledComponents {
                    server: true,
                    ui: false,
                },
                updates_root: tmp.0.clone(),
                result_watcher_active: false,
                persist_to_db: false,
                test_pubkey: Some(vk),
            }),
            io: Mutex::new(Some(io)),
            app_state: Mutex::new(Some(app_state.clone())),
        });

        // 1. Check hợp lệ -> available
        let st1 = svc.check_now_blocking();
        assert!(st1.ok);
        assert_eq!(st1.state, UpdatePhase::Available);
        assert_eq!(st1.latest_version.as_deref(), Some("1.2.0-1"));
        assert_eq!(st1.error, None);

        // 2. Check với chữ ký sai -> giữ nguyên state=available và có error
        *sig_slot.lock().unwrap() = bad_sig;
        let st2 = svc.check_now_blocking();
        assert!(!st2.ok);
        assert_eq!(st2.state, UpdatePhase::Available);
        assert!(
            st2.error.as_deref().is_some_and(|e| e.contains("Chữ ký")),
            "{:?}",
            st2.error
        );

        // 3. Đặt trạng thái ready + tạo file + đánh dấu lượt chat đang chạy -> apply trả 409 + blockedReason
        fs::create_dir_all(tmp.0.join("1.2.0-1")).unwrap();
        fs::write(
            tmp.0.join("1.2.0-1/muop-agent-server_1.2.0-1_amd64.deb"),
            &payload,
        )
        .unwrap();
        {
            let mut g = svc.inner.lock().unwrap();
            g.persisted.state = UpdatePhase::Ready;
            g.persisted.downloaded_version = Some("1.2.0-1".to_string());
            g.persisted.downloaded_assets = vec![crate::update::state::DownloadedAsset {
                key: "linux-amd64-server".to_string(),
                file: "muop-agent-server_1.2.0-1_amd64.deb".to_string(),
                size: payload.len() as u64,
                sha256: sha,
            }];
        }
        app_state.active_streams.lock().unwrap().insert(
            "conv-busy".to_string(),
            crate::models::ChatTurnStreamState {
                conversation_id: "conv-busy".to_string(),
                is_running: true,
                ..Default::default()
            },
        );

        let (code, resp) = svc.apply_blocking(ApplyRequest::default(), &app_state);
        assert_eq!(code, axum::http::StatusCode::CONFLICT);
        assert!(!resp.ok);
        assert!(
            resp.blocked_reason
                .as_deref()
                .is_some_and(|r| r.contains("lượt chat")),
            "{:?}",
            resp.blocked_reason
        );
    }
}
