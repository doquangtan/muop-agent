//! Phát hiện và lưu trạng thái cần xác minh tài khoản Antigravity (`VALIDATION_REQUIRED` / Verification Required).
//!
//! Khi Google trả HTTP 403 `PERMISSION_DENIED` với `reason: "VALIDATION_REQUIRED"`, phản hồi JSON
//! chứa `validation_url` (link `https://accounts.google.com/...`) để người dùng tự mở trình duyệt
//! xác minh tài khoản. Module này bóc tách URL từ:
//! - phản hồi JSON của API Google (`oauth::fetch_quota` / `probe_verification`);
//! - thông báo lỗi / JSON-RPC error của `agy acp`;
//! - log gần nhất của `agy` (`~/.gemini/antigravity/log/acp-server-*.log`, `cli-*.log`).

use crate::agy_account::AccountKey;
use chrono::Utc;
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard, OnceLock};
use std::time::{Duration, SystemTime};

/// Thông tin yêu cầu xác minh tài khoản Antigravity hiện hành
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AgyVerificationRequired {
    /// Đường dẫn xác minh Google để người dùng mở trong trình duyệt (có thể rỗng nếu chưa trích được URL)
    pub url: String,
    /// Thông điệp lỗi gốc (ví dụ "Verify your account to continue.")
    pub message: String,
    /// Nhãn nút gốc từ Google (ví dụ "Verify your account")
    pub link_text: String,
    /// Thời điểm phát hiện (RFC3339 UTC)
    pub detected_at: String,
}

impl AgyVerificationRequired {
    pub fn display_message(&self) -> String {
        if self.message.trim().is_empty() {
            "Cần xác minh tài khoản Antigravity (Verification Required).".to_string()
        } else {
            format!(
                "Cần xác minh tài khoản Antigravity (Verification Required): {}",
                self.message.trim()
            )
        }
    }
}

/// Trạng thái xác minh hiện tại theo từng tài khoản agy (không có mục khi bình thường)
static CURRENT_BY_ACCOUNT: OnceLock<Mutex<HashMap<AccountKey, AgyVerificationRequired>>> =
    OnceLock::new();

/// Sai số thời gian quanh mốc bắt đầu lượt khi tìm log agy
const LOG_TIME_MARGIN: Duration = Duration::from_secs(120);
/// Chỉ đọc phần đuôi tối đa của mỗi file log để không tốn bộ nhớ
const MAX_LOG_READ_BYTES: usize = 512 * 1024;
/// Số file log mới nhất cần quét
const MAX_LOG_FILES: usize = 15;

fn slots() -> MutexGuard<'static, HashMap<AccountKey, AgyVerificationRequired>> {
    CURRENT_BY_ACCOUNT
        .get_or_init(|| Mutex::new(HashMap::new()))
        .lock()
        .unwrap_or_else(|e| e.into_inner())
}

/// Trạng thái cần xác minh hiện tại của tài khoản Main (None nếu bình thường)
pub fn current() -> Option<AgyVerificationRequired> {
    current_for(&AccountKey::Main)
}

/// Trạng thái cần xác minh hiện tại của một tài khoản cụ thể (None nếu bình thường)
pub fn current_for(account: &AccountKey) -> Option<AgyVerificationRequired> {
    slots().get(account).cloned()
}

/// Ghi nhận trạng thái cần xác minh cho tài khoản Main. Trả về `true` nếu URL hoặc thông điệp thay đổi.
#[allow(dead_code)]
pub fn set(info: AgyVerificationRequired) -> bool {
    set_for(&AccountKey::Main, info)
}

/// Ghi nhận trạng thái cần xác minh cho một tài khoản cụ thể. Trả về `true` nếu URL hoặc thông điệp thay đổi.
pub fn set_for(account: &AccountKey, info: AgyVerificationRequired) -> bool {
    let mut guard = slots();
    let prev = guard.get(account);
    let changed = match prev {
        Some(prev) => prev.url != info.url || prev.message != info.message,
        None => true,
    };
    // Giữ lại URL cũ nếu bản mới không có URL (ví dụ log 403 không in JSON body)
    let next = if info.url.is_empty() {
        if let Some(prev) = prev {
            if !prev.url.is_empty() {
                AgyVerificationRequired {
                    url: prev.url.clone(),
                    ..info
                }
            } else {
                info
            }
        } else {
            info
        }
    } else {
        info
    };
    guard.insert(account.clone(), next);
    changed
}

/// Xóa trạng thái cần xác minh của tài khoản Main (khi xác minh xong, đăng xuất, hoặc agy hoạt động lại).
/// Trả về `true` nếu trước đó đang có cảnh báo.
#[allow(dead_code)]
pub fn clear() -> bool {
    clear_for(&AccountKey::Main)
}

/// Xóa trạng thái cần xác minh của một tài khoản cụ thể. Trả về `true` nếu trước đó đang có cảnh báo.
pub fn clear_for(account: &AccountKey) -> bool {
    slots().remove(account).is_some()
}

/// Văn bản lỗi có dấu hiệu Google/agy yêu cầu xác minh tài khoản không
pub fn is_verification_error_text(text: &str) -> bool {
    let low = text.to_lowercase();
    low.contains("validation_required")
        || low.contains("verification required")
        || low.contains("verify your account")
}

/// Bóc thông tin xác minh từ JSON lỗi của Google RPC (`{"error": {"code": 403, "details": [...]}}`).
pub fn parse_google_error_json(root: &Value) -> Option<AgyVerificationRequired> {
    let err = root.get("error").unwrap_or(root);
    let top_msg = err
        .get("message")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_string();

    let mut is_validation = is_verification_error_text(&top_msg);
    let mut url = String::new();
    let mut message = top_msg.clone();
    let mut link_text = String::new();
    let mut fallback_help_url = String::new();

    if let Some(details) = err.get("details").and_then(Value::as_array) {
        for item in details {
            let reason = item.get("reason").and_then(Value::as_str).unwrap_or("");
            if reason.eq_ignore_ascii_case("VALIDATION_REQUIRED") {
                is_validation = true;
            }
            if let Some(meta) = item.get("metadata").and_then(Value::as_object) {
                if let Some(u) = meta
                    .get("validation_url")
                    .or_else(|| meta.get("validationUrl"))
                    .or_else(|| meta.get("appeal_url"))
                    .or_else(|| meta.get("appealUrl"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| is_http_url(s))
                {
                    is_validation = true;
                    if url.is_empty() {
                        url = u.to_string();
                    }
                }
                if let Some(m) = meta
                    .get("validation_error_message")
                    .or_else(|| meta.get("validationErrorMessage"))
                    .or_else(|| meta.get("uiMessage"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    message = m.to_string();
                }
                if let Some(t) = meta
                    .get("validation_url_link_text")
                    .or_else(|| meta.get("validationUrlLinkText"))
                    .or_else(|| meta.get("appeal_url_link_text"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    if link_text.is_empty() {
                        link_text = t.to_string();
                    }
                }
            }
            if let Some(links) = item.get("links").and_then(Value::as_array) {
                for link in links {
                    let Some(u) = link
                        .get("url")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| is_http_url(s))
                    else {
                        continue;
                    };
                    let desc = link
                        .get("description")
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .trim();
                    let desc_low = desc.to_lowercase();
                    let is_primary = u.starts_with("https://accounts.google.com/")
                        || desc_low.contains("verify")
                        || desc_low.contains("appeal");
                    if is_primary {
                        if fallback_help_url.is_empty() {
                            fallback_help_url = u.to_string();
                        }
                        if link_text.is_empty() && !desc.is_empty() {
                            link_text = desc.to_string();
                        }
                    }
                }
            }
        }
    }

    if url.is_empty() {
        url = fallback_help_url;
    }
    if !is_validation {
        return None;
    }
    Some(AgyVerificationRequired {
        url,
        message: if message.is_empty() {
            "Verify your account to continue.".to_string()
        } else {
            message
        },
        link_text: if link_text.is_empty() {
            "Verify your account".to_string()
        } else {
            link_text
        },
        detected_at: Utc::now().to_rfc3339(),
    })
}

/// Bóc thông tin xác minh từ chuỗi lỗi / log / stderr / JSON-RPC bất kỳ
pub fn parse_from_text(text: &str) -> Option<AgyVerificationRequired> {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return None;
    }
    // Thử parse trực tiếp nếu toàn chuỗi là JSON
    if trimmed.starts_with('{') {
        if let Ok(val) = serde_json::from_str::<Value>(trimmed) {
            if let Some(info) = parse_google_error_json(&val) {
                return Some(info);
            }
        }
    }
    // Trích trường `"validation_url": "..."` trong JSON lồng trong chuỗi
    if let Some(info) = extract_validation_fields_from_log_text(trimmed) {
        return Some(info);
    }
    if !is_verification_error_text(trimmed) {
        return None;
    }
    let url = extract_best_url(trimmed).unwrap_or_default();
    let first_line = trimmed
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .unwrap_or("Verify your account to continue.");
    Some(AgyVerificationRequired {
        url,
        message: first_line.chars().take(240).collect(),
        link_text: "Verify your account".to_string(),
        detected_at: Utc::now().to_rfc3339(),
    })
}

/// Tìm lỗi `VALIDATION_REQUIRED` / `Verify your account` trong thư mục log agy (`~/.gemini/antigravity/log`).
///
/// - Khi `cid` là `Some`: xác nhận có log chứa `cid` gặp lỗi `Verify your account` / `VALIDATION_REQUIRED`
///   sau mốc `since - LOG_TIME_MARGIN`. Nếu chính file đó không in JSON body (trường hợp `streamGenerateContent`
///   của `agy acp`), ghép URL từ file log gần nhất khác trong cùng khoảng thời gian (ví dụ `retrieveUserQuotaSummary`).
/// - Khi `cid` là `None`: lấy bản ghi `VALIDATION_REQUIRED` có URL mới nhất sau `since - LOG_TIME_MARGIN`.
#[allow(dead_code)]
pub fn find_recent_in_logs(
    since: SystemTime,
    cid: Option<&str>,
) -> Option<AgyVerificationRequired> {
    find_recent_in_logs_for(&AccountKey::Main, since, cid)
}

/// Tìm lỗi `VALIDATION_REQUIRED` trong thư mục log của đúng tài khoản (`Main` hoặc `Sandbox`).
pub fn find_recent_in_logs_for(
    account: &AccountKey,
    since: SystemTime,
    cid: Option<&str>,
) -> Option<AgyVerificationRequired> {
    let dir = account.log_dir().ok()?;
    find_recent_in_log_dir(&dir, since, cid)
}

pub(crate) fn find_recent_in_log_dir(
    dir: &Path,
    since: SystemTime,
    cid: Option<&str>,
) -> Option<AgyVerificationRequired> {
    let cutoff = since.checked_sub(LOG_TIME_MARGIN).unwrap_or(since);
    let mut files: Vec<(SystemTime, PathBuf)> = fs::read_dir(dir)
        .ok()?
        .flatten()
        .filter_map(|entry| {
            let name = entry.file_name().to_string_lossy().into_owned();
            if !(name.starts_with("acp-server-") || name.starts_with("cli-"))
                || !name.ends_with(".log")
            {
                return None;
            }
            let path = entry.path();
            let modified = entry.metadata().ok()?.modified().ok()?;
            (modified >= cutoff).then_some((modified, path))
        })
        .collect();
    // Quét mới nhất trước
    files.sort_by(|a, b| b.0.cmp(&a.0));

    let mut cid_verified_error = false;
    let mut best_with_url: Option<AgyVerificationRequired> = None;

    for (_, path) in files.iter().take(MAX_LOG_FILES) {
        let Ok(bytes) = fs::read(path) else {
            continue;
        };
        let start = bytes.len().saturating_sub(MAX_LOG_READ_BYTES);
        let text = String::from_utf8_lossy(&bytes[start..]);

        if let Some(target_cid) = cid {
            if text.contains(target_cid) && is_verification_error_text(&text) {
                cid_verified_error = true;
            }
        }
        if best_with_url.is_none() {
            if let Some(info) = extract_validation_fields_from_log_text(&text) {
                if !info.url.is_empty() {
                    best_with_url = Some(info);
                }
            }
        }
        // Đã đủ cả xác nhận theo cid lẫn URL thì dừng sớm
        if best_with_url.is_some() && (cid.is_none() || cid_verified_error) {
            break;
        }
    }

    match cid {
        Some(_) => {
            if !cid_verified_error {
                return None;
            }
            Some(best_with_url.unwrap_or_else(|| AgyVerificationRequired {
                url: String::new(),
                message: "Verify your account to continue.".to_string(),
                link_text: "Verify your account".to_string(),
                detected_at: Utc::now().to_rfc3339(),
            }))
        }
        None => best_with_url,
    }
}

/// Trích `validation_url` (mới nhất trong file) từ đoạn log chứa JSON lỗi Google RPC
fn extract_validation_fields_from_log_text(text: &str) -> Option<AgyVerificationRequired> {
    static URL_RE: OnceLock<Regex> = OnceLock::new();
    static MSG_RE: OnceLock<Regex> = OnceLock::new();
    static LINK_TEXT_RE: OnceLock<Regex> = OnceLock::new();

    if !text.contains("validation_url") && !text.contains("VALIDATION_REQUIRED") {
        return None;
    }
    let url_re = URL_RE.get_or_init(|| {
        Regex::new(r#""(?:validation_url|validationUrl|appeal_url)"\s*:\s*"([^"]+)""#).unwrap()
    });
    let msg_re = MSG_RE.get_or_init(|| {
        Regex::new(r#""(?:validation_error_message|validationErrorMessage)"\s*:\s*"([^"]+)""#)
            .unwrap()
    });
    let link_re = LINK_TEXT_RE.get_or_init(|| {
        Regex::new(r#""(?:validation_url_link_text|validationUrlLinkText|appeal_url_link_text)"\s*:\s*"([^"]+)""#)
            .unwrap()
    });

    // Lấy lần xuất hiện cuối cùng trong log (mới nhất)
    let raw_url = url_re
        .captures_iter(text)
        .last()
        .and_then(|c| c.get(1))
        .map(|m| unescape_json_str(m.as_str()))
        .filter(|s| is_http_url(s))?;

    let message = msg_re
        .captures_iter(text)
        .last()
        .and_then(|c| c.get(1))
        .map(|m| unescape_json_str(m.as_str()))
        .unwrap_or_else(|| "Verify your account to continue.".to_string());

    let link_text = link_re
        .captures_iter(text)
        .last()
        .and_then(|c| c.get(1))
        .map(|m| unescape_json_str(m.as_str()))
        .unwrap_or_else(|| "Verify your account".to_string());

    Some(AgyVerificationRequired {
        url: raw_url,
        message,
        link_text,
        detected_at: Utc::now().to_rfc3339(),
    })
}

fn unescape_json_str(s: &str) -> String {
    serde_json::from_str::<String>(&format!("\"{s}\"")).unwrap_or_else(|_| s.to_string())
}

fn is_http_url(s: &str) -> bool {
    s.starts_with("https://") || s.starts_with("http://")
}

/// Trích URL tốt nhất trong chuỗi lỗi (ưu tiên `accounts.google.com`, bỏ link `support.google.com` nếu có link chính)
fn extract_best_url(text: &str) -> Option<String> {
    static HTTP_RE: OnceLock<Regex> = OnceLock::new();
    let re = HTTP_RE.get_or_init(|| Regex::new(r#"https?://[^\s"'<>)\]]+"#).unwrap());
    let mut urls: Vec<String> = re
        .find_iter(text)
        .map(|m| {
            m.as_str()
                .trim_end_matches(|c: char| matches!(c, '.' | ',' | ';' | ':' | '!'))
                .to_string()
        })
        .filter(|u| is_http_url(u))
        .collect();
    if urls.is_empty() {
        return None;
    }
    if let Some(google) = urls
        .iter()
        .find(|u| u.starts_with("https://accounts.google.com/"))
    {
        return Some(google.clone());
    }
    if let Some(non_help) = urls
        .iter()
        .find(|u| !u.starts_with("https://support.google.com/"))
    {
        return Some(non_help.clone());
    }
    Some(urls.remove(0))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn parses_real_google_validation_required_payload() {
        let body = json!({
            "error": {
                "code": 403,
                "message": "Verify your account to continue.",
                "status": "PERMISSION_DENIED",
                "details": [
                    {
                        "@type": "type.googleapis.com/google.rpc.ErrorInfo",
                        "reason": "VALIDATION_REQUIRED",
                        "domain": "cloudcode-pa.googleapis.com",
                        "metadata": {
                            "validation_error_message": "Verify your account to continue.",
                            "validation_url_link_text": "Verify your account",
                            "validation_url": "https://accounts.google.com/v3/signin/continue?plt=abc123&continue=https://developers.google.com/gemini-code-assist/auth/auth_success_gemini",
                            "validation_learn_more_url": "https://support.google.com/accounts?p=al_alert"
                        }
                    },
                    {
                        "@type": "type.googleapis.com/google.rpc.Help",
                        "links": [
                            {
                                "description": "Verify your account",
                                "url": "https://accounts.google.com/v3/signin/continue?plt=abc123"
                            }
                        ]
                    }
                ]
            }
        });
        let info = parse_google_error_json(&body).expect("phải nhận ra VALIDATION_REQUIRED");
        assert!(info
            .url
            .starts_with("https://accounts.google.com/v3/signin/continue?plt=abc123"));
        assert_eq!(info.message, "Verify your account to continue.");
        assert_eq!(info.link_text, "Verify your account");
    }

    #[test]
    fn falls_back_to_help_links_when_metadata_lacks_url() {
        let body = json!({
            "error": {
                "code": 403,
                "message": "Verify your account to continue.",
                "details": [
                    {
                        "@type": "type.googleapis.com/google.rpc.Help",
                        "links": [
                            { "description": "Learn more", "url": "https://support.google.com/accounts?p=al_alert" },
                            { "description": "Verify your account", "url": "https://accounts.google.com/v3/signin/continue?plt=xyz" }
                        ]
                    }
                ]
            }
        });
        let info = parse_google_error_json(&body).expect("phải lấy URL từ Help.links");
        assert_eq!(
            info.url,
            "https://accounts.google.com/v3/signin/continue?plt=xyz"
        );
    }

    #[test]
    fn ignores_non_validation_403_errors() {
        let body = json!({
            "error": {
                "code": 403,
                "message": "Subscription required",
                "details": [{ "reason": "SUBSCRIPTION_REQUIRED" }]
            }
        });
        assert!(parse_google_error_json(&body).is_none());
    }

    #[test]
    fn parses_verification_required_from_plain_text_with_url() {
        let text = "Verification Required: Please verify your account at https://accounts.google.com/v3/signin/continue?plt=test123.";
        let info = parse_from_text(text).expect("phải bắt được text");
        assert_eq!(
            info.url,
            "https://accounts.google.com/v3/signin/continue?plt=test123"
        );
    }

    #[test]
    fn finds_validation_url_across_sibling_acp_logs_for_conversation() {
        let dir = std::env::temp_dir().join(format!("muop-verif-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();

        // Log lượt chat chỉ có cid + dòng lỗi 403 (không có JSON body)
        fs::write(
            dir.join("acp-server-20261209_144153-1.log"),
            "Loading/Resuming session: conv-123\n\
             E1209 14:41:56 errorreport.go:282] PERMISSION_DENIED (code 403): Verify your account to continue.\n",
        )
        .unwrap();
        // Log kế bên của quota/acp có JSON body chứa validation_url
        fs::write(
            dir.join("acp-server-20261209_144156-2.log"),
            "Failed to make code assist backend request:\n\
             {\"error\":{\"details\":[{\"reason\":\"VALIDATION_REQUIRED\",\"metadata\":{\"validation_url\":\"https://accounts.google.com/v3/signin/continue?plt=fresh999\",\"validation_error_message\":\"Verify your account to continue.\"}}]}}\n",
        )
        .unwrap();

        let now = SystemTime::now();
        let found = find_recent_in_log_dir(&dir, now, Some("conv-123"))
            .expect("phải ghép được URL từ log kế bên");
        assert_eq!(
            found.url,
            "https://accounts.google.com/v3/signin/continue?plt=fresh999"
        );
        // Conversation không gặp lỗi 403 thì không bị gắn nhầm
        assert!(find_recent_in_log_dir(&dir, now, Some("other-conv")).is_none());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn verification_state_is_isolated_per_account() {
        let a = AccountKey::Sandbox(format!("verif-a-{}", std::process::id()));
        let b = AccountKey::Sandbox(format!("verif-b-{}", std::process::id()));
        let _ = clear_for(&a);
        let _ = clear_for(&b);

        let info_a = AgyVerificationRequired {
            url: "https://accounts.google.com/v3/signin/continue?plt=a".to_string(),
            message: "Verify A".to_string(),
            link_text: "Verify".to_string(),
            detected_at: Utc::now().to_rfc3339(),
        };
        assert!(set_for(&a, info_a.clone()));
        assert_eq!(current_for(&a), Some(info_a));
        assert_eq!(current_for(&b), None);

        // Xóa của A không ảnh hưởng B, và giữ URL cũ của A khi bản cập nhật thiếu URL
        let no_url = AgyVerificationRequired {
            url: String::new(),
            message: "Verify A again".to_string(),
            link_text: "Verify".to_string(),
            detected_at: Utc::now().to_rfc3339(),
        };
        assert!(set_for(&a, no_url));
        assert_eq!(
            current_for(&a).unwrap().url,
            "https://accounts.google.com/v3/signin/continue?plt=a"
        );
        assert!(!clear_for(&b));
        assert!(clear_for(&a));
        assert_eq!(current_for(&a), None);
    }
}
