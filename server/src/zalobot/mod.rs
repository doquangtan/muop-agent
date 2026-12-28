//! Bot Zalo (Zalo Bot Platform) nhận tin nhắn nhóm qua webhook và chuyển prompt vào agent.
//!
//! Luồng:
//! 1. Người dùng nhập BOT_TOKEN và URL HTTPS công khai trong Cài đặt → Zalo Bot, bấm "Set webhook".
//!    Server gọi `setWebhook` tới `<URL>/api/zalobot/webhook` với secret do UI tạo.
//! 2. Zalo gửi mọi sự kiện tới `POST /api/zalobot/webhook` (xác thực bằng header `X-Bot-Api-Secret-Token`).
//!    Tin nhắn nhóm đầu tiên từ một nhóm tạo thư mục `<project>/ZaloBot_<chat_id>` và bản ghi nhóm.
//! 3. Mỗi user gửi tin được ghi vào danh sách. Chỉ user được bật "Cho phép" trong UI mới có prompt được
//!    xử lý; các user khác bị bỏ qua (chỉ ghi id).
//! 4. Kết quả lượt chat được gửi lại vào nhóm bằng `sendMessage` với `parse_mode: markdown`.
//!
//! Token và secret lưu trong bảng `app_settings` (cùng file DB 0600, như mật khẩu SSH).

pub mod bot_api;
pub mod commands;
pub mod html;
pub mod reply;
pub mod webhook;

use crate::chat::{AGY_PREFIX, CLAUDE_PREFIX, CODEX_PREFIX};
use crate::infra::store;
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

/// Đường dẫn webhook trên server này (Zalo gọi tới `<URL>` + đường dẫn này)
pub const WEBHOOK_PATH: &str = "/api/zalobot/webhook";
/// Model mặc định cho conversation của nhóm khi chưa chọn
pub const DEFAULT_MODEL: &str = "claude-cli:claude-sonnet-5-5";
/// Số ký tự tối đa của secret webhook (theo Zalo: 8..256)
const SECRET_MIN: usize = 8;
const SECRET_MAX: usize = 256;

const KEY_TOKEN: &str = "zalobot.token";
const KEY_URL: &str = "zalobot.url";
const KEY_SECRET: &str = "zalobot.secret";
const KEY_MODEL: &str = "zalobot.model";
const KEY_REGISTERED_URL: &str = "zalobot.registered_url";
const KEY_VERIFICATION: &str = "zalobot.verification";
const KEY_BOT_INFO: &str = "zalobot.bot_info";

/// Kết quả kiểm tra endpoint do Zalo trả về sau `setWebhook`
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Verification {
    #[serde(default)]
    pub ok: bool,
    #[serde(default)]
    pub outcome: String,
    #[serde(default)]
    pub hint: String,
}

/// Cấu hình đã lưu (token đầy đủ chỉ dùng nội bộ, không trả ra API)
#[derive(Debug, Clone, Default)]
pub struct Config {
    pub token: String,
    pub url: String,
    pub secret: String,
    pub model: String,
    pub registered_url: String,
    pub verification: Option<Verification>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ZaloUserDto {
    pub user_id: String,
    pub display_name: String,
    pub message_count: i64,
    pub last_seen: String,
    /// `true` khi người dùng được phép tương tác với bot (áp dụng cho mọi chat của người đó)
    pub allowed: bool,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ZaloGroupDto {
    pub chat_id: String,
    /// `PRIVATE` (chat riêng); chỉ các chat riêng được hiển thị
    pub chat_type: String,
    /// Thư mục project đã chọn bằng `/s` (rỗng = `ZaloBot_<id>`)
    pub project_dir: String,
    pub folder_path: String,
    /// Rỗng tới khi lượt đầu tiên của nhóm được chạy
    pub conversation_id: String,
    pub updated_at: String,
}

/// Trạng thái màn Cài đặt → Zalo Bot (`GET /api/zalobot/state`)
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ZaloBotState {
    pub ok: bool,
    pub error: String,
    pub has_token: bool,
    /// Bốn ký tự cuối của token, để người dùng nhận ra token đang dùng
    pub token_hint: String,
    pub url: String,
    pub model: String,
    pub secret: String,
    /// Địa chỉ webhook đầy đủ, dựng từ URL đã lưu (rỗng nếu chưa có URL)
    pub webhook_endpoint: String,
    /// Địa chỉ đã đăng ký thành công với Zalo (rỗng nếu chưa set)
    pub registered_url: String,
    pub verification: Option<Verification>,
    /// Bot là ai (từ `getMe`, lưu khi bấm "Làm mới"); `null` khi chưa lấy được
    pub bot: Option<BotInfo>,
    pub workspace_root: String,
    /// Mọi người dùng đã nhắn tin (khử trùng theo id, gộp qua các chat): công tắc "Cho phép" của từng người
    pub users: Vec<ZaloUserDto>,
    pub groups: Vec<ZaloGroupDto>,
}

/// Đọc cấu hình từ `app_settings`
pub fn load_config() -> Config {
    Config {
        token: store::get_app_setting(KEY_TOKEN).unwrap_or_default(),
        url: store::get_app_setting(KEY_URL).unwrap_or_default(),
        secret: store::get_app_setting(KEY_SECRET).unwrap_or_default(),
        model: store::get_app_setting(KEY_MODEL).unwrap_or_default(),
        registered_url: store::get_app_setting(KEY_REGISTERED_URL).unwrap_or_default(),
        verification: store::get_app_setting(KEY_VERIFICATION)
            .and_then(|raw| serde_json::from_str(&raw).ok()),
    }
}

/// Nhóm đang có lượt chat từ webhook chạy (theo `chat_id`). Lượt đầu tiên của nhóm chưa có conversation
/// nên không tra được trạng thái trong `active_streams`; bảng này chặn lượt thứ hai chạy chồng lên.
fn in_flight() -> &'static std::sync::Mutex<std::collections::HashSet<String>> {
    static CELL: std::sync::OnceLock<std::sync::Mutex<std::collections::HashSet<String>>> =
        std::sync::OnceLock::new();
    CELL.get_or_init(Default::default)
}

/// Đánh dấu nhóm đang chạy một lượt. `false` nếu nhóm đã có lượt đang chạy.
pub fn try_begin_turn(chat_id: &str) -> bool {
    in_flight()
        .lock()
        .map(|mut set| set.insert(chat_id.to_string()))
        .unwrap_or(true)
}

/// Nhóm đang có lượt chạy (chưa kết thúc). Dùng để chặn lệnh đổi conversation giữa chừng.
pub fn is_busy(chat_id: &str) -> bool {
    in_flight()
        .lock()
        .map(|set| set.contains(chat_id))
        .unwrap_or(false)
}

/// Bỏ đánh dấu khi lượt kết thúc (hoặc không khởi chạy được)
pub fn end_turn(chat_id: &str) {
    if let Ok(mut set) = in_flight().lock() {
        set.remove(chat_id);
    }
}

/// Đổi token thì thông tin bot đã lưu không còn đúng: xóa, để màn hình lấy lại bằng `getMe`
pub fn save_token(token: &str) -> bool {
    store::set_app_setting(KEY_TOKEN, token.trim()) && save_bot_info(None)
}

/// Thông tin bot lấy từ `getMe` (`result`: `id`, `display_name`, `account_name`)
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct BotInfo {
    pub id: String,
    pub display_name: String,
    pub account_name: String,
}

/// Đọc `result` của `getMe`; `None` nếu phản hồi không có id bot
pub fn parse_bot_info(resp: &serde_json::Value) -> Option<BotInfo> {
    let result = resp.get("result")?;
    let id = match result.get("id")? {
        serde_json::Value::String(s) => s.trim().to_string(),
        serde_json::Value::Number(n) => n.to_string(),
        _ => return None,
    };
    if id.is_empty() {
        return None;
    }
    let text = |key: &str| {
        result
            .get(key)
            .and_then(serde_json::Value::as_str)
            .unwrap_or_default()
            .trim()
            .to_string()
    };
    Some(BotInfo {
        id,
        display_name: text("display_name"),
        account_name: text("account_name"),
    })
}

/// Thông tin bot đã lưu (`None` khi chưa lấy được hoặc đã xóa)
pub fn bot_info() -> Option<BotInfo> {
    store::get_app_setting(KEY_BOT_INFO)
        .filter(|raw| !raw.trim().is_empty())
        .and_then(|raw| serde_json::from_str(&raw).ok())
}

/// Lưu thông tin bot; `None` xóa thông tin cũ
pub fn save_bot_info(info: Option<&BotInfo>) -> bool {
    let raw = info
        .and_then(|i| serde_json::to_string(i).ok())
        .unwrap_or_default();
    store::set_app_setting(KEY_BOT_INFO, &raw)
}

pub fn save_url(url: &str) -> bool {
    store::set_app_setting(KEY_URL, url)
}

pub fn save_secret(secret: &str) -> bool {
    store::set_app_setting(KEY_SECRET, secret)
}

pub fn save_model(model: &str) -> bool {
    store::set_app_setting(KEY_MODEL, model)
}

/// Ghi nhận kết quả `setWebhook`: địa chỉ đã đăng ký và kiểm tra của Zalo
pub fn save_registration(endpoint: &str, verification: &Verification) -> bool {
    let raw = serde_json::to_string(verification).unwrap_or_default();
    store::set_app_setting(KEY_REGISTERED_URL, endpoint)
        && store::set_app_setting(KEY_VERIFICATION, &raw)
}

/// Kiểm tra URL công khai: bắt buộc HTTPS, không khoảng trắng. Trả về URL đã bỏ dấu `/` cuối.
pub fn validate_url(raw: &str) -> Result<String, String> {
    let url = raw.trim().trim_end_matches('/').to_string();
    if url.is_empty() {
        return Err("Chưa nhập URL".to_string());
    }
    if !url.starts_with("https://") || url.len() <= "https://".len() {
        return Err("URL phải bắt đầu bằng https:// và là địa chỉ công khai".to_string());
    }
    if url.chars().any(char::is_whitespace) || url.len() > 2048 {
        return Err("URL không hợp lệ".to_string());
    }
    Ok(url)
}

/// Secret webhook: 8..256 ký tự ASCII in được (Zalo gửi lại trong header `X-Bot-Api-Secret-Token`)
pub fn validate_secret(secret: &str) -> Result<(), String> {
    let n = secret.chars().count();
    if !(SECRET_MIN..=SECRET_MAX).contains(&n) {
        return Err(format!(
            "Webhook token phải từ {SECRET_MIN} đến {SECRET_MAX} ký tự"
        ));
    }
    if !secret.chars().all(|c| c.is_ascii_graphic()) {
        return Err("Webhook token chỉ được chứa ký tự ASCII, không có khoảng trắng".to_string());
    }
    Ok(())
}

/// Model của conversation nhóm: rỗng = mặc định; chỉ nhận id có tiền tố provider.
/// Giữ nguyên hậu tố tài khoản sandbox (`claude-cli:<m>@<id>`, `codex:<m>@<id>`): chat::start tách và chọn tài khoản.
pub fn resolve_model(raw: &str) -> Result<String, String> {
    let model = raw.trim();
    if model.is_empty() {
        return Ok(DEFAULT_MODEL.to_string());
    }
    if model.starts_with(CLAUDE_PREFIX)
        || model.starts_with(AGY_PREFIX)
        || model.starts_with(CODEX_PREFIX)
    {
        Ok(model.to_string())
    } else {
        Err("Model phải có dạng claude-cli:<id>, codex:<id> hoặc agy:<id>".to_string())
    }
}

/// Nhãn của một lượt Zalo: tên project và dòng `@model - mức suy nghĩ`, ghi lúc lượt bắt đầu
#[derive(Debug, Clone, Default)]
pub struct TurnMeta {
    pub project: String,
    pub footer: String,
    /// Model của lượt (để tính quota dưới tin trả lời)
    pub model: String,
}

fn turn_meta() -> &'static std::sync::Mutex<std::collections::HashMap<String, TurnMeta>> {
    static CELL: std::sync::OnceLock<
        std::sync::Mutex<std::collections::HashMap<String, TurnMeta>>,
    > = std::sync::OnceLock::new();
    CELL.get_or_init(Default::default)
}

/// Khóa nhãn của lượt: bỏ tiền tố `handoff:` của lượt bàn giao để khớp với lượt Zalo gốc
fn meta_key(client_id: &str) -> &str {
    client_id.strip_prefix("handoff:").unwrap_or(client_id)
}

/// Ghi nhãn cho lượt của mã tin nhắn `client_id`
pub fn set_turn_meta(client_id: &str, meta: TurnMeta) {
    if let Ok(mut map) = turn_meta().lock() {
        map.insert(meta_key(client_id).to_string(), meta);
    }
}

/// Lấy và xóa nhãn của lượt đã kết thúc
pub fn take_turn_meta(client_id: &str) -> Option<TurnMeta> {
    turn_meta()
        .lock()
        .ok()
        .and_then(|mut map| map.remove(meta_key(client_id)))
}

/// Địa chỉ webhook đầy đủ: `<URL>/api/zalobot/webhook`
pub fn webhook_endpoint(url: &str) -> String {
    format!("{}{WEBHOOK_PATH}", url.trim_end_matches('/'))
}

/// Tên thư mục của nhóm: `ZaloBot_<chat_id>`. Ký tự lạ trong id được thay bằng `_`.
pub fn folder_name(chat_id: &str) -> String {
    let safe: String = chat_id
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .collect();
    format!("ZaloBot_{safe}")
}

/// Thư mục project của nhóm (trong thư mục project đã chọn). `None` nếu chưa chọn thư mục project.
pub fn group_folder(chat_id: &str) -> Option<PathBuf> {
    crate::setup::workspace_root().map(|root| root.join(folder_name(chat_id)))
}

/// Mask token để hiển thị: chỉ giữ 4 ký tự cuối
pub fn token_hint(token: &str) -> String {
    let chars: Vec<char> = token.chars().collect();
    if chars.len() <= 4 {
        return String::new();
    }
    let tail: String = chars[chars.len() - 4..].iter().collect();
    format!("…{tail}")
}

/// Trạng thái đầy đủ cho UI (đọc DB, nên gọi trong `spawn_blocking` khi ở luồng async)
pub fn state(ok: bool, error: impl Into<String>) -> ZaloBotState {
    let cfg = load_config();
    let users = store::zalo_users_all()
        .into_iter()
        .map(|u| ZaloUserDto {
            allowed: store::zalo_user_is_allowed(&u.user_id),
            user_id: u.user_id,
            display_name: u.display_name,
            message_count: u.message_count,
            last_seen: u.last_seen,
        })
        .collect();
    let groups = store::zalo_groups_list()
        .into_iter()
        .map(|g| ZaloGroupDto {
            chat_id: g.chat_id,
            chat_type: g.chat_type,
            project_dir: g.project_dir,
            folder_path: g.folder_path,
            conversation_id: g.conversation_id,
            updated_at: g.updated_at,
        })
        .collect();
    ZaloBotState {
        ok,
        error: error.into(),
        has_token: !cfg.token.is_empty(),
        token_hint: token_hint(&cfg.token),
        webhook_endpoint: if cfg.url.is_empty() {
            String::new()
        } else {
            webhook_endpoint(&cfg.url)
        },
        url: cfg.url,
        model: if cfg.model.is_empty() {
            DEFAULT_MODEL.to_string()
        } else {
            cfg.model
        },
        secret: cfg.secret,
        registered_url: cfg.registered_url,
        verification: cfg.verification,
        bot: bot_info(),
        users,
        workspace_root: crate::setup::workspace_root()
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_default(),
        groups,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolve_model_accepts_codex_and_keeps_sandbox_account() {
        assert_eq!(
            resolve_model("codex:gpt-6-sol-high@sb-1").as_deref(),
            Ok("codex:gpt-6-sol-high@sb-1")
        );
        assert_eq!(
            resolve_model("claude-cli:claude-opus@sb-1").as_deref(),
            Ok("claude-cli:claude-opus@sb-1")
        );
        assert_eq!(resolve_model("").as_deref(), Ok(DEFAULT_MODEL));
        assert!(resolve_model("ollama:llama").is_err());
    }

    #[test]
    fn turn_meta_is_found_through_handoff_prefix() {
        set_turn_meta(
            "zalo:chat1:msg1",
            TurnMeta {
                project: "muop-agent".into(),
                footer: "<div>@M - Low</div>".into(),
                model: "claude-cli:claude-haiku-5-5-low".into(),
            },
        );
        let meta = take_turn_meta("handoff:zalo:chat1:msg1").expect("nhãn của lượt bàn giao");
        assert_eq!(meta.project, "muop-agent");
        assert!(take_turn_meta("zalo:chat1:msg1").is_none());
    }

    #[test]
    fn bot_info_is_read_from_get_me_result() {
        let resp = serde_json::json!({"ok": true, "result": {
            "id": "2251234567890123456",
            "account_name": "bot.tniOEcCL",
            "account_type": "BASIC",
            "display_name": "Bot MuopAgents"
        }});
        assert_eq!(
            parse_bot_info(&resp),
            Some(BotInfo {
                id: "2251234567890123456".into(),
                display_name: "Bot MuopAgents".into(),
                account_name: "bot.tniOEcCL".into(),
            })
        );
        // id dạng số vẫn đọc được; thiếu id thì không coi là thông tin bot
        let numeric = serde_json::json!({"result": {"id": 42, "display_name": "B"}});
        assert_eq!(parse_bot_info(&numeric).map(|b| b.id), Some("42".into()));
        assert!(parse_bot_info(&serde_json::json!({"result": {}})).is_none());
        assert!(parse_bot_info(&serde_json::json!({"ok": false})).is_none());
    }

    #[test]
    fn url_must_be_https_and_is_trimmed() {
        assert_eq!(
            validate_url(" https://bot.example.com/ ").as_deref(),
            Ok("https://bot.example.com")
        );
        assert!(validate_url("http://bot.example.com").is_err());
        assert!(validate_url("https://").is_err());
        assert!(validate_url("https://a b.com").is_err());
        assert!(validate_url("").is_err());
    }

    #[test]
    fn webhook_endpoint_appends_path_once() {
        assert_eq!(
            webhook_endpoint("https://x.example.com/"),
            "https://x.example.com/api/zalobot/webhook"
        );
    }

    #[test]
    fn secret_length_and_charset() {
        assert!(validate_secret("short").is_err());
        assert!(validate_secret("abcdefgh").is_ok());
        assert!(validate_secret("abcd efgh").is_err());
        assert!(validate_secret(&"a".repeat(257)).is_err());
    }

    #[test]
    fn folder_name_keeps_only_safe_characters() {
        assert_eq!(folder_name("6ede9afa"), "ZaloBot_6ede9afa");
        assert_eq!(folder_name("a/b c"), "ZaloBot_a_b_c");
        assert_eq!(folder_name("..x"), "ZaloBot___x");
    }

    #[test]
    fn model_defaults_and_prefix_check() {
        assert_eq!(resolve_model("  ").as_deref(), Ok(DEFAULT_MODEL));
        assert_eq!(
            resolve_model("agy:gemini-4-hydrogen-low").as_deref(),
            Ok("agy:gemini-4-hydrogen-low")
        );
        assert!(resolve_model("gpt-x").is_err());
    }

    #[test]
    fn token_hint_shows_only_tail() {
        assert_eq!(token_hint("123456:ABCDEFGH"), "…EFGH");
        assert_eq!(token_hint("abc"), "");
    }
}
