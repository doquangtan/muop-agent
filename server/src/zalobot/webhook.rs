//! Xử lý sự kiện webhook của Zalo Bot.
//!
//! - Chỉ xử lý tin nhắn trong nhóm (`chat.chat_type == "GROUP"`), bỏ qua tin của bot và tin chat riêng.
//! - Mỗi nhóm có thư mục `ZaloBot_<chat_id>` trong thư mục project và một conversation (tạo khi lượt đầu chạy).
//! - Mọi user gửi tin đều được ghi vào danh sách; chỉ user được bật "Cho phép" trong Cài đặt có prompt được chạy.

use super::commands::{self, Command};
use super::html::notice;
use super::{folder_name, group_folder, load_config, reply, try_begin_turn};
use crate::chat::AppState;
use crate::infra::store::{self, ZaloGroupRow};
use crate::models::ChatSendRequest;
use serde_json::{json, Value};
use std::collections::HashMap;

/// Sự kiện đã rút gọn từ payload của Zalo
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Incoming {
    /// `PRIVATE` (chat riêng) hoặc `GROUP`. Chỉ `PRIVATE` được xử lý.
    pub chat_type: String,
    pub chat_id: String,
    pub from_id: String,
    pub from_name: String,
    pub message_id: String,
    /// Nội dung khi là tin nhắn văn bản; `None` với ảnh, sticker, file... (không xử lý, chỉ ghi user)
    pub text: Option<String>,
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

/// Rút gọn payload. Trả `None` với sự kiện không cần xử lý (chat riêng, tin của bot, không phải tin nhắn).
pub fn parse(payload: &Value) -> Option<Incoming> {
    let event = payload.get("event_name")?.as_str()?;
    if !event.ends_with(".received") {
        return None;
    }
    let msg = payload.get("message")?;
    let chat = msg.get("chat")?;
    let chat_type = chat.get("chat_type").and_then(Value::as_str)?.to_string();
    let from = msg.get("from")?;
    if from.get("is_bot").and_then(Value::as_bool) == Some(true) {
        return None;
    }
    let text = if event == "message.text.received" {
        msg.get("text")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|t| !t.is_empty())
            .map(str::to_string)
    } else {
        None
    };
    Some(Incoming {
        chat_type,
        chat_id: id_text(chat.get("id")?)?,
        from_id: id_text(from.get("id")?)?,
        from_name: from
            .get("display_name")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .trim()
            .to_string(),
        message_id: msg.get("message_id").and_then(id_text).unwrap_or_default(),
        text,
    })
}

/// Ghi nhận nhóm và user (chạy trên luồng blocking). `None` nếu chưa chọn thư mục project.
fn record(inc: &Incoming) -> Option<ZaloGroupRow> {
    let Some(folder) = group_folder(&inc.chat_id) else {
        tracing::warn!(
            "[ZALO_BOT] nhận tin từ chat {} nhưng chưa chọn thư mục project; bỏ qua",
            inc.chat_id
        );
        return None;
    };
    if let Err(e) = std::fs::create_dir_all(&folder) {
        tracing::warn!("[ZALO_BOT] không tạo được {}: {e}", folder.display());
        return None;
    }
    store::zalo_group_ensure(&inc.chat_id, &inc.chat_type, "", &folder.to_string_lossy());
    store::zalo_group_user_seen(&inc.chat_id, &inc.from_id, &inc.from_name);
    store::zalo_group_get(&inc.chat_id)
}

fn emit_update(state: &AppState) {
    if let Some(ns) = state.io.of("/") {
        let _ = ns.emit("zalobot:update", &json!({}));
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

/// Xử lý một sự kiện đã xác thực. Gọi trong task nền; handler HTTP đã trả 200 trước đó.
/// Ghi kết quả xử lý của sự kiện vào DB (bỏ qua nếu không có id)
fn mark(event_id: Option<i64>, outcome: &str) {
    if let Some(id) = event_id {
        store::set_zalo_event_outcome(id, outcome);
    }
}

pub async fn handle_event(state: AppState, payload: Value, event_id: Option<i64>) {
    let Some(inc) = parse(&payload) else {
        mark(
            event_id,
            "bỏ qua: không phải tin nhắn (bot hoặc sự kiện khác)",
        );
        return;
    };
    // Chỉ xử lý chat riêng; tin nhóm bị bỏ qua hoàn toàn (không ghi nhóm, không ghi user, không chạy lượt)
    if inc.chat_type != "PRIVATE" {
        mark(event_id, "bỏ qua: tin nhóm (chỉ xử lý chat riêng)");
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
    let Some(group) = recorded else {
        mark(
            event_id,
            "bỏ qua: chưa chọn thư mục project nên chưa tạo được nhóm",
        );
        return;
    };
    mark(event_id, "đã ghi nhận chat riêng");
    // Quyền theo người dùng (công tắc "Cho phép" trong Cài đặt): người chưa được cho phép không được xử lý
    let allowed = {
        let id = inc.from_id.clone();
        tokio::task::spawn_blocking(move || store::zalo_user_is_allowed(&id))
            .await
            .unwrap_or(false)
    };
    if !allowed {
        mark(
            event_id,
            "đã ghi nhận user (chưa được cho phép nên không xử lý)",
        );
        return;
    }
    let Some(text) = inc.text.clone() else {
        mark(
            event_id,
            "đã ghi nhận (user được cho phép nhưng không phải tin văn bản)",
        );
        return;
    };
    // Lệnh /dir, /s: trả lời ngay, không chạy lượt chat
    if let Some(cmd) = super::commands::parse(&text) {
        handle_command(&inc, &group, cmd, event_id).await;
        return;
    }
    let client_id = reply::client_message_id(&inc.chat_id, &inc.message_id);
    // Zalo có thể gửi lại cùng một sự kiện: tin đã nhận thì không chạy lượt thứ hai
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
    if !try_begin_turn(&inc.chat_id) || turn_running(&state, &group.conversation_id) {
        // Lượt trước của nhóm chưa xong: không chèn vào, báo người dùng gửi lại sau
        mark(
            event_id,
            "bận: nhóm đang có lượt chạy, đã báo người dùng gửi lại",
        );
        let busy = "⏳ Cuộc hội thoại đang xử lý tin trước. Vui lòng gửi lại sau khi có trả lời.";
        spawn_send(inc.chat_id.clone(), busy.to_string());
        return;
    }
    let cfg = load_config();
    let model = match super::resolve_model(&cfg.model) {
        Ok(m) => m,
        Err(e) => {
            mark(event_id, &format!("lỗi: {e}"));
            reply::on_turn_finished(&client_id, "", false, "", &e, false, false);
            return;
        }
    };
    let (project_path, project_name) = resolve_project(&group, &inc.chat_id);
    // Nhãn của câu trả lời: tên project và @model - mức suy nghĩ (dùng khi lượt kết thúc)
    let labels = tokio::task::spawn_blocking(|| {
        commands::labels_with(
            crate::scanner::model_labels(),
            &commands::sandbox_entries_now(),
        )
    })
    .await
    .unwrap_or_default();
    let footer = super::commands::model_footer(&model, &labels);
    // Ghi bản chờ trả lời trong DB: nếu server khởi động lại giữa lượt, lượt được nhận lại vẫn gửi được
    store::zalo_pending_upsert(&client_id, &inc.chat_id, &project_name, &footer, &model);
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
        conversation_id: group.conversation_id.clone(),
        agent_name: String::new(),
        model,
        images: Vec::new(),
        client_message_id: Some(client_id.clone()),
        pm_mode: false,
        agy_account_id: None,
    };
    send_typing_once(inc.chat_id.clone()).await;
    let res = crate::chat::handoff::send_routed(state.clone(), req).await;
    if res.ok {
        mark(event_id, "đã chạy lượt chat");
        // Lượt đầu tiên: conversation có thể chưa có lúc này; sẽ được ghi khi lượt kết thúc
        if !res.conversation_id.is_empty() && res.conversation_id != group.conversation_id {
            let chat_id = inc.chat_id.clone();
            let cid = res.conversation_id.clone();
            tokio::task::spawn_blocking(move || {
                store::zalo_group_set_conversation(&chat_id, &cid);
            });
        }
        state.broadcast_session_update(&res.conversation_id);
    } else {
        mark(event_id, &format!("lỗi: {}", res.error));
        reply::on_turn_finished(&client_id, "", false, "", &res.error, false, false);
    }
    emit_update(&state);
}

/// Gửi `typing` (`sendChatAction`) một lần ngay khi bot nhận prompt từ Zalo.
/// Lỗi chỉ ghi log, không làm hỏng lượt chat.
async fn send_typing_once(chat_id: String) {
    let res = tokio::task::spawn_blocking(move || reply::send_typing(&chat_id))
        .await
        .unwrap_or_else(|e| Err(e.to_string()));
    if let Err(e) = res {
        tracing::warn!("[ZALO_BOT] sendChatAction typing thất bại: {e}");
    }
}

/// Thư mục làm việc và tên hiển thị của lượt: project đã chọn (nếu còn tồn tại), không thì `ZaloBot_<id>`
fn resolve_project(group: &ZaloGroupRow, chat_id: &str) -> (String, String) {
    if !group.project_dir.is_empty() && std::path::Path::new(&group.project_dir).is_dir() {
        let name = std::path::Path::new(&group.project_dir)
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_default();
        return (group.project_dir.clone(), name);
    }
    let folder = if group.folder_path.is_empty() {
        group_folder(chat_id)
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_else(|| folder_name(chat_id))
    } else {
        group.folder_path.clone()
    };
    (folder, folder_name(chat_id))
}

/// Trả lời khi lệnh đổi conversation bị chặn vì nhóm đang có lượt chạy
const BUSY_COMMAND: &str =
    "⏳ Cuộc hội thoại đang xử lý tin trước. Vui lòng thử lại sau khi có trả lời.";

/// Các model chọn được (cùng nguồn với menu của app), kèm nhãn hiển thị; thiếu nhãn thì dùng id
fn model_entries() -> Vec<commands::ModelEntry> {
    let labels = crate::scanner::model_labels();
    let mut entries: Vec<commands::ModelEntry> = crate::scanner::default_models()
        .into_iter()
        .map(|id| {
            let label = labels
                .get(&id)
                .map(|l| l.trim().to_string())
                .filter(|l| !l.is_empty())
                .unwrap_or_else(|| id.clone());
            commands::ModelEntry { id, label }
        })
        .collect();
    // Model Claude/Codex của tài khoản sandbox đã đăng nhập (id có hậu tố `@<tài khoản>`)
    entries.extend(commands::sandbox_entries_now());
    entries
}

/// Cuộc trò chuyện hiển thị của project `dir` (mới nhất trước), tối đa `LIST_MAX_CONVERSATIONS`, dùng cho `/l`.
/// Khác provider với model vẫn chọn được: lượt gửi tự bàn giao sang provider của model (chat/thread).
fn project_conversations(dir: &str) -> Vec<commands::ConvEntry> {
    let want = dir.trim_end_matches('/');
    let mut rows: Vec<_> = crate::scanner::scan_all_sessions(&HashMap::new(), None, 500)
        .into_iter()
        .filter(|s| s.project_path.trim_end_matches('/') == want)
        .collect();
    rows.sort_by(|a, b| b.updated_at.cmp(&a.updated_at));
    rows.into_iter()
        .take(commands::LIST_MAX_CONVERSATIONS)
        .map(|s| commands::ConvEntry {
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

/// Tên thư mục cuối của một đường dẫn (rỗng nếu không có)
fn dir_name(path: &str) -> String {
    std::path::Path::new(path)
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default()
}

/// Danh sách gần nhất của một chat, theo loại (`last_list_kind`), dùng cho `/next` và `/prev`
struct Listing<'a> {
    kind: &'a str,
    stored_list: &'a str,
    stored_convs: &'a str,
    stored_models: &'a str,
    selected_dir: &'a str,
    default_folder: &'a str,
    current_conv: &'a str,
    work_name: &'a str,
    current_model: &'a str,
}

/// Nội dung trang `page` của danh sách gần nhất: trang thực tế (đã kẹp) và nội dung.
/// `None` khi chưa có danh sách nào hoặc danh sách rỗng.
fn render_listing(l: &Listing, page: i64) -> Option<(usize, String)> {
    let requested = page.max(1) as usize;
    match l.kind {
        "project" => {
            let names: Vec<String> = serde_json::from_str(l.stored_list).unwrap_or_default();
            if names.is_empty() {
                return None;
            }
            let page = commands::clamp_page(requested, names.len());
            Some((
                page,
                commands::format_list(&names, l.selected_dir, "", l.default_folder, page),
            ))
        }
        "conversation" => {
            let entries: Vec<commands::ConvEntry> =
                serde_json::from_str(l.stored_convs).unwrap_or_default();
            if entries.is_empty() {
                return None;
            }
            let page = commands::clamp_page(requested, entries.len());
            Some((
                page,
                commands::format_conversations(&entries, l.current_conv, l.work_name, page),
            ))
        }
        "model" => {
            let groups: Vec<commands::ModelEntry> =
                serde_json::from_str(l.stored_models).unwrap_or_default();
            if groups.is_empty() {
                return None;
            }
            let page = commands::clamp_page(requested, groups.len());
            Some((
                page,
                commands::format_model_groups(&groups, l.current_model, page),
            ))
        }
        "model_effort" => {
            let efforts: Vec<commands::ModelEntry> =
                serde_json::from_str(l.stored_models).unwrap_or_default();
            if efforts.is_empty() {
                return None;
            }
            let page = commands::clamp_page(requested, efforts.len());
            Some((
                page,
                commands::format_model_efforts(&efforts, l.current_model, page),
            ))
        }
        _ => None,
    }
}

/// Lưu model đã chọn. Cuộc trò chuyện đang chọn không bị khóa khi khác provider: lượt sau tự bàn giao.
fn save_model_choice(model_id: &str, title: &str) -> (&'static str, String) {
    if !super::save_model(model_id) {
        return ("lệnh: /s (lỗi)", "Không lưu được model.".to_string());
    }
    (
        "lệnh: /s model",
        format!("Đã chọn model: {title}. Lượt tiếp theo sẽ dùng model này trong cuộc trò chuyện đang chọn."),
    )
}

/// Xử lý lệnh trong chat riêng: `/dir`, `/s`, `/l`, `/m`, `/next`, `/prev`, `/new`, `/h`
async fn handle_command(inc: &Incoming, group: &ZaloGroupRow, cmd: Command, event_id: Option<i64>) {
    let chat_id = inc.chat_id.clone();
    let stored_list = group.project_list.clone();
    let stored_convs = group.conversation_list.clone();
    let list_kind = group.last_list_kind.clone();
    let current_dir = group.project_dir.clone();
    let current_conv = group.conversation_id.clone();
    let default_folder = folder_name(&chat_id);
    // Thư mục làm việc hiện tại: project đã chọn, không thì thư mục ZaloBot_<id>
    let (work_dir, work_name) = resolve_project(group, &chat_id);
    // Đổi conversation (hoặc project) khi lượt đang chạy sẽ bị lượt đó ghi đè: chặn lại
    let busy = super::is_busy(&chat_id);
    let current_model = super::resolve_model(&load_config().model).unwrap_or_default();
    let stored_models = group.model_list.clone();
    let page_now = group.list_page.max(1);
    let step: i64 = match &cmd {
        Command::Next => 1,
        Command::Prev => -1,
        _ => 0,
    };
    let selected_dir = dir_name(&current_dir);
    let (outcome, reply_text) = tokio::task::spawn_blocking(move || {
        let Some(root) = crate::setup::workspace_root() else {
            return (
                "lỗi: chưa có thư mục project",
                "Chưa chọn thư mục project trên máy chủ (Cài đặt → Thư mục project).".to_string(),
            );
        };
        let available = commands::list_project_names(&root);
        match cmd {
            Command::Dir => {
                let json = serde_json::to_string(&available).unwrap_or_else(|_| "[]".into());
                store::zalo_group_set_project_list(&chat_id, &json);
                let selected = std::path::Path::new(&current_dir)
                    .file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .unwrap_or_default();
                (
                    "lệnh: /dir",
                    commands::format_list(
                        &available,
                        &selected,
                        &root.display().to_string(),
                        &default_folder,
                        1,
                    ),
                )
            }
            Command::Select(arg) => {
                // Sau /l, số chọn conversation; tên (hoặc số sau /dir) vẫn chọn project
                let numeric = arg.trim().parse::<usize>().is_ok();
                // Sau /m: số đầu tiên chọn nhóm model, số thứ hai chọn mức suy nghĩ và lưu model
                if (list_kind == "model" || list_kind == "model_effort") && numeric {
                    let stored: Vec<commands::ModelEntry> =
                        serde_json::from_str(&stored_models).unwrap_or_default();
                    if list_kind == "model_effort" {
                        return match commands::resolve_model_choice(&arg, &stored) {
                            Ok(entry) => {
                                save_model_choice(&entry.id, &commands::model_title(&entry))
                            }
                            Err(e) => ("lệnh: /s (lỗi)", e),
                        };
                    }
                    return match commands::resolve_model_choice(&arg, &stored) {
                        Ok(group) => {
                            let efforts = commands::model_efforts(&model_entries(), &group.id);
                            match efforts.as_slice() {
                                [] => (
                                    "lệnh: /s (lỗi)",
                                    "Nhóm model này không còn trong danh sách. Gõ /m để cập nhật.".to_string(),
                                ),
                                // Model không có mức suy nghĩ: lưu luôn, không hỏi thêm
                                [only] if !commands::has_effort(&only.id) => {
                                    save_model_choice(&only.id, &commands::model_title(only))
                                }
                                _ => {
                                    let json = serde_json::to_string(&efforts).unwrap_or_else(|_| "[]".into());
                                    store::zalo_group_set_model_list(&chat_id, &json, "model_effort");
                                    (
                                        "lệnh: /s nhóm model",
                                        commands::format_model_efforts(&efforts, &current_model, 1),
                                    )
                                }
                            }
                        }
                        Err(e) => ("lệnh: /s (lỗi)", e),
                    };
                }
                if list_kind == "conversation" && numeric {
                    if busy {
                        return ("lệnh: /s (bận)", BUSY_COMMAND.to_string());
                    }
                    let stored: Vec<commands::ConvEntry> =
                        serde_json::from_str(&stored_convs).unwrap_or_default();
                    return match commands::resolve_conversation(&arg, &stored) {
                        Ok(entry) => {
                            store::zalo_group_set_conversation(&chat_id, &entry.id);
                            (
                                "lệnh: /s cuộc trò chuyện",
                                format!(
                                    "Đã chọn cuộc trò chuyện: {}. Tin nhắn tiếp theo sẽ tiếp tục trong cuộc trò chuyện này.",
                                    commands::title_or_default(&entry.title)
                                ),
                            )
                        }
                        Err(e) => ("lệnh: /s (lỗi)", e),
                    };
                }
                let stored: Vec<String> = serde_json::from_str(&stored_list).unwrap_or_default();
                match commands::resolve_select(&arg, &stored, &available) {
                    Ok(name) => {
                        let dir = root.join(&name).display().to_string();
                        let changed = dir != current_dir;
                        if changed && busy {
                            return ("lệnh: /s (bận)", BUSY_COMMAND.to_string());
                        }
                        store::zalo_group_set_project_dir(&chat_id, &dir);
                        // Từ đây số trong /s hiểu theo danh sách project, không còn theo /l
                        store::zalo_group_set_list_kind_project(&chat_id);
                        let note = if changed {
                            " Cuộc trò chuyện sẽ bắt đầu mới trong thư mục này."
                        } else {
                            ""
                        };
                        ("lệnh: /s", format!("Đã chọn project: {name}.{note}"))
                    }
                    Err(e) => ("lệnh: /s (lỗi)", e),
                }
            }
            Command::List => {
                let entries = project_conversations(&work_dir);
                let json = serde_json::to_string(&entries).unwrap_or_else(|_| "[]".into());
                store::zalo_group_set_conversation_list(&chat_id, &json);
                (
                    "lệnh: /l",
                    commands::format_conversations(&entries, &current_conv, &work_name, 1),
                )
            }
            Command::Model => {
                let groups = commands::model_groups(&model_entries());
                let json = serde_json::to_string(&groups).unwrap_or_else(|_| "[]".into());
                store::zalo_group_set_model_list(&chat_id, &json, "model");
                (
                    "lệnh: /m",
                    commands::format_model_groups(&groups, &current_model, 1),
                )
            }
            Command::New => {
                if busy {
                    return ("lệnh: /new (bận)", BUSY_COMMAND.to_string());
                }
                store::zalo_group_set_conversation(&chat_id, "");
                (
                    "lệnh: /new",
                    format!(
                        "Đã tạo cuộc trò chuyện mới trong {work_name}. Tin nhắn tiếp theo sẽ bắt đầu một cuộc trò chuyện mới."
                    ),
                )
            }
            Command::Next | Command::Prev => {
                let listing = Listing {
                    kind: &list_kind,
                    stored_list: &stored_list,
                    stored_convs: &stored_convs,
                    stored_models: &stored_models,
                    selected_dir: &selected_dir,
                    default_folder: &default_folder,
                    current_conv: &current_conv,
                    work_name: &work_name,
                    current_model: &current_model,
                };
                let requested = page_now + step;
                match render_listing(&listing, requested) {
                    None => (
                        "lệnh: /next (trống)",
                        "Chưa có danh sách để chuyển trang. Gõ /dir, /l hoặc /m trước.".to_string(),
                    ),
                    Some((page, text)) => {
                        store::zalo_group_set_list_page(&chat_id, page as i64);
                        let note = if page as i64 == requested {
                            String::new()
                        } else if step > 0 {
                            notice("Đã ở trang cuối.")
                        } else {
                            notice("Đã ở trang đầu.")
                        };
                        ("lệnh: /next /prev", format!("{note}{text}"))
                    }
                }
            }
            Command::Help => {
                let folder = if current_dir.is_empty() {
                    format!("chưa chọn (đang làm việc trong `{default_folder}`)")
                } else {
                    work_name.clone()
                };
                let conversation = if current_conv.is_empty() {
                    "chưa có (tin tiếp theo sẽ tạo cuộc trò chuyện mới)".to_string()
                } else {
                    conversation_meta(&current_conv)
                        .map(|(title, _)| commands::title_or_default(&title))
                        .unwrap_or_else(|| format!("(id {current_conv})"))
                };
                ("lệnh: /h", commands::format_help(&folder, &conversation))
            }
        }
    })
    .await
    .unwrap_or(("lỗi: lệnh", "Lỗi nội bộ khi xử lý lệnh.".to_string()));
    mark(event_id, outcome);
    // Kết quả định dạng sẵn luôn bắt đầu bằng thẻ HTML (`<div>`, `<h4>`); thông báo còn lại là văn bản thuần
    let reply_html = if reply_text.starts_with('<') {
        reply_text
    } else {
        notice(&reply_text)
    };
    let chat = inc.chat_id.clone();
    if let Err(e) = tokio::task::spawn_blocking(move || reply::send_html(&chat, &reply_html))
        .await
        .unwrap_or_else(|e| Err(e.to_string()))
    {
        tracing::warn!("[ZALO_BOT] gửi trả lời lệnh thất bại: {e}");
    }
}

fn spawn_send(chat_id: String, text: String) {
    tokio::task::spawn_blocking(move || {
        if let Err(e) = reply::send_plain(&chat_id, &text) {
            tracing::warn!("[ZALO_BOT] gửi tin vào nhóm {chat_id} thất bại: {e}");
        }
    });
}

/// Phản hồi của webhook khi Zalo gửi sự kiện (mẫu trong tài liệu Zalo)
pub fn ack_body() -> Value {
    json!({ "message": "Success" })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn group_text(text: &str) -> Value {
        json!({
            "event_name": "message.text.received",
            "message": {
                "message_id": "m-1",
                "date": 1750316131602u64,
                "message_type": "CHAT_TEXT",
                "from": {"id": "u-1", "display_name": "Ted", "is_bot": false},
                "chat": {"id": "g-9", "chat_type": "GROUP"},
                "text": text
            }
        })
    }

    #[test]
    fn parses_group_text_message() {
        let inc = parse(&group_text("  làm tiếp đi ")).unwrap();
        assert_eq!(inc.chat_id, "g-9");
        assert_eq!(inc.from_id, "u-1");
        assert_eq!(inc.from_name, "Ted");
        assert_eq!(inc.message_id, "m-1");
        assert_eq!(inc.text.as_deref(), Some("làm tiếp đi"));
    }

    #[test]
    fn parses_private_chat_and_keeps_chat_type() {
        let mut private = group_text("hi");
        private["message"]["chat"]["chat_type"] = json!("PRIVATE");
        let inc = parse(&private).unwrap();
        assert_eq!(inc.chat_type, "PRIVATE");
        assert_eq!(parse(&group_text("hi")).unwrap().chat_type, "GROUP");
    }

    #[test]
    fn ignores_bot_messages() {
        let mut bot = group_text("hi");
        bot["message"]["from"]["is_bot"] = json!(true);
        assert!(parse(&bot).is_none());
    }

    #[test]
    fn non_text_group_message_is_recorded_without_text() {
        let mut photo = group_text("");
        photo["event_name"] = json!("message.image.received");
        photo["message"]["photo_url"] = json!("https://example.com/p.jpg");
        photo["message"]["caption"] = json!("ảnh");
        let inc = parse(&photo).unwrap();
        assert!(inc.text.is_none());
        assert_eq!(inc.from_id, "u-1");
    }

    #[test]
    fn numeric_ids_are_accepted() {
        let mut p = group_text("x");
        p["message"]["chat"]["id"] = json!(123456789);
        p["message"]["from"]["id"] = json!(42);
        let inc = parse(&p).unwrap();
        assert_eq!(inc.chat_id, "123456789");
        assert_eq!(inc.from_id, "42");
    }

    #[test]
    fn ignores_non_message_events() {
        assert!(parse(&json!({"event_name": "bot.started"})).is_none());
    }
}
