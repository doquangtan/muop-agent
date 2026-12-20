//! Bot Telegram (Bot API) nhận tin nhắn riêng qua webhook và chuyển prompt vào agent.
//!
//! Luồng:
//! 1. Người dùng nhập BOT_TOKEN và URL HTTPS công khai trong Cài đặt → Telegram Bot, bấm "Set webhook".
//!    Server gọi `setWebhook` tới `<URL>/api/telegram/webhook` với `secret_token` do UI tạo.
//! 2. Telegram gửi mọi cập nhật tới `POST /api/telegram/webhook` (xác thực bằng header
//!    `X-Telegram-Bot-Api-Secret-Token`). Chỉ xử lý chat riêng (`chat.type == "private"`); tin nhóm bị bỏ qua.
//! 3. Mỗi người dùng nhắn tin được ghi vào danh sách. Chỉ người dùng được cho phép trong UI mới có prompt được
//!    xử lý; người khác bị bỏ qua (chỉ ghi nhận).
//! 4. Mỗi người dùng được phép có trạng thái riêng (project, conversation, model đang chọn) và thư mục
//!    `TelegramBot_<id>` trong thư mục project khi chưa chọn project.
//! 5. Kết quả lượt chat được gửi lại bằng `sendMessage` với `parse_mode: HTML` (xem `html.rs`).
//!
//! Token và secret lưu trong bảng `app_settings` (cùng file DB 0600, như mật khẩu SSH).

pub mod api;
pub mod commands;
pub mod html;
pub mod progress;
pub mod question;
pub mod reply;
pub mod webhook;

use crate::infra::store;
use crate::zalobot::Verification;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::path::PathBuf;

/// Đường dẫn webhook trên server này (Telegram gọi tới `<URL>` + đường dẫn này)
pub const WEBHOOK_PATH: &str = "/api/telegram/webhook";
/// Model mặc định cho các lượt khi chưa chọn (cùng mặc định với Zalo Bot)
pub const DEFAULT_MODEL: &str = crate::zalobot::DEFAULT_MODEL;
/// Giới hạn độ dài secret theo Telegram: 1..256 ký tự, chỉ `A-Z a-z 0-9 _ -`
const SECRET_MAX: usize = 256;

const KEY_TOKEN: &str = "telegram.token";
const KEY_URL: &str = "telegram.url";
const KEY_SECRET: &str = "telegram.secret";
const KEY_MODEL: &str = "telegram.model";
const KEY_REGISTERED_URL: &str = "telegram.registered_url";
const KEY_VERIFICATION: &str = "telegram.verification";
const KEY_BOT_INFO: &str = "telegram.bot_info";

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

/// Bot là ai, lấy từ `getMe` (`result`: `id`, `first_name`, `username`)
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct BotInfo {
    pub id: String,
    pub first_name: String,
    pub username: String,
}

/// Đọc `result` của `getMe`; `None` nếu phản hồi không có id bot
pub fn parse_bot_info(resp: &Value) -> Option<BotInfo> {
    let result = resp.get("result")?;
    let id = match result.get("id")? {
        Value::String(s) => s.trim().to_string(),
        Value::Number(n) => n.to_string(),
        _ => return None,
    };
    if id.is_empty() {
        return None;
    }
    let text = |key: &str| {
        result
            .get(key)
            .and_then(Value::as_str)
            .unwrap_or_default()
            .trim()
            .to_string()
    };
    Some(BotInfo {
        id,
        first_name: text("first_name"),
        username: text("username"),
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

/// Người dùng đã nhắn tin riêng với bot (`GET /api/telegram/state`)
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TelegramUserDto {
    pub user_id: String,
    pub username: String,
    pub display_name: String,
    /// `true` khi người dùng được phép tương tác với bot
    pub allowed: bool,
    pub message_count: i64,
    pub last_seen: String,
    /// Conversation đang dùng của người dùng này (rỗng nếu chưa có)
    pub conversation_id: String,
    /// Thư mục project đã chọn (rỗng = `TelegramBot_<id>`)
    pub project_dir: String,
}

/// Trạng thái màn Cài đặt → Telegram Bot
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TelegramBotState {
    pub ok: bool,
    pub error: String,
    pub has_token: bool,
    /// Bốn ký tự cuối của token, để người dùng nhận ra token đang dùng
    pub token_hint: String,
    /// Bot là ai (từ `getMe`, lưu khi bấm "Làm mới"); `null` khi chưa lấy được
    pub bot: Option<BotInfo>,
    pub url: String,
    pub model: String,
    pub secret: String,
    /// Địa chỉ webhook đầy đủ, dựng từ URL đã lưu (rỗng nếu chưa có URL)
    pub webhook_endpoint: String,
    /// Địa chỉ đã đăng ký thành công với Telegram (rỗng nếu chưa set)
    pub registered_url: String,
    pub verification: Option<Verification>,
    pub workspace_root: String,
    pub users: Vec<TelegramUserDto>,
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

/// Người dùng đang có lượt chat từ webhook chạy (theo id chat riêng). Chặn lượt thứ hai chạy chồng lên.
fn in_flight() -> &'static std::sync::Mutex<std::collections::HashSet<String>> {
    static CELL: std::sync::OnceLock<std::sync::Mutex<std::collections::HashSet<String>>> =
        std::sync::OnceLock::new();
    CELL.get_or_init(Default::default)
}

/// Đánh dấu chat riêng đang chạy một lượt. `false` nếu đã có lượt đang chạy.
pub fn try_begin_turn(chat_id: &str) -> bool {
    in_flight()
        .lock()
        .map(|mut set| set.insert(chat_id.to_string()))
        .unwrap_or(true)
}

/// Chat riêng đang có lượt chạy (chưa kết thúc). Dùng để chặn lệnh đổi conversation giữa chừng.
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

pub fn save_url(url: &str) -> bool {
    store::set_app_setting(KEY_URL, url)
}

pub fn save_secret(secret: &str) -> bool {
    store::set_app_setting(KEY_SECRET, secret)
}

pub fn save_model(model: &str) -> bool {
    store::set_app_setting(KEY_MODEL, model)
}

/// Ghi nhận kết quả `setWebhook`: địa chỉ đã đăng ký và kiểm tra của Telegram
pub fn save_registration(endpoint: &str, verification: &Verification) -> bool {
    let raw = serde_json::to_string(verification).unwrap_or_default();
    store::set_app_setting(KEY_REGISTERED_URL, endpoint)
        && store::set_app_setting(KEY_VERIFICATION, &raw)
}

/// Secret webhook theo Telegram: 1..256 ký tự, chỉ `A-Z a-z 0-9 _ -`
pub fn validate_secret(secret: &str) -> Result<(), String> {
    let n = secret.chars().count();
    if !(1..=SECRET_MAX).contains(&n) {
        return Err(format!("Webhook token phải từ 1 đến {SECRET_MAX} ký tự"));
    }
    if !secret
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
    {
        return Err(
            "Webhook token chỉ được chứa chữ cái không dấu, số, dấu gạch dưới và gạch ngang"
                .to_string(),
        );
    }
    Ok(())
}

/// Nhãn của một lượt Telegram: tên project và dòng `@model - mức suy nghĩ`, ghi lúc lượt bắt đầu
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

/// Khóa nhãn của lượt: bỏ tiền tố `handoff:` của lượt bàn giao để khớp với lượt Telegram gốc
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

/// Địa chỉ webhook đầy đủ: `<URL>/api/telegram/webhook`
pub fn webhook_endpoint(url: &str) -> String {
    format!("{}{WEBHOOK_PATH}", url.trim_end_matches('/'))
}

/// Kết quả đồng bộ danh sách lệnh slash của Telegram Bot
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CommandSyncOutcome {
    /// Chưa nhập BOT_TOKEN nên bỏ qua
    Skipped,
    /// Danh sách lệnh trên Telegram đã khớp, không cần gửi lại
    Unchanged,
    /// Đã cập nhật danh sách lệnh bằng `setMyCommands`
    Updated,
    /// Danh sách mong muốn rỗng: đã xóa lệnh cũ bằng `deleteMyCommands`
    Deleted,
}

fn command_sync_lock() -> &'static std::sync::Mutex<()> {
    static CELL: std::sync::OnceLock<std::sync::Mutex<()>> = std::sync::OnceLock::new();
    CELL.get_or_init(|| std::sync::Mutex::new(()))
}

/// So sánh danh sách lệnh hiện tại (`getMyCommands`) với `desired`:
/// - Khớp hoàn toàn thì bỏ qua.
/// - `desired` rỗng mà trên Telegram vẫn còn lệnh thì gọi `deleteMyCommands`.
/// - Ngược lại gọi `setMyCommands` để ghi đè danh sách chuẩn.
pub fn sync_commands_with<G, S, D>(
    desired: &[api::BotCommand],
    get: G,
    set: S,
    delete: D,
) -> Result<CommandSyncOutcome, String>
where
    G: FnOnce() -> Result<Value, String>,
    S: FnOnce(&[api::BotCommand]) -> Result<Value, String>,
    D: FnOnce() -> Result<Value, String>,
{
    let resp = get()?;
    let current = api::parse_my_commands(&resp)?;
    if current == desired {
        return Ok(CommandSyncOutcome::Unchanged);
    }
    if desired.is_empty() {
        let del_resp = delete()?;
        if let Some(err) = api::api_error(&del_resp) {
            return Err(format!("Telegram từ chối deleteMyCommands: {err}"));
        }
        return Ok(CommandSyncOutcome::Deleted);
    }
    let set_resp = set(desired)?;
    if let Some(err) = api::api_error(&set_resp) {
        return Err(format!("Telegram từ chối setMyCommands: {err}"));
    }
    Ok(CommandSyncOutcome::Updated)
}

/// Đồng bộ đầy đủ danh sách lệnh slash và nút Menu trên Telegram:
/// 1. Xóa các scope ưu tiên cao hơn `default` (`all_private_chats`, `all_group_chats`,
///    `all_chat_administrators`) nếu còn lệnh cũ, tránh đè mất danh sách chuẩn trong chat riêng.
/// 2. Đồng bộ scope `default` với `desired` (`setMyCommands` hoặc `deleteMyCommands`).
/// 3. Khi `desired` không rỗng, bảo đảm nút Menu mặc định là `commands` (`setChatMenuButton`).
#[allow(clippy::too_many_arguments)]
pub fn sync_commands_full_with<GS, DS, G, S, D, GM, SM>(
    desired: &[api::BotCommand],
    shadowing_scopes: &[&str],
    mut get_scope: GS,
    mut delete_scope: DS,
    get_default: G,
    set_default: S,
    delete_default: D,
    get_menu_button: GM,
    set_menu_button_commands: SM,
) -> Result<CommandSyncOutcome, String>
where
    GS: FnMut(&str) -> Result<Value, String>,
    DS: FnMut(&str) -> Result<Value, String>,
    G: FnOnce() -> Result<Value, String>,
    S: FnOnce(&[api::BotCommand]) -> Result<Value, String>,
    D: FnOnce() -> Result<Value, String>,
    GM: FnOnce() -> Result<Value, String>,
    SM: FnOnce() -> Result<Value, String>,
{
    let mut changed = false;
    for &scope in shadowing_scopes {
        let resp = get_scope(scope)?;
        let current = api::parse_my_commands(&resp)?;
        if !current.is_empty() {
            let del_resp = delete_scope(scope)?;
            if let Some(err) = api::api_error(&del_resp) {
                return Err(format!(
                    "Telegram từ chối deleteMyCommands ({scope}): {err}"
                ));
            }
            changed = true;
        }
    }
    let outcome = sync_commands_with(desired, get_default, set_default, delete_default)?;
    if !desired.is_empty() {
        let btn_resp = get_menu_button()?;
        if api::parse_menu_button_type(&btn_resp)? != "commands" {
            let set_btn = set_menu_button_commands()?;
            if let Some(err) = api::api_error(&set_btn) {
                return Err(format!("Telegram từ chối setChatMenuButton: {err}"));
            }
            changed = true;
        }
    }
    if changed && outcome == CommandSyncOutcome::Unchanged {
        return Ok(CommandSyncOutcome::Updated);
    }
    Ok(outcome)
}

/// Đồng bộ lệnh slash của bot Telegram đang cấu hình (bỏ qua nếu chưa có `BOT_TOKEN`).
pub fn sync_commands() -> Result<CommandSyncOutcome, String> {
    let _guard = command_sync_lock()
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let cfg = load_config();
    if cfg.token.trim().is_empty() {
        return Ok(CommandSyncOutcome::Skipped);
    }
    let desired = commands::bot_commands();
    sync_commands_full_with(
        &desired,
        api::SHADOWING_COMMAND_SCOPES,
        |scope| api::get_my_commands_in_scope(&cfg.token, Some(scope)),
        |scope| api::delete_my_commands_in_scope(&cfg.token, Some(scope)),
        || api::get_my_commands(&cfg.token),
        |cmds| api::set_my_commands(&cfg.token, cmds),
        || api::delete_my_commands(&cfg.token),
        || api::get_chat_menu_button(&cfg.token),
        || api::set_chat_menu_button_commands(&cfg.token),
    )
}

/// Chạy `sync_commands` và ghi log kết quả (dùng ở nền khi khởi động hoặc sau khi lưu cấu hình)
pub fn sync_commands_and_log() {
    match sync_commands() {
        Ok(CommandSyncOutcome::Skipped) => {}
        Ok(CommandSyncOutcome::Unchanged) => {
            tracing::info!("[TELEGRAM] danh sách lệnh slash đã khớp");
        }
        Ok(CommandSyncOutcome::Updated) => {
            tracing::info!(
                "[TELEGRAM] đã đồng bộ {} lệnh slash lên Telegram",
                commands::bot_commands().len()
            );
        }
        Ok(CommandSyncOutcome::Deleted) => {
            tracing::info!("[TELEGRAM] đã xóa danh sách lệnh slash trên Telegram");
        }
        Err(e) => {
            tracing::warn!("[TELEGRAM] đồng bộ lệnh slash thất bại: {e}");
        }
    }
}

/// Xếp đồng bộ lệnh slash chạy nền, không chặn handler HTTP hay lúc server khởi động
pub fn spawn_sync_commands() {
    let Ok(handle) = tokio::runtime::Handle::try_current() else {
        return;
    };
    handle.spawn(async {
        let _ = tokio::task::spawn_blocking(sync_commands_and_log).await;
    });
}

/// Tên thư mục của người dùng: `TelegramBot_<id>`. Ký tự lạ trong id được thay bằng `_`.
pub fn folder_name(user_id: &str) -> String {
    let safe: String = user_id
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .collect();
    format!("TelegramBot_{safe}")
}

/// Thư mục làm việc mặc định của người dùng (trong thư mục project đã chọn). `None` nếu chưa chọn thư mục.
pub fn user_folder(user_id: &str) -> Option<PathBuf> {
    crate::setup::workspace_root().map(|root| root.join(folder_name(user_id)))
}

/// Trạng thái đầy đủ cho UI (đọc DB, nên gọi trong `spawn_blocking` khi ở luồng async)
pub fn state(ok: bool, error: impl Into<String>) -> TelegramBotState {
    let cfg = load_config();
    let users = store::telegram_users_list()
        .into_iter()
        .map(|u| TelegramUserDto {
            user_id: u.user_id,
            username: u.username,
            display_name: u.display_name,
            allowed: u.allowed,
            message_count: u.message_count,
            last_seen: u.last_seen,
            conversation_id: u.conversation_id,
            project_dir: u.project_dir,
        })
        .collect();
    TelegramBotState {
        ok,
        error: error.into(),
        has_token: !cfg.token.is_empty(),
        token_hint: crate::zalobot::token_hint(&cfg.token),
        bot: bot_info(),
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
        workspace_root: crate::setup::workspace_root()
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_default(),
        users,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bot_info_is_read_from_get_me_result() {
        let resp = serde_json::json!({"ok": true, "result": {
            "id": 7123456789u64, "is_bot": true,
            "first_name": "Muop Bot", "username": "muop_agent_bot"
        }});
        assert_eq!(
            parse_bot_info(&resp),
            Some(BotInfo {
                id: "7123456789".into(),
                first_name: "Muop Bot".into(),
                username: "muop_agent_bot".into(),
            })
        );
        assert!(parse_bot_info(&serde_json::json!({"result": {}})).is_none());
        assert!(parse_bot_info(&serde_json::json!({"ok": false})).is_none());
    }

    #[test]
    fn turn_meta_is_found_through_handoff_prefix() {
        set_turn_meta(
            "telegram:42:7",
            TurnMeta {
                project: "muop-agent".into(),
                footer: "<i>@M - Low</i>".into(),
                model: "claude-cli:claude-haiku-5-5-low".into(),
            },
        );
        let meta = take_turn_meta("handoff:telegram:42:7").expect("nhãn của lượt bàn giao");
        assert_eq!(meta.project, "muop-agent");
        assert!(take_turn_meta("telegram:42:7").is_none());
    }

    #[test]
    fn secret_follows_telegram_rules() {
        assert!(validate_secret("a").is_ok());
        assert!(validate_secret("Abc_123-xyz").is_ok());
        assert!(validate_secret("").is_err());
        assert!(validate_secret("ab cd").is_err());
        assert!(validate_secret("ab+cd").is_err());
        assert!(validate_secret(&"a".repeat(257)).is_err());
    }

    #[test]
    fn webhook_endpoint_appends_path_once() {
        assert_eq!(
            webhook_endpoint("https://x.example.com/"),
            "https://x.example.com/api/telegram/webhook"
        );
    }

    #[test]
    fn folder_name_keeps_only_safe_characters() {
        assert_eq!(folder_name("123456789"), "TelegramBot_123456789");
        assert_eq!(folder_name("a/b c"), "TelegramBot_a_b_c");
    }

    #[test]
    fn turn_lock_blocks_second_turn_until_end() {
        assert!(try_begin_turn("lock-test-chat"));
        assert!(!try_begin_turn("lock-test-chat"));
        assert!(is_busy("lock-test-chat"));
        end_turn("lock-test-chat");
        assert!(!is_busy("lock-test-chat"));
    }

    #[test]
    fn sync_commands_skips_writes_when_remote_matches_desired() {
        let desired = vec![api::BotCommand {
            command: "dir".into(),
            description: "Liệt kê project".into(),
        }];
        let mut set_called = false;
        let mut del_called = false;
        let outcome = sync_commands_with(
            &desired,
            || {
                Ok(serde_json::json!({
                    "ok": true,
                    "result": [{ "command": "dir", "description": "Liệt kê project" }]
                }))
            },
            |_| {
                set_called = true;
                Ok(serde_json::json!({ "ok": true, "result": true }))
            },
            || {
                del_called = true;
                Ok(serde_json::json!({ "ok": true, "result": true }))
            },
        )
        .unwrap();
        assert_eq!(outcome, CommandSyncOutcome::Unchanged);
        assert!(!set_called);
        assert!(!del_called);
    }

    #[test]
    fn sync_commands_calls_set_my_commands_when_remote_differs() {
        let desired = commands::bot_commands();
        let mut sent = Vec::new();
        let mut del_called = false;
        let outcome = sync_commands_with(
            &desired,
            || {
                Ok(serde_json::json!({
                    "ok": true,
                    "result": [{ "command": "old", "description": "Lệnh cũ" }]
                }))
            },
            |cmds| {
                sent = cmds.to_vec();
                Ok(serde_json::json!({ "ok": true, "result": true }))
            },
            || {
                del_called = true;
                Ok(serde_json::json!({ "ok": true, "result": true }))
            },
        )
        .unwrap();
        assert_eq!(outcome, CommandSyncOutcome::Updated);
        assert_eq!(sent, desired);
        assert!(!del_called);
    }

    #[test]
    fn sync_commands_calls_delete_my_commands_when_desired_is_empty() {
        let mut set_called = false;
        let mut del_called = false;
        let outcome = sync_commands_with(
            &[],
            || {
                Ok(serde_json::json!({
                    "ok": true,
                    "result": [{ "command": "dir", "description": "Liệt kê project" }]
                }))
            },
            |_| {
                set_called = true;
                Ok(serde_json::json!({ "ok": true, "result": true }))
            },
            || {
                del_called = true;
                Ok(serde_json::json!({ "ok": true, "result": true }))
            },
        )
        .unwrap();
        assert_eq!(outcome, CommandSyncOutcome::Deleted);
        assert!(!set_called);
        assert!(del_called);
    }

    #[test]
    fn sync_commands_propagates_api_errors() {
        let desired = commands::bot_commands();
        let err = sync_commands_with(
            &desired,
            || Ok(serde_json::json!({ "ok": true, "result": [] })),
            |_| Ok(serde_json::json!({ "ok": false, "description": "Bad Request" })),
            || Ok(serde_json::json!({ "ok": true, "result": true })),
        )
        .unwrap_err();
        assert!(err.contains("setMyCommands"));
        assert!(err.contains("Bad Request"));

        let del_err = sync_commands_with(
            &[],
            || {
                Ok(serde_json::json!({
                    "ok": true,
                    "result": [{ "command": "dir", "description": "x" }]
                }))
            },
            |_| Ok(serde_json::json!({ "ok": true, "result": true })),
            || Ok(serde_json::json!({ "ok": false, "description": "Forbidden" })),
        )
        .unwrap_err();
        assert!(del_err.contains("deleteMyCommands"));
        assert!(del_err.contains("Forbidden"));
    }

    #[test]
    fn sync_commands_full_clears_shadowing_scopes_even_when_default_matches() {
        let desired = commands::bot_commands();
        let mut deleted_scopes = Vec::new();
        let mut default_set_called = false;
        let mut menu_set_called = false;
        let outcome = sync_commands_full_with(
            &desired,
            api::SHADOWING_COMMAND_SCOPES,
            |scope| {
                let list = if scope == "all_private_chats" {
                    serde_json::json!([{ "command": "h", "description": "Help" }])
                } else {
                    serde_json::json!([])
                };
                Ok(serde_json::json!({ "ok": true, "result": list }))
            },
            |scope| {
                deleted_scopes.push(scope.to_string());
                Ok(serde_json::json!({ "ok": true, "result": true }))
            },
            || {
                Ok(serde_json::json!({
                    "ok": true,
                    "result": desired
                }))
            },
            |_| {
                default_set_called = true;
                Ok(serde_json::json!({ "ok": true, "result": true }))
            },
            || Ok(serde_json::json!({ "ok": true, "result": true })),
            || Ok(serde_json::json!({ "ok": true, "result": { "type": "commands" } })),
            || {
                menu_set_called = true;
                Ok(serde_json::json!({ "ok": true, "result": true }))
            },
        )
        .unwrap();
        assert_eq!(outcome, CommandSyncOutcome::Updated);
        assert_eq!(deleted_scopes, vec!["all_private_chats"]);
        assert!(!default_set_called);
        assert!(!menu_set_called);
    }

    #[test]
    fn sync_commands_full_sets_menu_button_to_commands_when_not_commands() {
        let desired = commands::bot_commands();
        let mut menu_set_called = false;
        let outcome = sync_commands_full_with(
            &desired,
            api::SHADOWING_COMMAND_SCOPES,
            |_| Ok(serde_json::json!({ "ok": true, "result": [] })),
            |_| Ok(serde_json::json!({ "ok": true, "result": true })),
            || Ok(serde_json::json!({ "ok": true, "result": desired })),
            |_| Ok(serde_json::json!({ "ok": true, "result": true })),
            || Ok(serde_json::json!({ "ok": true, "result": true })),
            || Ok(serde_json::json!({ "ok": true, "result": { "type": "default" } })),
            || {
                menu_set_called = true;
                Ok(serde_json::json!({ "ok": true, "result": true }))
            },
        )
        .unwrap();
        assert_eq!(outcome, CommandSyncOutcome::Updated);
        assert!(menu_set_called);
    }
}
