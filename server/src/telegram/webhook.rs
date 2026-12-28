//! Xử lý cập nhật webhook của Telegram Bot.
//!
//! - Chỉ xử lý tin nhắn trong chat riêng (`chat.type == "private"`). Tin nhóm bị bỏ qua hoàn toàn.
//! - Mọi người nhắn tin đều được ghi vào danh sách. Chỉ người được cho phép trong UI mới có prompt được chạy;
//!   người khác không nhận được phản hồi (giống Zalo Bot).
//! - Mỗi người được phép có trạng thái riêng (project, conversation, model đang chọn). Khi chưa chọn project,
//!   lượt làm việc trong thư mục `TelegramBot_<id>` của thư mục project đã chọn.

use super::commands::{
    self as tc, format_conversations, format_list, format_model_efforts, format_model_groups,
};
use super::html::notice;
use super::{folder_name, load_config, progress, question, reply, try_begin_turn, user_folder};
use crate::chat::AppState;
use crate::infra::store::{self, TelegramUserRow};
use crate::models::{ChatImage, ChatSendRequest};
use crate::zalobot::commands::{self as zc, Command, ConvEntry, ModelEntry};
use base64::Engine;
use serde_json::{json, Value};
use std::collections::HashMap;
use std::path::Path;

/// Cập nhật đã rút gọn từ payload của Telegram (chỉ tin nhắn `message`)
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Incoming {
    /// `private`, `group`, `supergroup` hoặc `channel`. Chỉ `private` được xử lý.
    pub chat_type: String,
    /// Id chat. Với chat riêng bằng id của người gửi.
    pub chat_id: String,
    pub from_id: String,
    /// Họ và tên hiển thị (ghép từ `first_name` và `last_name`)
    pub from_name: String,
    pub username: String,
    pub message_id: String,
    /// Nội dung khi là tin văn bản; với ảnh là chú thích (caption). `None` nếu không có chữ.
    pub text: Option<String>,
    /// Ảnh đính kèm (ảnh thường hoặc tệp ảnh); `None` với sticker, video, tệp không phải ảnh...
    pub file: Option<IncomingFile>,
}

/// Ảnh của một tin nhắn, cần tải qua `getFile`
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IncomingFile {
    pub file_id: String,
    /// Kích thước khai báo của Telegram (byte); 0 nếu không có
    pub file_size: u64,
    pub mime: String,
    pub name: String,
}

/// Lần bấm nút inline (`callback_query`) đã rút gọn
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Callback {
    /// Id để `answerCallbackQuery`
    pub id: String,
    pub chat_type: String,
    pub chat_id: String,
    pub from_id: String,
    pub from_name: String,
    pub username: String,
    /// Tin chứa nút (để sửa tại chỗ)
    pub message_id: i64,
    pub data: String,
}

/// Rút gọn `callback_query`; `None` nếu không phải lần bấm nút trên tin của bot trong một chat
pub fn parse_callback(payload: &Value) -> Option<Callback> {
    let q = payload.get("callback_query")?;
    let from = q.get("from")?;
    if from.get("is_bot").and_then(Value::as_bool) == Some(true) {
        return None;
    }
    let msg = q.get("message")?;
    let chat = msg.get("chat")?;
    let name = ["first_name", "last_name"]
        .iter()
        .filter_map(|k| from.get(*k).and_then(Value::as_str))
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join(" ");
    Some(Callback {
        id: id_text(q.get("id")?)?,
        chat_type: chat.get("type").and_then(Value::as_str)?.to_string(),
        chat_id: id_text(chat.get("id")?)?,
        from_id: id_text(from.get("id")?)?,
        from_name: name,
        username: from
            .get("username")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .trim()
            .to_string(),
        message_id: msg.get("message_id").and_then(Value::as_i64)?,
        data: q.get("data").and_then(Value::as_str)?.to_string(),
    })
}

/// So sánh secret trong thời gian hằng số (không rò độ dài đúng theo thời gian phản hồi)
pub fn secret_matches(header: Option<&str>) -> bool {
    let expected = load_config().secret;
    if expected.is_empty() {
        return false;
    }
    let Some(got) = header else {
        return false;
    };
    let a = got.as_bytes();
    let b = expected.as_bytes();
    if a.len() != b.len() {
        return false;
    }
    a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

fn id_text(v: &Value) -> Option<String> {
    match v {
        Value::String(s) if !s.trim().is_empty() => Some(s.trim().to_string()),
        Value::Number(n) => Some(n.to_string()),
        _ => None,
    }
}

/// Rút gọn cập nhật. Trả `None` với cập nhật không phải tin nhắn, hoặc tin nhắn từ bot.
pub fn parse(payload: &Value) -> Option<Incoming> {
    let msg = payload.get("message")?;
    let chat = msg.get("chat")?;
    let chat_type = chat.get("type").and_then(Value::as_str)?.to_string();
    let from = msg.get("from")?;
    if from.get("is_bot").and_then(Value::as_bool) == Some(true) {
        return None;
    }
    let text = msg
        .get("text")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|t| !t.is_empty())
        .map(str::to_string);
    let file = image_file(msg);
    // Ảnh: chữ đi kèm là caption; không có chữ thì để trống (server dùng câu mặc định)
    let text = match (&file, text) {
        (Some(_), None) => msg
            .get("caption")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|t| !t.is_empty())
            .map(str::to_string),
        (_, text) => text,
    };
    let name = ["first_name", "last_name"]
        .iter()
        .filter_map(|k| from.get(*k).and_then(Value::as_str))
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join(" ");
    Some(Incoming {
        chat_type,
        chat_id: id_text(chat.get("id")?)?,
        from_id: id_text(from.get("id")?)?,
        from_name: name,
        username: from
            .get("username")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .trim()
            .to_string(),
        message_id: msg.get("message_id").and_then(id_text).unwrap_or_default(),
        text,
        file,
    })
}

/// Ảnh của tin nhắn: ảnh thường (`photo`, lấy kích thước lớn nhất là phần tử cuối) hoặc tệp ảnh (`document`
/// có MIME `image/*`). Các loại khác (sticker, video, PDF...) trả `None`.
fn image_file(msg: &Value) -> Option<IncomingFile> {
    let message_id = msg.get("message_id").and_then(id_text).unwrap_or_default();
    if let Some(photo) = msg.get("photo").and_then(Value::as_array) {
        let largest = photo.last()?;
        return Some(IncomingFile {
            file_id: largest.get("file_id").and_then(Value::as_str)?.to_string(),
            file_size: largest
                .get("file_size")
                .and_then(Value::as_u64)
                .unwrap_or(0),
            mime: "image/jpeg".to_string(),
            name: format!("photo_{message_id}.jpg"),
        });
    }
    let doc = msg.get("document")?;
    let mime = doc
        .get("mime_type")
        .and_then(Value::as_str)
        .unwrap_or_default();
    if !mime.starts_with("image/") {
        return None;
    }
    Some(IncomingFile {
        file_id: doc.get("file_id").and_then(Value::as_str)?.to_string(),
        file_size: doc.get("file_size").and_then(Value::as_u64).unwrap_or(0),
        mime: mime.to_string(),
        name: doc
            .get("file_name")
            .and_then(Value::as_str)
            .unwrap_or("image")
            .to_string(),
    })
}

/// Tải ảnh của một tin nhắn về dạng base64 (chạy trên luồng blocking: `curl` đồng bộ).
/// Ảnh quá lớn bị từ chối trước khi tải (theo `file_size` đã khai báo).
fn download_image(token: &str, file: &IncomingFile) -> Result<ChatImage, String> {
    let limit = crate::chat::attachments::MAX_IMAGE_BYTES as u64;
    if file.file_size > limit {
        return Err("Ảnh quá lớn (tối đa 20 MB)".to_string());
    }
    let resp = super::api::get_file(token, &file.file_id)?;
    if let Some(err) = super::api::api_error(&resp) {
        return Err(format!("Telegram không trả được ảnh: {err}"));
    }
    let path = resp
        .pointer("/result/file_path")
        .and_then(Value::as_str)
        .filter(|p| !p.is_empty())
        .ok_or_else(|| "Telegram không trả đường dẫn ảnh".to_string())?;
    let bytes = super::api::download_file(token, path)?;
    Ok(ChatImage {
        name: file.name.clone(),
        mime_type: file.mime.clone(),
        data_base64: base64::engine::general_purpose::STANDARD.encode(bytes),
    })
}

/// Ghi nhận người dùng (chạy trên luồng blocking). Tạo thư mục `TelegramBot_<id>` nếu đã chọn thư mục project.
fn record(inc: &Incoming) -> Option<TelegramUserRow> {
    store::telegram_user_seen(&inc.chat_id, &inc.username, &inc.from_name);
    if let Some(folder) = user_folder(&inc.chat_id) {
        if let Err(e) = std::fs::create_dir_all(&folder) {
            tracing::warn!("[TELEGRAM] không tạo được {}: {e}", folder.display());
        }
    }
    store::telegram_user_get(&inc.chat_id)
}

fn emit_update(state: &AppState) {
    if let Some(ns) = state.io.of("/") {
        let _ = ns.emit("telegram:update", &json!({}));
    }
}

fn turn_running(state: &AppState, conversation_id: &str) -> bool {
    if conversation_id.is_empty() {
        return false;
    }
    state
        .active_streams
        .lock()
        .ok()
        .and_then(|map| map.get(conversation_id).map(|s| s.is_running))
        .unwrap_or(false)
}

fn mark(event_id: Option<i64>, outcome: &str) {
    if let Some(id) = event_id {
        store::set_telegram_event_outcome(id, outcome);
    }
}

/// Xử lý một cập nhật đã xác thực. Chạy trong task nền; handler HTTP đã trả 200 trước đó.
pub async fn handle_event(state: AppState, payload: Value, event_id: Option<i64>) {
    if let Some(cb) = parse_callback(&payload) {
        handle_callback(state, cb, event_id).await;
        return;
    }
    let Some(inc) = parse(&payload) else {
        mark(
            event_id,
            "bỏ qua: không phải tin nhắn (cập nhật khác hoặc từ bot)",
        );
        return;
    };
    // Chỉ chat riêng: tin nhóm bị bỏ qua hoàn toàn (không ghi người dùng, không chạy lượt)
    if inc.chat_type != "private" {
        mark(event_id, "bỏ qua: không phải chat riêng");
        return;
    }
    let recorded = {
        let inc = inc.clone();
        tokio::task::spawn_blocking(move || record(&inc))
            .await
            .ok()
            .flatten()
    };
    emit_update(&state);
    let Some(user) = recorded else {
        mark(event_id, "lỗi: không ghi được người dùng");
        return;
    };
    mark(event_id, "đã ghi nhận tin riêng");
    if !user.allowed {
        mark(
            event_id,
            "đã ghi nhận người dùng (chưa được cho phép nên không xử lý)",
        );
        return;
    }
    if inc.text.is_none() && inc.file.is_none() {
        mark(
            event_id,
            "đã ghi nhận (người dùng được phép nhưng không phải tin văn bản hay ảnh)",
        );
        return;
    }
    let text = inc.text.clone().unwrap_or_default();
    // /huy: bỏ câu hỏi đang mở của chat (nếu có)
    if inc.file.is_none()
        && text.trim().eq_ignore_ascii_case("/huy")
        && question::cancel_open(&state, &inc.chat_id).await
    {
        mark(event_id, "đã bỏ câu hỏi (/huy)");
        emit_update(&state);
        return;
    }
    // Lệnh: trả lời ngay, không chạy lượt chat
    if !text.is_empty() {
        if let Some(cmd) = tc::parse(&text) {
            handle_command(&state, &inc, &user, cmd, event_id, None).await;
            return;
        }
    }
    if crate::setup::workspace_root().is_none() {
        mark(event_id, "lỗi: chưa chọn thư mục project");
        send_plain_async(inc.chat_id.clone(), NO_WORKSPACE.to_string()).await;
        return;
    }
    let client_id = reply::client_message_id(&inc.chat_id, &inc.message_id);
    // Telegram có thể gửi lại cùng một cập nhật: tin đã nhận thì không chạy lượt thứ hai
    let already = tokio::task::spawn_blocking({
        let id = client_id.clone();
        move || store::client_message_claimed(&id)
    })
    .await
    .unwrap_or(false);
    if already {
        mark(event_id, "trùng: tin này đã được nhận trước đó");
        return;
    }
    // Câu hỏi đang mở của chat (AI đã hỏi): tin văn bản này là đáp án, không chạy lượt mới
    if inc.file.is_none() && question::on_text(&state, &inc, &user, &text).await {
        mark(event_id, "đã nhận làm đáp án câu hỏi");
        emit_update(&state);
        return;
    }
    if !try_begin_turn(&inc.chat_id) || turn_running(&state, &user.conversation_id) {
        mark(
            event_id,
            "bận: đang có lượt chạy, đã báo người dùng gửi lại",
        );
        send_plain_async(inc.chat_id.clone(), BUSY_MESSAGE.to_string()).await;
        return;
    }
    launch_turn(
        &state,
        &inc.chat_id,
        &inc.message_id,
        &user,
        text,
        inc.file.clone(),
        event_id,
    )
    .await;
    emit_update(&state);
}

/// Chạy một lượt từ tin nhắn Telegram. `message_id` là id tin, hoặc `q<id>` với đáp án câu hỏi.
/// Gọi khi đã có khóa bận của chat (`try_begin_turn`); lỗi trước khi chạy được nhả khóa qua `on_turn_finished`.
pub async fn launch_turn(
    state: &AppState,
    chat_id: &str,
    message_id: &str,
    user: &TelegramUserRow,
    text: String,
    file: Option<IncomingFile>,
    event_id: Option<i64>,
) {
    let client_id = reply::client_message_id(chat_id, message_id);
    let cfg = load_config();
    let model = match crate::zalobot::resolve_model(&cfg.model) {
        Ok(m) => m,
        Err(e) => {
            mark(event_id, &format!("lỗi: {e}"));
            reply::on_turn_finished(&client_id, "", false, "", &e, false, false);
            return;
        }
    };
    let (project_path, project_name) = resolve_project(user);
    let labels = tokio::task::spawn_blocking(|| {
        zc::labels_with(crate::scanner::model_labels(), &zc::sandbox_entries_now())
    })
    .await
    .unwrap_or_default();
    let footer = tc::model_footer(&model, &labels);
    // Bản chờ trả lời trong DB: nếu server khởi động lại giữa lượt, lượt được nhận lại vẫn gửi được
    // Ảnh đính kèm: tải về trước khi tạo lượt. Lỗi thì báo người dùng và nhả đánh dấu bận
    let images = match file.clone() {
        Some(file) => {
            let token = cfg.token.clone();
            let loaded = tokio::task::spawn_blocking(move || download_image(&token, &file))
                .await
                .unwrap_or_else(|e| Err(e.to_string()));
            match loaded {
                Ok(image) => vec![image],
                Err(e) => {
                    mark(event_id, &format!("lỗi: tải ảnh thất bại: {e}"));
                    reply::on_turn_finished(&client_id, "", false, "", &e, false, false);
                    emit_update(state);
                    return;
                }
            }
        }
        None => Vec::new(),
    };
    store::telegram_pending_upsert(
        &client_id,
        chat_id,
        &project_name,
        &footer,
        &model,
        &project_path,
    );
    super::set_turn_meta(
        &client_id,
        super::TurnMeta {
            project: project_name,
            footer,
            model: model.clone(),
        },
    );
    let req = ChatSendRequest {
        prompt: text,
        project_path,
        conversation_id: user.conversation_id.clone(),
        agent_name: String::new(),
        model,
        images,
        client_message_id: Some(client_id.clone()),
        pm_mode: false,
        agy_account_id: None,
    };
    // Tin "Đang xử lý…" gửi ngay và tự thử lại nếu lỗi; cập nhật theo stream
    progress::start(state.clone(), client_id.clone());
    let res = crate::chat::handoff::send_routed(state.clone(), req).await;
    if res.ok {
        mark(event_id, "đã chạy lượt chat");
        // Lượt đầu tiên: conversation có thể chưa có lúc này; sẽ được ghi khi lượt kết thúc
        if !res.conversation_id.is_empty() && res.conversation_id != user.conversation_id {
            let chat_id = chat_id.to_string();
            let cid = res.conversation_id.clone();
            tokio::task::spawn_blocking(move || {
                store::telegram_user_set_conversation(&chat_id, &cid);
            });
        }
        state.broadcast_session_update(&res.conversation_id);
    } else {
        mark(event_id, &format!("lỗi: {}", res.error));
        reply::on_turn_finished(&client_id, "", false, "", &res.error, false, false);
    }
    emit_update(state);
}

const NO_WORKSPACE: &str = "Chưa chọn thư mục project trên máy chủ (Cài đặt → Thư mục project).";
const BUSY_MESSAGE: &str =
    "⏳ Cuộc hội thoại đang xử lý tin trước. Vui lòng gửi lại sau khi có trả lời.";
/// Trả lời khi lệnh đổi conversation bị chặn vì đang có lượt chạy
const BUSY_COMMAND: &str =
    "⏳ Cuộc hội thoại đang xử lý tin trước. Vui lòng thử lại sau khi có trả lời.";

async fn send_plain_async(chat_id: String, text: String) {
    tokio::task::spawn_blocking(move || {
        if let Err(e) = reply::send_plain(&chat_id, &text) {
            tracing::warn!("[TELEGRAM] gửi tin vào chat {chat_id} thất bại: {e}");
        }
    })
    .await
    .ok();
}

/// Thư mục làm việc và tên hiển thị của lượt: project đã chọn (nếu còn tồn tại), không thì `TelegramBot_<id>`
fn resolve_project(user: &TelegramUserRow) -> (String, String) {
    if !user.project_dir.is_empty() && Path::new(&user.project_dir).is_dir() {
        return (user.project_dir.clone(), dir_name(&user.project_dir));
    }
    let folder = user_folder(&user.user_id)
        .map(|p| p.to_string_lossy().into_owned())
        .unwrap_or_else(|| folder_name(&user.user_id));
    (folder, folder_name(&user.user_id))
}

/// Tên thư mục cuối của một đường dẫn (rỗng nếu không có)
fn dir_name(path: &str) -> String {
    Path::new(path)
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default()
}

/// Các model chọn được (cùng nguồn với menu của app), kèm nhãn hiển thị; thiếu nhãn thì dùng id
fn model_entries() -> Vec<ModelEntry> {
    let labels = crate::scanner::model_labels();
    let mut entries: Vec<ModelEntry> = crate::scanner::default_models()
        .into_iter()
        .map(|id| {
            let label = labels
                .get(&id)
                .map(|l| l.trim().to_string())
                .filter(|l| !l.is_empty())
                .unwrap_or_else(|| id.clone());
            ModelEntry { id, label }
        })
        .collect();
    // Model Claude/Codex của tài khoản sandbox đã đăng nhập (id có hậu tố `@<tài khoản>`)
    entries.extend(zc::sandbox_entries_now());
    entries
}

/// Cuộc trò chuyện hiển thị của project `dir` (mới nhất trước), tối đa `LIST_MAX_CONVERSATIONS`, dùng cho `/l`
fn project_conversations(dir: &str) -> Vec<ConvEntry> {
    let want = dir.trim_end_matches('/');
    let mut rows: Vec<_> = crate::scanner::scan_all_sessions(&HashMap::new(), None, 500)
        .into_iter()
        .filter(|s| s.project_path.trim_end_matches('/') == want)
        .collect();
    rows.sort_by(|a, b| b.updated_at.cmp(&a.updated_at));
    rows.into_iter()
        .take(zc::LIST_MAX_CONVERSATIONS)
        .map(|s| ConvEntry {
            id: s.id,
            title: s.title,
        })
        .collect()
}

/// Tiêu đề và provider (`source`) của một conversation theo id; `None` nếu không còn tồn tại
fn conversation_meta(id: &str) -> Option<(String, String)> {
    crate::scanner::scan_all_sessions(&HashMap::new(), None, 500)
        .into_iter()
        .find(|s| s.id == id)
        .map(|s| (s.title, s.source))
}

/// Danh sách gần nhất của một chat, theo loại (`last_list_kind`), dùng cho `/next` và `/prev`
struct Listing<'a> {
    kind: &'a str,
    stored_list: &'a str,
    stored_convs: &'a str,
    stored_models: &'a str,
    work_name: &'a str,
}

/// Trang `page` của danh sách gần nhất: trang thực tế (đã kẹp) và nội dung tin.
/// `None` khi chưa có danh sách nào hoặc danh sách rỗng.
fn render_listing(l: &Listing, page: i64) -> Option<(usize, String)> {
    let requested = page.max(1) as usize;
    match l.kind {
        "project" => {
            let names: Vec<String> = serde_json::from_str(l.stored_list).unwrap_or_default();
            if names.is_empty() {
                return None;
            }
            let page = zc::clamp_page(requested, names.len());
            Some((page, format_list(&names, "")))
        }
        "conversation" => {
            let entries: Vec<ConvEntry> = serde_json::from_str(l.stored_convs).unwrap_or_default();
            if entries.is_empty() {
                return None;
            }
            let page = zc::clamp_page(requested, entries.len());
            Some((page, format_conversations(&entries, l.work_name)))
        }
        "model" => {
            let groups: Vec<ModelEntry> = serde_json::from_str(l.stored_models).unwrap_or_default();
            if groups.is_empty() {
                return None;
            }
            let page = zc::clamp_page(requested, groups.len());
            Some((page, format_model_groups(&groups)))
        }
        "model_effort" => {
            let efforts: Vec<ModelEntry> =
                serde_json::from_str(l.stored_models).unwrap_or_default();
            if efforts.is_empty() {
                return None;
            }
            let page = zc::clamp_page(requested, efforts.len());
            Some((page, format_model_efforts(&efforts)))
        }
        _ => None,
    }
}

/// Lưu model đã chọn cho mọi lượt sau (cấu hình chung, như Zalo Bot)
fn save_model_choice(model_id: &str, title: &str) -> (&'static str, String) {
    if !super::save_model(model_id) {
        return ("lệnh: /s (lỗi)", notice("Không lưu được model."));
    }
    (
        "lệnh: /s model",
        notice(&format!(
            "Đã chọn model: {title}. Lượt tiếp theo sẽ dùng model này trong cuộc trò chuyện đang chọn."
        )),
    )
}

/// Xử lý lệnh trong chat riêng: `/dir`, `/s`, `/l`, `/m`, `/next`, `/prev`, `/new`, `/h`, `/start`
async fn handle_command(
    state: &AppState,
    inc: &Incoming,
    user: &TelegramUserRow,
    cmd: Command,
    event_id: Option<i64>,
    edit: Option<i64>,
) {
    let chat_id = inc.chat_id.clone();
    let stored_list = user.project_list.clone();
    let stored_convs = user.conversation_list.clone();
    let list_kind = user.last_list_kind.clone();
    let current_dir = user.project_dir.clone();
    let current_conv = user.conversation_id.clone();
    let default_folder = folder_name(&chat_id);
    // Thư mục làm việc hiện tại: project đã chọn, không thì thư mục TelegramBot_<id>
    let (work_dir, work_name) = resolve_project(user);
    // Đổi conversation (hoặc project) khi lượt đang chạy sẽ bị lượt đó ghi đè: chặn lại
    let busy = super::is_busy(&chat_id);
    let stored_models = user.model_list.clone();
    let page_now = user.list_page.max(1);
    let shows_list = matches!(
        cmd,
        Command::Dir | Command::List | Command::Model | Command::Next | Command::Prev
    );
    let is_select = matches!(cmd, Command::Select(_));
    let step: i64 = match &cmd {
        Command::Next => 1,
        Command::Prev => -1,
        _ => 0,
    };
    let (outcome, reply_html) = tokio::task::spawn_blocking(move || {
        let Some(root) = crate::setup::workspace_root() else {
            return ("lỗi: chưa có thư mục project", notice(NO_WORKSPACE));
        };
        let available = tc::list_project_names(&root);
        match cmd {
            Command::Dir => {
                let json = serde_json::to_string(&available).unwrap_or_else(|_| "[]".into());
                store::telegram_user_set_project_list(&chat_id, &json);
                (
                    "lệnh: /dir",
                    format_list(&available, &root.display().to_string()),
                )
            }
            Command::Select(arg) => {
                // Sau /l, số chọn conversation; tên (hoặc số sau /dir) vẫn chọn project
                let numeric = arg.trim().parse::<usize>().is_ok();
                // Sau /m: số đầu tiên chọn nhóm model, số thứ hai chọn mức suy nghĩ và lưu model
                if (list_kind == "model" || list_kind == "model_effort") && numeric {
                    let stored: Vec<ModelEntry> =
                        serde_json::from_str(&stored_models).unwrap_or_default();
                    if list_kind == "model_effort" {
                        return match zc::resolve_model_choice(&arg, &stored) {
                            Ok(entry) => save_model_choice(&entry.id, &zc::model_title(&entry)),
                            Err(e) => ("lệnh: /s (lỗi)", notice(&e)),
                        };
                    }
                    return match zc::resolve_model_choice(&arg, &stored) {
                        Ok(group) => {
                            let efforts = zc::model_efforts(&model_entries(), &group.id);
                            match efforts.as_slice() {
                                [] => (
                                    "lệnh: /s (lỗi)",
                                    notice("Nhóm model này không còn trong danh sách. Gõ /m để cập nhật."),
                                ),
                                // Model không có mức suy nghĩ: lưu luôn, không hỏi thêm
                                [only] if !zc::has_effort(&only.id) => {
                                    save_model_choice(&only.id, &zc::model_title(only))
                                }
                                _ => {
                                    let json = serde_json::to_string(&efforts)
                                        .unwrap_or_else(|_| "[]".into());
                                    store::telegram_user_set_model_list(
                                        &chat_id,
                                        &json,
                                        "model_effort",
                                    );
                                    (
                                        "lệnh: /s nhóm model",
                                        format_model_efforts(&efforts),
                                    )
                                }
                            }
                        }
                        Err(e) => ("lệnh: /s (lỗi)", notice(&e)),
                    };
                }
                if list_kind == "conversation" && numeric {
                    if busy {
                        return ("lệnh: /s (bận)", notice(BUSY_COMMAND));
                    }
                    let stored: Vec<ConvEntry> = serde_json::from_str(&stored_convs).unwrap_or_default();
                    return match zc::resolve_conversation(&arg, &stored) {
                        Ok(entry) => {
                            store::telegram_user_set_conversation(&chat_id, &entry.id);
                            (
                                "lệnh: /s cuộc trò chuyện",
                                notice(&format!(
                                    "Đã chọn cuộc trò chuyện: {}. Tin nhắn tiếp theo sẽ tiếp tục trong cuộc trò chuyện này.",
                                    zc::title_or_default(&entry.title)
                                )),
                            )
                        }
                        Err(e) => ("lệnh: /s (lỗi)", notice(&e)),
                    };
                }
                let stored: Vec<String> = serde_json::from_str(&stored_list).unwrap_or_default();
                match zc::resolve_select(&arg, &stored, &available) {
                    Ok(name) => {
                        let dir = root.join(&name).display().to_string();
                        let changed = dir != current_dir;
                        if changed && busy {
                            return ("lệnh: /s (bận)", notice(BUSY_COMMAND));
                        }
                        store::telegram_user_set_project_dir(&chat_id, &dir);
                        // Từ đây số trong /s hiểu theo danh sách project, không còn theo /l
                        store::telegram_user_set_list_kind_project(&chat_id);
                        let note = if changed {
                            " Cuộc trò chuyện sẽ bắt đầu mới trong thư mục này."
                        } else {
                            ""
                        };
                        ("lệnh: /s", notice(&format!("Đã chọn project: {name}.{note}")))
                    }
                    Err(e) => ("lệnh: /s (lỗi)", notice(&e)),
                }
            }
            Command::List => {
                let entries = project_conversations(&work_dir);
                let json = serde_json::to_string(&entries).unwrap_or_else(|_| "[]".into());
                store::telegram_user_set_conversation_list(&chat_id, &json);
                (
                    "lệnh: /l",
                    format_conversations(&entries, &work_name),
                )
            }
            Command::Model => {
                let groups = zc::model_groups(&model_entries());
                let json = serde_json::to_string(&groups).unwrap_or_else(|_| "[]".into());
                store::telegram_user_set_model_list(&chat_id, &json, "model");
                (
                    "lệnh: /m",
                    format_model_groups(&groups),
                )
            }
            Command::New => {
                if busy {
                    return ("lệnh: /new (bận)", notice(BUSY_COMMAND));
                }
                store::telegram_user_set_conversation(&chat_id, "");
                (
                    "lệnh: /new",
                    notice(&format!(
                        "Đã tạo cuộc trò chuyện mới trong {work_name}. Tin nhắn tiếp theo sẽ bắt đầu một cuộc trò chuyện mới."
                    )),
                )
            }
            Command::Next | Command::Prev => {
                let listing = Listing {
                    kind: &list_kind,
                    stored_list: &stored_list,
                    stored_convs: &stored_convs,
                    stored_models: &stored_models,
                    work_name: &work_name,
                };
                let requested = page_now + step;
                match render_listing(&listing, requested) {
                    None => (
                        "lệnh: /next (trống)",
                        notice("Chưa có danh sách để chuyển trang. Gõ /dir, /l hoặc /m trước."),
                    ),
                    Some((page, text)) => {
                        store::telegram_user_set_list_page(&chat_id, page as i64);
                        let note = if page as i64 == requested {
                            String::new()
                        } else if step > 0 {
                            notice("Đã ở trang cuối.") + "\n"
                        } else {
                            notice("Đã ở trang đầu.") + "\n"
                        };
                        ("lệnh: /next /prev", format!("{note}{text}"))
                    }
                }
            }
            Command::Help => {
                let folder = if current_dir.is_empty() {
                    format!("chưa chọn (đang làm việc trong {default_folder})")
                } else {
                    work_name.clone()
                };
                let conversation = if current_conv.is_empty() {
                    "chưa có (tin tiếp theo sẽ tạo cuộc trò chuyện mới)".to_string()
                } else {
                    conversation_meta(&current_conv)
                        .map(|(title, _)| zc::title_or_default(&title))
                        .unwrap_or_else(|| format!("(id {current_conv})"))
                };
                ("lệnh: /h", tc::format_help(&folder, &conversation))
            }
        }
    })
    .await
    .unwrap_or(("lỗi: lệnh", notice("Lỗi nội bộ khi xử lý lệnh.")));
    mark(event_id, outcome);
    // Bàn phím: danh sách vừa hiện (kể cả danh sách mức suy nghĩ sau khi chọn nhóm model) có nút chọn mục;
    // các trả lời khác chỉ có hàng menu
    let list_shown = (shows_list && outcome != "lệnh: /next (trống)")
        || (is_select && outcome == "lệnh: /s nhóm model");
    let markup = {
        let chat = inc.chat_id.clone();
        tokio::task::spawn_blocking(move || {
            let model = current_model_for_keyboard();
            let user = store::telegram_user_get(&chat);
            let labels = labels_for(user.as_ref(), &model);
            match user {
                Some(u) if list_shown => keyboard_for(&u, &model, &labels),
                _ => tc::menu_keyboard(&labels),
            }
        })
        .await
        .unwrap_or_else(|_| tc::menu_keyboard(&tc::menu_labels("", "", "")))
    };
    let chat = inc.chat_id.clone();
    let reply_text = reply_html.clone();
    let sent = tokio::task::spawn_blocking(move || {
        if let Some(message_id) = edit {
            // Sửa tin danh sách tại chỗ; không sửa được (tin quá cũ...) thì gửi tin mới
            if reply::edit_message(&chat, message_id, &reply_text, Some(&markup)).is_ok() {
                return Ok(());
            }
        }
        // Trả lời theo từng dòng: các dòng danh sách không chứa khối pre nên tách được an toàn
        let units: Vec<String> = reply_text.split('\n').map(str::to_string).collect();
        reply::send_units_markup(&chat, &units, Some(&markup))
    })
    .await
    .unwrap_or_else(|e| Err(e.to_string()));
    if let Err(e) = sent {
        tracing::warn!("[TELEGRAM] gửi trả lời lệnh thất bại: {e}");
    }
    emit_update(state);
}

/// Nhãn các nút menu theo trạng thái người dùng (project, cuộc trò chuyện) và model đang chọn
fn labels_for(user: Option<&TelegramUserRow>, model_id: &str) -> tc::MenuLabels {
    let project = user.map(|u| dir_name(&u.project_dir)).unwrap_or_default();
    let conversation = user
        .map(|u| u.conversation_id.clone())
        .filter(|id| !id.is_empty())
        .and_then(|id| conversation_meta(&id))
        .map(|(title, _)| zc::title_or_default(&title))
        .unwrap_or_default();
    let model = if model_id.is_empty() {
        String::new()
    } else {
        let labels = zc::labels_with(crate::scanner::model_labels(), &zc::sandbox_entries_now());
        zc::model_parts(model_id, &labels).0
    };
    tc::menu_labels(&project, &conversation, &model)
}

fn current_model_for_keyboard() -> String {
    crate::zalobot::resolve_model(&load_config().model).unwrap_or_default()
}

/// Nút chọn mục cho danh sách gần nhất của người dùng (theo `last_list_kind` và trang đang xem)
fn keyboard_for(user: &TelegramUserRow, current_model: &str, labels: &tc::MenuLabels) -> Value {
    let kind = user.last_list_kind.as_str();
    let items: Vec<(String, bool)> = match kind {
        "project" => {
            let names: Vec<String> = serde_json::from_str(&user.project_list).unwrap_or_default();
            let selected = dir_name(&user.project_dir);
            names
                .into_iter()
                .map(|n| {
                    let cur = !selected.is_empty() && n == selected;
                    (n, cur)
                })
                .collect()
        }
        "conversation" => {
            let entries: Vec<ConvEntry> =
                serde_json::from_str(&user.conversation_list).unwrap_or_default();
            entries
                .into_iter()
                .map(|e| {
                    let cur = !user.conversation_id.is_empty() && e.id == user.conversation_id;
                    (zc::title_or_default(&e.title), cur)
                })
                .collect()
        }
        "model" => {
            let groups: Vec<ModelEntry> =
                serde_json::from_str(&user.model_list).unwrap_or_default();
            let base = zc::split_effort(current_model).0;
            groups
                .into_iter()
                .map(|g| {
                    let cur = !current_model.is_empty() && g.id == base;
                    (g.label, cur)
                })
                .collect()
        }
        "model_effort" => {
            let efforts: Vec<ModelEntry> =
                serde_json::from_str(&user.model_list).unwrap_or_default();
            let labels: HashMap<String, String> = efforts
                .iter()
                .map(|e| (e.id.clone(), e.label.clone()))
                .collect();
            efforts
                .iter()
                .map(|e| {
                    let (_, mood) = zc::model_parts(&e.id, &labels);
                    (mood, !current_model.is_empty() && e.id == current_model)
                })
                .collect()
        }
        _ => return tc::menu_keyboard(labels),
    };
    tc::list_keyboard(kind, &items, user.list_page.max(1) as usize, labels)
}

/// Tin menu bấm được sửa tại chỗ khi và chỉ khi nó là tin bot gửi gần nhất của chat.
/// Tin cũ hơn (đã có tin bot khác sau nó) thì trả `None`: lệnh sẽ gửi tin mới ở cuối chat.
pub fn edit_target(latest_bot_message: i64, tapped: i64) -> Option<i64> {
    (latest_bot_message != 0 && latest_bot_message == tapped).then_some(tapped)
}

/// Xử lý một lần bấm nút inline: đổi thành lệnh tương đương rồi chạy qua `handle_command`.
/// Luôn gọi `answerCallbackQuery` để nút ngừng quay.
async fn handle_callback(state: AppState, cb: Callback, event_id: Option<i64>) {
    let answer = |text: &'static str| {
        let id = cb.id.clone();
        async move {
            tokio::task::spawn_blocking(move || reply::answer_callback(&id, text))
                .await
                .ok();
        }
    };
    if cb.chat_type != "private" {
        mark(event_id, "bỏ qua: nút bấm không phải chat riêng");
        answer("").await;
        return;
    }
    let inc = Incoming {
        chat_type: cb.chat_type.clone(),
        chat_id: cb.chat_id.clone(),
        from_id: cb.from_id.clone(),
        from_name: cb.from_name.clone(),
        username: cb.username.clone(),
        message_id: cb.message_id.to_string(),
        text: None,
        file: None,
    };
    let user = {
        let inc = inc.clone();
        tokio::task::spawn_blocking(move || record(&inc))
            .await
            .ok()
            .flatten()
    };
    let Some(user) = user.filter(|u| u.allowed) else {
        mark(event_id, "bỏ qua: nút bấm của người chưa được cho phép");
        answer("").await;
        return;
    };
    if cb.data.starts_with("aq:") {
        // Nút đáp án của câu hỏi (không phải nút menu)
        mark(event_id, "đáp án câu hỏi (nút)");
        question::on_callback(&state, &cb).await;
        return;
    }
    let Some(tap) = tc::parse_callback(&cb.data) else {
        mark(event_id, "bỏ qua: callback_data không hợp lệ");
        answer("Nút không hợp lệ.").await;
        return;
    };
    let stale = "Danh sách đã cũ, bấm lại menu để mở danh sách mới.";
    // Sửa tại chỗ chỉ khi tin được bấm là tin bot gửi gần nhất; tin cũ hơn thì trả lời bằng tin mới
    let latest = user.last_bot_message_id;
    let (cmd, edit) = match tap {
        tc::Tap::Go { cmd, replace } => {
            let edit = if replace {
                edit_target(latest, cb.message_id)
            } else {
                None
            };
            (cmd, edit)
        }
        tc::Tap::Select { kind, number } => {
            if kind != user.last_list_kind {
                mark(event_id, "bỏ qua: nút của danh sách đã cũ");
                answer(stale).await;
                return;
            }
            (
                Command::Select(number.to_string()),
                edit_target(latest, cb.message_id),
            )
        }
        tc::Tap::Page { kind, forward } => {
            if kind != user.last_list_kind {
                mark(event_id, "bỏ qua: nút của danh sách đã cũ");
                answer(stale).await;
                return;
            }
            let cmd = if forward {
                Command::Next
            } else {
                Command::Prev
            };
            (cmd, edit_target(latest, cb.message_id))
        }
    };
    // Tắt vòng quay ngay, rồi xử lý (lệnh có thể mất vài trăm ms vì quét conversation)
    answer("").await;
    handle_command(&state, &inc, &user, cmd, event_id, edit).await;
}

/// Phản hồi của webhook: Telegram chỉ cần HTTP 2xx
pub fn ack_body() -> Value {
    json!({ "ok": true })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn private_text(text: &str) -> Value {
        json!({
            "update_id": 10,
            "message": {
                "message_id": 7,
                "date": 1750316131,
                "from": {"id": 42, "is_bot": false, "first_name": "Ted", "last_name": "Nguyễn", "username": "ted"},
                "chat": {"id": 42, "type": "private", "first_name": "Ted"},
                "text": text
            }
        })
    }

    #[test]
    fn parses_private_text_message() {
        let inc = parse(&private_text("  làm tiếp đi ")).unwrap();
        assert_eq!(inc.chat_type, "private");
        assert_eq!(inc.chat_id, "42");
        assert_eq!(inc.from_id, "42");
        assert_eq!(inc.from_name, "Ted Nguyễn");
        assert_eq!(inc.username, "ted");
        assert_eq!(inc.message_id, "7");
        assert_eq!(inc.text.as_deref(), Some("làm tiếp đi"));
    }

    #[test]
    fn group_messages_are_parsed_but_marked_as_group() {
        let mut group = private_text("hi");
        group["message"]["chat"]["type"] = json!("supergroup");
        group["message"]["chat"]["id"] = json!(-100123);
        let inc = parse(&group).unwrap();
        assert_eq!(inc.chat_type, "supergroup");
        assert_eq!(inc.chat_id, "-100123");
    }

    #[test]
    fn ignores_bot_messages_and_non_message_updates() {
        let mut bot = private_text("hi");
        bot["message"]["from"]["is_bot"] = json!(true);
        assert!(parse(&bot).is_none());
        assert!(parse(&json!({"update_id": 1, "edited_message": {}})).is_none());
    }

    #[test]
    fn non_text_message_has_no_text() {
        let mut photo = private_text("");
        photo["message"].as_object_mut().unwrap().remove("text");
        photo["message"]["caption"] = json!("ảnh");
        let inc = parse(&photo).unwrap();
        assert!(inc.text.is_none());
    }

    #[test]
    fn photo_message_keeps_largest_size_and_caption() {
        let mut photo = private_text("");
        let msg = photo["message"].as_object_mut().unwrap();
        msg.remove("text");
        msg.insert("caption".to_string(), json!("xem hình này"));
        msg.insert(
            "photo".to_string(),
            json!([
                {"file_id": "small", "file_size": 984},
                {"file_id": "large", "file_size": 88000}
            ]),
        );
        let inc = parse(&photo).unwrap();
        assert_eq!(inc.text.as_deref(), Some("xem hình này"));
        let file = inc.file.expect("ảnh phải có tệp");
        assert_eq!(file.file_id, "large");
        assert_eq!(file.file_size, 88000);
        assert_eq!(file.mime, "image/jpeg");
        assert!(file.name.ends_with(".jpg"));
    }

    #[test]
    fn photo_without_caption_has_no_text_but_still_has_image() {
        let mut photo = private_text("");
        let msg = photo["message"].as_object_mut().unwrap();
        msg.remove("text");
        msg.insert(
            "photo".to_string(),
            json!([{"file_id": "only", "file_size": 5}]),
        );
        let inc = parse(&photo).unwrap();
        assert!(inc.text.is_none());
        assert_eq!(inc.file.unwrap().file_id, "only");
    }

    #[test]
    fn document_only_counts_when_it_is_an_image() {
        let mut doc = private_text("");
        doc["message"].as_object_mut().unwrap().remove("text");
        doc["message"]["document"] =
            json!({"file_id": "pdf1", "mime_type": "application/pdf", "file_name": "a.pdf"});
        assert!(parse(&doc).unwrap().file.is_none());

        doc["message"].as_object_mut().unwrap().insert("document".to_string(), json!({"file_id": "png1", "mime_type": "image/png", "file_name": "shot.png", "file_size": 2048}));
        let file = parse(&doc).unwrap().file.expect("tệp ảnh phải được nhận");
        assert_eq!(file.file_id, "png1");
        assert_eq!(file.mime, "image/png");
        assert_eq!(file.name, "shot.png");
    }

    #[test]
    fn sticker_is_not_an_image_attachment() {
        let mut sticker = private_text("");
        let msg = sticker["message"].as_object_mut().unwrap();
        msg.remove("text");
        msg.insert("sticker".to_string(), json!({"file_id": "st1"}));
        let inc = parse(&sticker).unwrap();
        assert!(inc.file.is_none());
        assert!(inc.text.is_none());
    }

    #[test]
    fn edit_only_when_tapped_message_is_latest_bot_message() {
        // Tin menu là tin bot gửi gần nhất: sửa tại chỗ
        assert_eq!(edit_target(99, 99), Some(99));
        // Đã có tin bot mới hơn: gửi tin mới
        assert_eq!(edit_target(104, 99), None);
        // Chưa ghi nhận tin nào (0): không sửa
        assert_eq!(edit_target(0, 0), None);
    }

    #[test]
    fn parses_callback_query() {
        let payload = json!({
            "update_id": 11,
            "callback_query": {
                "id": "cb1",
                "from": {"id": 42, "is_bot": false, "first_name": "Ted", "username": "ted"},
                "message": {"message_id": 99, "chat": {"id": 42, "type": "private"}},
                "data": "s:project:3"
            }
        });
        let cb = parse_callback(&payload).unwrap();
        assert_eq!(cb.id, "cb1");
        assert_eq!(cb.chat_id, "42");
        assert_eq!(cb.message_id, 99);
        assert_eq!(cb.data, "s:project:3");
        // không phải tin nhắn thường
        assert!(parse(&payload).is_none());
        assert!(parse_callback(&private_text("hi")).is_none());
    }

    #[test]
    fn ack_is_json_ok() {
        assert_eq!(ack_body(), json!({"ok": true}));
    }
}
