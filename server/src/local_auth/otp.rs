//! Quản lý 6 chữ số OTP ghép cặp cục bộ trên máy local (chỉ nằm trong RAM, TTL 3 phút):
//! - Tối đa **1 challenge đang hoạt động** trên toàn máy tại một thời điểm (chống spam pop-up).
//! - Global Lockout (GAP #4): tối đa 3 challenge/10p toàn máy, tối đa 3 lần sai/challenge,
//!   và 5 lần sai tổng cộng/30p bất kể `device_id` -> khóa ghép cặp toàn máy 30 phút.
//! - Hiển thị 6 số qua 3 kênh cục bộ: Socket.IO `local-auth:pairing-request`, desktop notification, và tracing/CLI.

use crate::local_auth::server_key::compute_device_identity_hex;
use crate::local_auth::store::TrustedDevice;
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use chrono::Utc;
use ed25519_dalek::{Signature, Verifier, VerifyingKey};
use rand::Rng;
use serde::Serialize;
use serde_json::json;
use socketioxide::SocketIo;
use std::collections::VecDeque;
use std::sync::Mutex;
use std::time::{Duration, Instant};
use subtle::ConstantTimeEq;
use uuid::Uuid;

const OTP_TTL: Duration = Duration::from_secs(180);
const MAX_ATTEMPTS_PER_CHALLENGE: u32 = 3;
const MAX_CHALLENGES_PER_10M: usize = 3;
const MAX_GLOBAL_FAILURES_PER_30M: usize = 5;
const GLOBAL_LOCKOUT_DURATION: Duration = Duration::from_secs(30 * 60);

#[derive(Clone)]
pub struct PendingChallenge {
    pub challenge_id: String,
    pub otp_code: String,
    pub device_id: String,
    pub user_id: String,
    pub email: String,
    pub device_name: String,
    pub platform: String,
    pub os_device_id: String,
    pub actor_ip: String,
    pub ed25519_pubkey_b64: String,
    pub attempts: u32,
    pub expires_at: Instant,
    pub expires_at_unix: i64,
}

/// Dữ liệu hiển thị cục bộ trên máy local (GỒM mã 6 số OTP — chỉ trả cho UI/CLI local, KHÔNG gửi qua Proxy!)
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalOtpDisplay {
    pub challenge_id: String,
    pub otp_code: String,
    pub device_id: String,
    pub device_name: String,
    pub platform: String,
    pub email: String,
    pub actor_ip: String,
    pub expires_at: i64,
    pub remaining_secs: i64,
}

struct OtpState {
    active: Option<PendingChallenge>,
    challenge_times: VecDeque<Instant>,
    global_failures: VecDeque<Instant>,
    locked_until: Option<Instant>,
}

pub struct LocalOtpManager {
    io: SocketIo,
    state: Mutex<OtpState>,
}

impl LocalOtpManager {
    pub fn new(io: SocketIo) -> Self {
        Self {
            io,
            state: Mutex::new(OtpState {
                active: None,
                challenge_times: VecDeque::new(),
                global_failures: VecDeque::new(),
                locked_until: None,
            }),
        }
    }

    /// Xem mã OTP hiện tại (chỉ gọi từ API cục bộ hoặc CLI `muop-agent-server local-otp`)
    pub fn current_display(&self) -> Option<LocalOtpDisplay> {
        let now = Instant::now();
        let mut g = self.state.lock().unwrap();
        if let Some(ch) = &g.active {
            if now >= ch.expires_at {
                g.active = None;
                return None;
            }
            return Some(to_display(ch, now));
        }
        None
    }

    /// Chủ máy bấm "Từ chối ngay" tại máy local
    pub fn reject_active(&self) -> bool {
        let mut g = self.state.lock().unwrap();
        let existed = g.active.take().is_some();
        drop(g);
        if existed {
            self.emit_cleared("rejected");
        }
        existed
    }

    pub fn clear_active(&self) {
        self.state.lock().unwrap().active = None;
        self.emit_cleared("cleared");
    }

    /// Tạo challenge 6 số OTP mới (chỉ trả `challenge_id` + `expires_in_secs` về Native App, TUYỆT ĐỐI KHÔNG trả mã 6 số!)
    #[allow(clippy::too_many_arguments)]
    pub fn start_challenge(
        &self,
        device_id: String,
        user_id: String,
        email: String,
        device_name: String,
        platform: String,
        os_device_id: String,
        actor_ip: String,
        ed25519_pubkey_b64: String,
    ) -> Result<(String, u64), (axum::http::StatusCode, String, String)> {
        // Xác thực khóa công khai Ed25519 hợp lệ ngay từ đầu
        let pub_bytes = URL_SAFE_NO_PAD
            .decode(ed25519_pubkey_b64.trim())
            .map_err(|_| {
                (
                    axum::http::StatusCode::BAD_REQUEST,
                    "INVALID_PUBKEY".into(),
                    "Khóa công khai Ed25519 sai định dạng base64url".into(),
                )
            })?;
        let pub_arr: [u8; 32] = pub_bytes.try_into().map_err(|_| {
            (
                axum::http::StatusCode::BAD_REQUEST,
                "INVALID_PUBKEY".into(),
                "Khóa công khai Ed25519 phải đúng 32 byte".into(),
            )
        })?;
        if VerifyingKey::from_bytes(&pub_arr).is_err() {
            return Err((
                axum::http::StatusCode::BAD_REQUEST,
                "INVALID_PUBKEY".into(),
                "Khóa công khai Ed25519 không hợp lệ".into(),
            ));
        }

        let now = Instant::now();
        let now_unix = Utc::now().timestamp();
        let mut g = self.state.lock().unwrap();

        if let Some(until) = g.locked_until {
            if let Some(rem) = until.checked_duration_since(now) {
                return Err((
                    axum::http::StatusCode::TOO_MANY_REQUESTS,
                    "LOCAL_PAIRING_LOCKED".into(),
                    format!(
                        "Chức năng ghép cặp tạm khóa do nhập sai nhiều lần (thử lại sau {} giây)",
                        rem.as_secs().max(1)
                    ),
                ));
            }
            g.locked_until = None;
        }

        if let Some(existing) = &g.active {
            if now < existing.expires_at {
                // Nếu cùng 1 thiết bị đang chờ ghép cặp thì không tạo mã mới tràn màn hình
                if existing.device_id == device_id {
                    let rem = existing.expires_at.duration_since(now).as_secs().max(1);
                    return Ok((existing.challenge_id.clone(), rem));
                }
                return Err((
                    axum::http::StatusCode::CONFLICT,
                    "PAIRING_IN_PROGRESS".into(),
                    "Máy chủ local đang có yêu cầu ghép cặp khác chờ xác nhận".into(),
                ));
            }
            g.active = None;
        }

        while let Some(&front) = g.challenge_times.front() {
            if now.duration_since(front) >= Duration::from_secs(600) {
                g.challenge_times.pop_front();
            } else {
                break;
            }
        }
        if g.challenge_times.len() >= MAX_CHALLENGES_PER_10M {
            return Err((
                axum::http::StatusCode::TOO_MANY_REQUESTS,
                "CHALLENGE_RATE_LIMITED".into(),
                "Quá nhiều yêu cầu tạo mã ghép cặp trong 10 phút, vui lòng chờ".into(),
            ));
        }
        g.challenge_times.push_back(now);

        let code_num: u32 = rand::thread_rng().gen_range(0..1_000_000);
        let otp_code = format!("{code_num:06}");
        let challenge_id = Uuid::new_v4().to_string();
        let ch = PendingChallenge {
            challenge_id: challenge_id.clone(),
            otp_code: otp_code.clone(),
            device_id,
            user_id,
            email: email.clone(),
            device_name: device_name.clone(),
            platform,
            os_device_id,
            actor_ip: actor_ip.clone(),
            ed25519_pubkey_b64,
            attempts: 0,
            expires_at: now + OTP_TTL,
            expires_at_unix: now_unix + OTP_TTL.as_secs() as i64,
        };
        let otp_view = to_display(&ch, now);
        g.active = Some(ch);
        drop(g);

        // Phát mã 6 số lên 3 kênh cục bộ (App local, System Tray notification, và log/CLI)
        tracing::warn!(
            "🔐 [LOCAL PAIRING OTP] Thiết bị '{}' ({}) từ IP {} xin ghép cặp — MÃ 6 SỐ: {} (hiệu lực 3 phút)",
            otp_view.device_name,
            otp_view.email,
            otp_view.actor_ip,
            otp_view.otp_code
        );
        if let Some(ns) = self.io.of("/") {
            let _ = ns
                .to("local-only")
                .emit("local-auth:pairing-request", &otp_view);
        }
        spawn_desktop_notification(&otp_view);
        // Cập nhật ngay menu System Tray để hiển thị mã 6 số OTP + lên lịch dọn khi hết hạn 3 phút
        crate::infra::tray::refresh();
        if let Ok(handle) = tokio::runtime::Handle::try_current() {
            handle.spawn(async move {
                tokio::time::sleep(OTP_TTL + Duration::from_secs(1)).await;
                crate::infra::tray::refresh();
            });
        }

        Ok((challenge_id, OTP_TTL.as_secs()))
    }

    /// Xác minh 6 số OTP + chữ ký Proof-of-Possession Ed25519 (`Ed25519_Sign(challenge_id + "\n" + otp + "\n" + pubkey_b64)`).
    /// Thành công -> trả `TrustedDevice` (và xóa OTP khỏi RAM ngay lập tức!).
    pub fn verify_challenge(
        &self,
        device_id: &str,
        challenge_id: &str,
        otp_code: &str,
        proof_sig_b64: &str,
    ) -> Result<TrustedDevice, (axum::http::StatusCode, String, String)> {
        let now = Instant::now();
        let mut g = self.state.lock().unwrap();

        if let Some(until) = g.locked_until {
            if let Some(rem) = until.checked_duration_since(now) {
                return Err((
                    axum::http::StatusCode::TOO_MANY_REQUESTS,
                    "LOCAL_PAIRING_LOCKED".into(),
                    format!(
                        "Ghép cặp tạm khóa do sai nhiều lần (thử lại sau {}s)",
                        rem.as_secs().max(1)
                    ),
                ));
            }
            g.locked_until = None;
        }

        let Some(ch) = g.active.as_mut() else {
            return Err((
                axum::http::StatusCode::NOT_FOUND,
                "CHALLENGE_EXPIRED".into(),
                "Không có mã xác nhận nào đang hoạt động hoặc mã đã hết hạn/bị từ chối".into(),
            ));
        };
        if now >= ch.expires_at {
            g.active = None;
            drop(g);
            self.emit_cleared("expired");
            return Err((
                axum::http::StatusCode::GONE,
                "CHALLENGE_EXPIRED".into(),
                "Mã 6 số trên máy local đã hết hạn (3 phút), vui lòng tạo mã mới".into(),
            ));
        }
        if ch.challenge_id != challenge_id || ch.device_id != device_id {
            return Err((
                axum::http::StatusCode::FORBIDDEN,
                "CHALLENGE_MISMATCH".into(),
                "Mã phiên ghép cặp không khớp thiết bị".into(),
            ));
        }

        let clean_otp: String = otp_code.chars().filter(|c| c.is_ascii_digit()).collect();
        let otp_matches: bool =
            clean_otp.len() == 6 && clean_otp.as_bytes().ct_eq(ch.otp_code.as_bytes()).into();

        if !otp_matches {
            ch.attempts += 1;
            let cancel_now = ch.attempts >= MAX_ATTEMPTS_PER_CHALLENGE;
            if cancel_now {
                g.active = None;
            }
            // Global failure tracking (5 lần sai toàn cục / 30p -> khóa toàn máy 30p!)
            while let Some(&front) = g.global_failures.front() {
                if now.duration_since(front) >= Duration::from_secs(30 * 60) {
                    g.global_failures.pop_front();
                } else {
                    break;
                }
            }
            g.global_failures.push_back(now);
            let locked = g.global_failures.len() >= MAX_GLOBAL_FAILURES_PER_30M;
            if locked {
                g.locked_until = Some(now + GLOBAL_LOCKOUT_DURATION);
                g.active = None;
            }
            drop(g);
            if cancel_now || locked {
                self.emit_cleared(if locked { "locked" } else { "failed" });
            }
            let msg = if locked {
                "Nhập sai mã 6 số quá nhiều lần — máy chủ local đã tạm khóa ghép cặp 30 phút"
                    .to_string()
            } else if cancel_now {
                "Sai mã 6 số 3 lần — mã đã bị hủy, vui lòng tạo yêu cầu mới".to_string()
            } else {
                "Mã 6 số không chính xác".to_string()
            };
            return Err((
                axum::http::StatusCode::UNAUTHORIZED,
                "INVALID_LOCAL_OTP".into(),
                msg,
            ));
        }

        // Xác minh Proof-of-Possession: thiết bị thực sự giữ Private Key Ed25519 tương ứng với `ed25519_pubkey_b64`
        let pub_bytes = URL_SAFE_NO_PAD
            .decode(&ch.ed25519_pubkey_b64)
            .map_err(|_| {
                (
                    axum::http::StatusCode::INTERNAL_SERVER_ERROR,
                    "PUBKEY_ERROR".into(),
                    "Khóa công khai bị hỏng".into(),
                )
            })?;
        let vk =
            VerifyingKey::from_bytes(&pub_bytes.clone().try_into().unwrap()).map_err(|_| {
                (
                    axum::http::StatusCode::INTERNAL_SERVER_ERROR,
                    "PUBKEY_ERROR".into(),
                    "Khóa công khai không hợp lệ".into(),
                )
            })?;
        let sig_bytes = URL_SAFE_NO_PAD.decode(proof_sig_b64.trim()).map_err(|_| {
            (
                axum::http::StatusCode::UNAUTHORIZED,
                "INVALID_POP_SIG".into(),
                "Chữ ký xác minh khóa thiết bị sai định dạng".into(),
            )
        })?;
        let sig_arr: [u8; 64] = sig_bytes.try_into().map_err(|_| {
            (
                axum::http::StatusCode::UNAUTHORIZED,
                "INVALID_POP_SIG".into(),
                "Chữ ký Ed25519 phải đúng 64 byte".into(),
            )
        })?;
        let sig = Signature::from_bytes(&sig_arr);
        let pop_msg = format!(
            "{}\n{}\n{}",
            ch.challenge_id, clean_otp, ch.ed25519_pubkey_b64
        );
        if vk.verify(pop_msg.as_bytes(), &sig).is_err() {
            return Err((
                axum::http::StatusCode::UNAUTHORIZED,
                "INVALID_POP_SIG".into(),
                "Chữ ký xác minh quyền sở hữu khóa Ed25519 thất bại".into(),
            ));
        }

        // Khớp cả 6 số OTP lẫn chữ ký Ed25519 -> xóa OTP khỏi RAM ngay (dùng đúng 1 lần!)
        let done = g.active.take().unwrap();
        g.global_failures.clear();
        drop(g);
        self.emit_cleared("paired");

        let now_unix = Utc::now().timestamp();
        let device_identity_hex =
            compute_device_identity_hex(&done.device_id, &done.os_device_id, &pub_bytes);
        Ok(TrustedDevice {
            device_id: done.device_id,
            user_id: done.user_id,
            email: done.email,
            name: done.device_name,
            platform: done.platform,
            device_identity_hex,
            ed25519_pubkey_b64: done.ed25519_pubkey_b64,
            paired_at: now_unix,
            last_used_at: now_unix,
        })
    }

    fn emit_cleared(&self, reason: &str) {
        if let Some(ns) = self.io.of("/") {
            let _ = ns
                .to("local-only")
                .emit("local-auth:pairing-cleared", &json!({ "reason": reason }));
        }
        crate::infra::tray::refresh();
    }
}

fn to_display(ch: &PendingChallenge, now: Instant) -> LocalOtpDisplay {
    LocalOtpDisplay {
        challenge_id: ch.challenge_id.clone(),
        otp_code: ch.otp_code.clone(),
        device_id: ch.device_id.clone(),
        device_name: ch.device_name.clone(),
        platform: ch.platform.clone(),
        email: ch.email.clone(),
        actor_ip: ch.actor_ip.clone(),
        expires_at: ch.expires_at_unix,
        remaining_secs: ch.expires_at.saturating_duration_since(now).as_secs() as i64,
    }
}

fn spawn_desktop_notification(display: &LocalOtpDisplay) {
    #[cfg(test)]
    {
        let _ = display;
        return;
    }
    #[cfg(not(test))]
    {
        let Ok(handle) = tokio::runtime::Handle::try_current() else {
            return;
        };
        let title = "Mướp Agent — Mã ghép cặp thiết bị từ xa";
        let body = format!(
            "Thiết bị '{}' ({}) từ IP {}\nMã xác nhận 6 số: {} (hiệu lực 3 phút)",
            display.device_name, display.email, display.actor_ip, display.otp_code
        );
        handle.spawn(async move {
            #[cfg(target_os = "linux")]
            {
                let _ = tokio::process::Command::new("notify-send")
                    .args(["-u", "critical", "-a", "Muop Agent", title, &body])
                    .status()
                    .await;
            }
            #[cfg(target_os = "macos")]
            {
                let script = format!(
                    "display notification \"{}\" with title \"{}\"",
                    body.replace('"', "\\\"").replace('\n', " - "),
                    title
                );
                let _ = tokio::process::Command::new("osascript")
                    .args(["-e", &script])
                    .status()
                    .await;
            }
        });
    }
}
