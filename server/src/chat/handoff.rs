//! Đổi provider giữa hai conversation trên cùng máy (agy ↔ Claude) bằng cơ chế tiếp tục (continuation).
//!
//! Khi người dùng chọn model của provider khác với conversation đang mở, lượt gửi đi qua đây thay vì
//! `chat/send`:
//! - Lần đầu sang provider đó: tạo conversation mới của provider đích, prompt kèm toàn bộ ngữ cảnh của
//!   conversation nguồn (`build_handoff_prompt`).
//! - Các lần sau: tiếp tục đúng conversation đích đã liên kết, chỉ kèm phần mới của conversation nguồn
//!   (`build_delta_prompt`), theo mốc `src_synced_step`.
//!
//! Liên kết lưu trong `local_handoffs` theo hai chiều: nguồn → đích và đích → nguồn, để đổi ngược lại
//! cũng tiếp tục đúng conversation. Conversation đích được trả về để giao diện chuyển sang đó (như lượt
//! tạo conversation mới), nên không cần đồng bộ luồng sự kiện của đích về conversation nguồn.

use crate::bridge::continuation::{best_share_url, build_delta_prompt, build_handoff_prompt};
use crate::chat::thread;
use crate::chat::{self, AppState};
use crate::infra::store::{self, LocalHandoffRow, ThreadMemberRow};
use crate::models::{AgentStep, ChatImage, ChatSendRequest, ChatSendResponse};
use crate::scanner;
use chrono::Utc;
use serde::Deserialize;
use std::collections::HashMap;
use std::sync::{Mutex, OnceLock};
use std::time::Duration;
use tokio::sync::oneshot;

/// Tiền tố mã tin nhắn của lượt bàn giao (để nhận ra lượt khi conversation đích được biết)
pub(super) const CLIENT_PREFIX: &str = "handoff:";
/// Thời gian chờ conversation đích xuất hiện (agy có thể mất vài giây để tạo cuộc hội thoại mới)
const TARGET_WAIT: Duration = Duration::from_secs(60);
/// Nhãn nguồn trong prompt bàn giao: cùng máy, nên ghi rõ là máy này
const SAME_MACHINE: &str = "máy này";

static WAITERS: OnceLock<Mutex<HashMap<String, oneshot::Sender<String>>>> = OnceLock::new();

fn waiters() -> &'static Mutex<HashMap<String, oneshot::Sender<String>>> {
    WAITERS.get_or_init(|| Mutex::new(HashMap::new()))
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HandoffRequest {
    /// Conversation đang mở (nguồn)
    #[serde(default)]
    pub conversation_id: String,
    #[serde(default)]
    pub prompt: String,
    #[serde(default)]
    pub project_path: String,
    /// Model của provider đích (khác provider của conversation nguồn)
    #[serde(default)]
    pub model: String,
    #[serde(default)]
    pub agent_name: String,
    #[serde(default)]
    pub images: Vec<ChatImage>,
    #[serde(default)]
    pub client_message_id: Option<String>,
    /// Lượt của model điều phối (PM): giữ cờ này khi chuyển sang thành viên khác của chuỗi để lượt con vẫn
    /// nhận ngữ cảnh `<muop-pm-context>`
    #[serde(default)]
    pub pm_mode: bool,
    /// Tài khoản agy sandbox của conversation ĐÍCH (`sb-...`), chỉ có nghĩa khi model đích là agy. Rỗng, thiếu
    /// hoặc `main` là tài khoản chính. Đổi tài khoản agy cũng là bàn giao: dữ liệu hội thoại nằm ở thư mục
    /// riêng của từng tài khoản nên không thể tiếp tục cùng một conversation.
    #[serde(default)]
    pub agy_account_id: Option<String>,
}

/// Khóa provider dùng để so sánh nguồn/đích và lưu liên kết bàn giao: tài khoản sandbox là một "provider" riêng
/// (`agy@<id>`), còn Claude, Codex và agy tài khoản chính giữ nguyên tên.
fn provider_key(provider: &str, account_id: &str) -> String {
    if provider == "agy" && !account_id.trim().is_empty() && account_id.trim() != "main" {
        format!("agy@{}", account_id.trim())
    } else {
        provider.to_string()
    }
}

/// Gọi khi lượt đã biết conversation của nó (`TurnCtx::register`). Nếu lượt là lượt bàn giao đang chờ
/// thì trả conversation đích về cho người gửi.
pub fn on_conversation_known(client_id: Option<&str>, conversation_id: &str) {
    let Some(id) = client_id.filter(|s| s.starts_with(CLIENT_PREFIX)) else {
        return;
    };
    let waiter = waiters().lock().ok().and_then(|mut map| map.remove(id));
    if let Some(tx) = waiter {
        let _ = tx.send(conversation_id.to_string());
    }
}

fn error(
    conversation_id: &str,
    project_path: &str,
    message: impl Into<String>,
) -> ChatSendResponse {
    ChatSendResponse {
        ok: false,
        conversation_id: conversation_id.to_string(),
        project_path: project_path.to_string(),
        error: message.into(),
        source: String::new(),
        delivery: String::new(),
    }
}

/// Bước cuối của conversation (-1 nếu rỗng)
fn last_step_index(steps: &[AgentStep]) -> i64 {
    steps.last().map(|s| s.step_index as i64).unwrap_or(-1)
}

/// Gửi một lượt của người dùng qua đúng đường: conversation thuộc chuỗi (thread) thì đi qua `handoff`
/// để tới thành viên đang hoạt động; còn lại gửi thường. Mọi nơi nhận lượt từ người dùng dùng hàm này.
pub async fn send_routed(state: AppState, req: ChatSendRequest) -> ChatSendResponse {
    send_routed_attempt(state, req, 0).await
}

/// Tiền tố tin trả lời câu hỏi của AI (`AskUserQuestion`, `ask_question`)
const ANSWER_PREFIX: &str = "Trả lời câu hỏi:";

/// Từ chối tin người dùng khi kế hoạch PM của chuỗi đang chạy (xem `delegation::lock`). `None` nghĩa là
/// được gửi. Miễn: lượt đánh thức PM, lượt tự gửi lại, và tin trả lời câu hỏi đang chờ của chính chuỗi.
async fn pm_lock_rejection(
    state: &AppState,
    req: &ChatSendRequest,
    attempt: u32,
) -> Option<ChatSendResponse> {
    let cid = req.conversation_id.trim().to_string();
    if cid.is_empty()
        || crate::delegation::lock::is_exempt(req.client_message_id.as_deref(), attempt)
    {
        return None;
    }
    let lookup = cid.clone();
    let (lock, chain) = tokio::task::spawn_blocking(move || {
        let lock = crate::delegation::lock::pm_lock_for(&lookup)?;
        let root = thread::root_of(&lookup);
        let mut chain: Vec<String> = store::thread_members(&root)
            .into_iter()
            .map(|m| m.conversation_id)
            .collect();
        chain.push(root);
        chain.push(lookup);
        Some((lock, chain))
    })
    .await
    .ok()
    .flatten()?;
    if req.prompt.trim_start().starts_with(ANSWER_PREFIX) && has_pending_question(state, &chain) {
        return None;
    }
    Some(error(
        &cid,
        req.project_path.trim(),
        crate::delegation::lock::lock_error(&lock),
    ))
}

/// Có conversation nào của chuỗi đang chờ đáp án câu hỏi của AI (Claude: cờ trên stream; agy: sổ câu hỏi)
fn has_pending_question(state: &AppState, chain: &[String]) -> bool {
    let awaiting = state
        .active_streams
        .lock()
        .map(|streams| {
            chain
                .iter()
                .any(|id| streams.get(id).is_some_and(|s| s.awaiting_answer))
        })
        .unwrap_or(false);
    awaiting
        || chain
            .iter()
            .any(|id| chat::agy_cascade::pending_question_specs(id).is_some())
}

/// `send_routed` cho lần thử lại (`attempt` > 0 khi bị giới hạn tốc độ)
pub async fn send_routed_attempt(
    state: AppState,
    mut req: ChatSendRequest,
    attempt: u32,
) -> ChatSendResponse {
    // Model của điều phối có dạng `agy:<model>@<tài khoản>`: tách tài khoản trước khi quyết định bàn giao
    chat::provider::normalize_account_model(&mut req);
    if let Some(res) = pm_lock_rejection(&state, &req, attempt).await {
        return res;
    }
    let cid = req.conversation_id.trim().to_string();
    let model = req.model.trim().to_string();
    // Tài khoản agy mà người dùng chọn cho lượt này (`main` = tài khoản chính); rỗng là không chỉ định
    let requested_account = req
        .agy_account_id
        .as_deref()
        .map(str::trim)
        .filter(|a| !a.is_empty())
        .map(|a| {
            if a == "main" {
                String::new()
            } else {
                a.to_string()
            }
        });
    // Đi qua bàn giao khi conversation thuộc chuỗi, hoặc khi nó chạy provider khác model được chọn
    // (ví dụ conversation Claude nhận model agy: agy không mở được session Claude, báo "Session not found"),
    // hoặc khi cùng là agy nhưng khác tài khoản (dữ liệu hội thoại nằm riêng theo tài khoản).
    let needs_handoff = !cid.is_empty()
        && tokio::task::spawn_blocking(move || {
            if store::thread_member(&cid).is_some() {
                return true;
            }
            if model.is_empty() || model.starts_with("peer:") {
                return false;
            }
            let Some(session) = scanner::get_single_session_with_streams(&cid, &HashMap::new())
            else {
                return false;
            };
            let target_provider = source_of_model(&model);
            if provider_of(&session.source) != target_provider {
                return true;
            }
            match (&requested_account, target_provider) {
                (Some(want), "agy") => {
                    *want != store::get_conversation_agy_account(&cid).unwrap_or_default()
                }
                _ => false,
            }
        })
        .await
        .unwrap_or(false);
    if !needs_handoff {
        return chat::start_chat_turn_attempt(state, req, attempt).await;
    }
    handoff(
        state,
        HandoffRequest {
            conversation_id: req.conversation_id,
            prompt: req.prompt,
            project_path: req.project_path,
            model: req.model,
            agent_name: req.agent_name,
            images: req.images,
            // Lượt tự gửi lại (attempt > 0) không đăng ký lại mã tin nhắn của lượt gốc
            client_message_id: req.client_message_id.filter(|_| attempt == 0),
            pm_mode: req.pm_mode,
            agy_account_id: req.agy_account_id,
        },
    )
    .await
}

/// Gửi lượt sang model của provider khác (hoặc vào thành viên đang hoạt động của chuỗi).
/// Trả về conversation hiển thị của chuỗi (root) để giao diện không đổi conversation.
pub async fn handoff(state: AppState, req: HandoffRequest) -> ChatSendResponse {
    let Some(client_id) = req
        .client_message_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
    else {
        return handoff_inner(state, req).await;
    };
    // Khử trùng theo mã gốc của app (một lần cho cả chuỗi bàn giao); lượt con bên trong dùng mã `handoff:<mã>`
    let ui_cid = req.conversation_id.trim().to_string();
    let project = req.project_path.trim().to_string();
    let (fingerprint, digest) = chat::send_fingerprint_async(
        &req.conversation_id,
        &req.prompt,
        &req.model,
        &req.agent_name,
        false,
        &req.images,
    )
    .await;
    if let Err(res) = chat::claim_send(&client_id, &ui_cid, &project, fingerprint, digest).await {
        return res;
    }
    // Chạy trong task riêng để người gọi bỏ chờ thì lượt vẫn chốt kết quả vào mã tin nhắn
    let id = client_id.clone();
    let task = tokio::spawn(async move {
        let res = handoff_inner(state, req).await;
        chat::settle_send(&id, res)
    });
    match task.await {
        Ok(res) => res,
        Err(e) => {
            eprintln!("[HANDOFF] lượt {client_id} bị lỗi nội bộ: {e}");
            store::client_message_unknown(&client_id, "lỗi nội bộ khi bàn giao");
            error(&ui_cid, &project, chat::ERR_OUTCOME_UNKNOWN)
        }
    }
}

async fn handoff_inner(state: AppState, req: HandoffRequest) -> ChatSendResponse {
    let ui_cid = req.conversation_id.trim().to_string();
    let model = req.model.trim().to_string();
    if ui_cid.is_empty() {
        return error("", "", "Chọn conversation trước khi đổi model");
    }
    if model.is_empty() || model.starts_with("peer:") {
        return error(&ui_cid, "", "Model không hợp lệ để bàn giao");
    }
    let prompt = req.prompt.trim().to_string();
    if prompt.is_empty() && req.images.is_empty() {
        return error(&ui_cid, "", "Nội dung tin nhắn trống");
    }
    let model_provider = source_of_model(&model);

    // Chuỗi của conversation người dùng đang mở: root hiển thị và danh sách thành viên
    let lookup_ui = ui_cid.clone();
    let (root, members) = match tokio::task::spawn_blocking(move || {
        let root = thread::root_of(&lookup_ui);
        let members = store::thread_members(&root);
        (root, members)
    })
    .await
    {
        Ok(pair) => pair,
        Err(e) => return error(&ui_cid, "", format!("Lỗi đọc chuỗi: {e}")),
    };
    let in_thread = !members.is_empty();
    let root_provider = members
        .iter()
        .find(|m| m.conversation_id == root)
        .map(|m| m.provider.clone())
        .unwrap_or_default();
    // Thành viên đang hoạt động là nguồn của lượt (với conversation thường, chính nó)
    let src = members
        .iter()
        .find(|m| m.is_active)
        .map(|m| m.conversation_id.clone())
        .unwrap_or_else(|| ui_cid.clone());

    // Đọc nguồn (và tài khoản agy đã gắn) ngoài luồng async
    let lookup_src = src.clone();
    let (src_sess, src_account) = match tokio::task::spawn_blocking(move || {
        (
            scanner::get_single_session_with_streams(&lookup_src, &HashMap::new()),
            store::get_conversation_agy_account(&lookup_src).unwrap_or_default(),
        )
    })
    .await
    {
        Ok(pair) => pair,
        Err(e) => return error(&ui_cid, "", format!("Lỗi đọc conversation: {e}")),
    };
    let Some(src_sess) = src_sess else {
        return error(&ui_cid, "", "Không tìm thấy conversation nguồn");
    };
    let src_provider = provider_of(&src_sess.source);
    let src_key = provider_key(src_provider, &src_account);

    // Tài khoản đích chỉ có nghĩa với agy. Không chỉ định thì giữ tài khoản của nguồn nếu nguồn cũng là agy
    // (tránh vô tình chuyển về tài khoản chính); `main` là chọn tài khoản chính một cách tường minh.
    let requested_account = req
        .agy_account_id
        .as_deref()
        .map(str::trim)
        .filter(|a| !a.is_empty())
        .map(|a| {
            if a == "main" {
                String::new()
            } else {
                a.to_string()
            }
        });
    let target_account = if model_provider != "agy" {
        String::new()
    } else {
        requested_account.unwrap_or_else(|| {
            if src_provider == "agy" {
                src_account.clone()
            } else {
                String::new()
            }
        })
    };
    let model_key = provider_key(model_provider, &target_account);
    let lookup_src = src.clone();
    let lookup_target = model_key.clone();
    let link =
        tokio::task::spawn_blocking(move || store::get_local_handoff(&lookup_src, &lookup_target))
            .await
            .unwrap_or(None);
    let shown_provider = if root_provider.is_empty() {
        src_provider.to_string()
    } else {
        root_provider.clone()
    };

    // Thành viên đang hoạt động đã cùng provider với model: gửi thẳng, không bàn giao
    if in_thread && src_key == model_key {
        let project_path = if req.project_path.trim().is_empty() {
            src_sess.project_path.clone()
        } else {
            req.project_path.trim().to_string()
        };
        let res = chat::start_chat_turn(
            state.clone(),
            ChatSendRequest {
                prompt,
                project_path: project_path.clone(),
                conversation_id: src.clone(),
                agent_name: req.agent_name.trim().to_string(),
                model,
                images: req.images.clone(),
                remote_project: None,
                // Mã gốc đã được khử trùng ở `handoff`; lượt con dùng mã riêng để không đăng ký lại cùng mã
                client_message_id: req
                    .client_message_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(|id| format!("{CLIENT_PREFIX}{id}")),
                pm_mode: req.pm_mode,
                agy_account_id: None,
            },
        )
        .await;
        if !res.ok {
            return error(&root, &project_path, res.error);
        }
        state.broadcast_session_update(&root);
        return ChatSendResponse {
            ok: true,
            conversation_id: root,
            project_path,
            error: String::new(),
            source: shown_provider,
            delivery: res.delivery,
        };
    }
    if src_key == model_key {
        return error(
            &ui_cid,
            &src_sess.project_path,
            "Model cùng provider với conversation: gửi trực tiếp, không cần bàn giao",
        );
    }

    let project_path = if req.project_path.trim().is_empty() {
        src_sess.project_path.clone()
    } else {
        req.project_path.trim().to_string()
    };
    if project_path.is_empty() {
        return error(&ui_cid, "", "Conversation chưa có thư mục project");
    }

    let src_last = last_step_index(&src_sess.steps);
    let (target_known, final_prompt) = match link.as_ref() {
        Some(row) => {
            let delta: Vec<AgentStep> = src_sess
                .steps
                .iter()
                .filter(|s| s.step_index as i64 > row.src_synced_step)
                .cloned()
                .collect();
            (
                row.target_conversation_id.clone(),
                build_delta_prompt(&delta, SAME_MACHINE, None, &prompt),
            )
        }
        None => {
            let share = tokio::task::spawn_blocking({
                let cid = src.clone();
                move || scanner::get_session_share_page(&cid, 0, 0, 50)
            })
            .await
            .ok()
            .flatten();
            let pages = share.map(|p| p.total_pages).unwrap_or(0);
            let share_url = best_share_url(&src, "");
            (
                String::new(),
                build_handoff_prompt(
                    &src_sess,
                    Some(&share_url),
                    pages,
                    SAME_MACHINE,
                    None,
                    &prompt,
                ),
            )
        }
    };

    // Mã tin nhắn: dùng mã của app nếu có (khử trùng khi gửi lại), không thì tự tạo.
    // Mã này cũng là khóa của chờ conversation đích.
    let client_id = format!(
        "{CLIENT_PREFIX}{}",
        req.client_message_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| format!(
                "{}-{}",
                src,
                Utc::now().timestamp_nanos_opt().unwrap_or_default()
            ))
    );
    let waiter = if target_known.is_empty() {
        let (tx, rx) = oneshot::channel();
        if let Ok(mut map) = waiters().lock() {
            map.insert(client_id.clone(), tx);
        }
        Some(rx)
    } else {
        None
    };

    let chat_req = ChatSendRequest {
        prompt: final_prompt,
        project_path: project_path.clone(),
        conversation_id: target_known.clone(),
        agent_name: req.agent_name.trim().to_string(),
        model: model.clone(),
        images: req.images.clone(),
        remote_project: None,
        client_message_id: Some(client_id.clone()),
        pm_mode: req.pm_mode,
        // Conversation đích mới của agy sandbox được gắn tài khoản lúc tạo (đã có thì dùng tài khoản đã gắn)
        agy_account_id: (!target_account.is_empty()).then(|| target_account.clone()),
    };
    let res = chat::start_chat_turn(state.clone(), chat_req).await;
    if !res.ok {
        if let Ok(mut map) = waiters().lock() {
            map.remove(&client_id);
        }
        return error(&ui_cid, &project_path, res.error);
    }

    let target = if !res.conversation_id.is_empty() {
        res.conversation_id.clone()
    } else if let Some(rx) = waiter {
        match tokio::time::timeout(TARGET_WAIT, rx).await {
            Ok(Ok(cid)) => cid,
            _ => {
                if let Ok(mut map) = waiters().lock() {
                    map.remove(&client_id);
                }
                String::new()
            }
        }
    } else {
        target_known
    };
    if target.is_empty() {
        // Lượt đã chạy: không được gửi lại với mã này, nên đánh dấu chưa rõ thay vì thất bại
        return error(
            &ui_cid,
            &project_path,
            chat::ambiguous_error(
                "Lượt bàn giao đã chạy nhưng chưa nhận được conversation mới. Kiểm tra lại sau ít giây, đừng gửi lại.",
            ),
        );
    }

    // Liên kết bàn giao: nguồn → đích (mốc = bước cuối của nguồn đã gửi); khi tạo mới thêm chiều ngược lại.
    let now = Utc::now().to_rfc3339();
    let created_at = link
        .as_ref()
        .map(|r| r.created_at.clone())
        .unwrap_or_else(|| now.clone());
    store::upsert_local_handoff(&LocalHandoffRow {
        src_conversation_id: src.clone(),
        target_provider: model_key.clone(),
        target_conversation_id: target.clone(),
        src_synced_step: src_last,
        created_at: created_at.clone(),
        updated_at: now.clone(),
    });
    if link.is_none() {
        store::upsert_local_handoff(&LocalHandoffRow {
            src_conversation_id: target.clone(),
            target_provider: src_key.clone(),
            target_conversation_id: src.clone(),
            src_synced_step: -1,
            created_at: now.clone(),
            updated_at: now.clone(),
        });
    }

    // Chuỗi: conversation người dùng mở là root; đích trở thành thành viên đang hoạt động
    let thread_root = if in_thread {
        root.clone()
    } else {
        ui_cid.clone()
    };
    if !in_thread {
        store::thread_upsert_member(&ThreadMemberRow {
            conversation_id: ui_cid.clone(),
            thread_id: ui_cid.clone(),
            provider: src_provider.to_string(),
            is_active: false,
            created_at: src_sess.created_at.clone(),
        });
    }
    store::thread_upsert_member(&ThreadMemberRow {
        conversation_id: target.clone(),
        thread_id: thread_root.clone(),
        provider: model_provider.to_string(),
        is_active: false,
        created_at: now,
    });
    store::thread_set_active(&thread_root, &target);

    state.broadcast_session_update(&thread_root);
    state.broadcast_session_update(&target);
    state.broadcast_session_update(&src);
    ChatSendResponse {
        ok: true,
        conversation_id: thread_root,
        project_path,
        error: String::new(),
        source: if in_thread {
            shown_provider
        } else {
            src_provider.to_string()
        },
        delivery: String::new(),
    }
}

/// Provider đích của một model: `codex-cli` cho `codex:`, còn lại theo quy tắc chung của bridge
/// (bridge chỉ biết Claude và agy nên không được dùng trực tiếp cho model Codex).
fn source_of_model(model: &str) -> &'static str {
    let raw = model.trim().strip_prefix("peer:").unwrap_or(model.trim());
    if raw.starts_with(chat::CODEX_PREFIX) {
        chat::CODEX_SOURCE
    } else {
        crate::bridge::continuation::source_of_model(model)
    }
}

/// Provider (`claude-cli`, `codex` hoặc `agy`) của một conversation theo trường `source` của session
fn provider_of(source: &str) -> &str {
    match source {
        "claude-cli" => "claude-cli",
        s if s == chat::CODEX_SOURCE => chat::CODEX_SOURCE,
        _ => "agy",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn provider_key_separates_agy_accounts() {
        assert_eq!(provider_key("agy", ""), "agy");
        assert_eq!(provider_key("agy", "main"), "agy");
        assert_eq!(provider_key("agy", " sb-1 "), "agy@sb-1");
        assert_eq!(provider_key("claude", "sb-1"), "claude");
        assert_ne!(provider_key("agy", ""), provider_key("agy", "sb-1"));
    }

    fn lock_plan(root: &str, status: &str) -> crate::models::PmPlanDto {
        let now = Utc::now().to_rfc3339();
        serde_json::from_value(serde_json::json!({
            "planId": format!("hl-plan-{root}"), "rootConversationId": root,
            "parentConversationId": root, "projectPath": "", "goal": "g", "status": status,
            "tasks": [
                {"id": "a", "title": "a", "role": "backend", "prompt": "p", "status": "completed"},
                {"id": "b", "title": "b", "role": "backend", "prompt": "p", "status": "running"}
            ],
            "createdAt": now, "updatedAt": now
        }))
        .unwrap()
    }

    fn lock_req(cid: &str, prompt: &str, client_id: Option<&str>) -> ChatSendRequest {
        ChatSendRequest {
            prompt: prompt.to_string(),
            conversation_id: cid.to_string(),
            project_path: String::new(),
            agent_name: String::new(),
            model: String::new(),
            images: Vec::new(),
            remote_project: None,
            client_message_id: client_id.map(str::to_string),
            pm_mode: false,
            agy_account_id: None,
        }
    }

    #[tokio::test]
    async fn pm_lock_rejects_user_messages_but_not_pm_events() {
        let root = format!("hl-root-{}", uuid::Uuid::new_v4());
        let (_, io) = socketioxide::SocketIo::new_layer();
        let state = AppState::new(io);
        let plan = lock_plan(&root, "executing");
        assert!(store::upsert_pm_plan(&plan, None, &[]));

        let res = pm_lock_rejection(&state, &lock_req(&root, "xin chào", Some("web-1")), 0)
            .await
            .expect("tin người dùng phải bị khóa");
        assert!(!res.ok);
        assert_eq!(res.conversation_id, root);
        assert!(res.error.contains("Hoàn thành 1/2"), "{}", res.error);
        assert!(crate::delegation::lock::is_lock_error(&res.error));

        // Không có mã tin nhắn cũng bị khóa; lượt hệ thống PM và lượt gửi lại thì không
        assert!(pm_lock_rejection(&state, &lock_req(&root, "x", None), 0)
            .await
            .is_some());
        let event = lock_req(&root, "<muop-pm-event/>", Some("pm-event:cha:3"));
        assert!(pm_lock_rejection(&state, &event, 0).await.is_none());
        let event = lock_req(&root, "x", Some("handoff:pm-coordinator:cha:1"));
        assert!(pm_lock_rejection(&state, &event, 0).await.is_none());
        assert!(
            pm_lock_rejection(&state, &lock_req(&root, "x", Some("web-1")), 1)
                .await
                .is_none()
        );
        // Trả lời câu hỏi khi không có câu hỏi chờ vẫn bị khóa
        let answer = lock_req(&root, "Trả lời câu hỏi:\n- Màu?: Đỏ", Some("web-2"));
        assert!(pm_lock_rejection(&state, &answer, 0).await.is_some());
        // Chat mới (chưa có id) không bị khóa
        assert!(
            pm_lock_rejection(&state, &lock_req("", "x", Some("web-3")), 0)
                .await
                .is_none()
        );

        // Có câu hỏi đang chờ của chính conversation thì tin trả lời được qua
        state.active_streams.lock().unwrap().insert(
            root.clone(),
            crate::models::ChatTurnStreamState {
                conversation_id: root.clone(),
                awaiting_answer: true,
                ..Default::default()
            },
        );
        assert!(pm_lock_rejection(&state, &answer, 0).await.is_none());
        assert!(
            pm_lock_rejection(&state, &lock_req(&root, "chen ngang", Some("web-4")), 0)
                .await
                .is_some()
        );

        // Kế hoạch chờ duyệt hoặc đã xong thì không khóa
        for status in ["pending_approval", "completed", "cancelled"] {
            let mut p = plan.clone();
            p.status = status.to_string();
            assert!(store::upsert_pm_plan(&p, None, &[]));
            assert!(
                pm_lock_rejection(&state, &lock_req(&root, "x", Some("web-5")), 0)
                    .await
                    .is_none(),
                "{status} không được khóa"
            );
        }
        store::delete_pm_data_for_root(&root, &[]);
    }

    #[test]
    fn provider_of_maps_session_source() {
        assert_eq!(provider_of("claude-cli"), "claude-cli");
        assert_eq!(provider_of("agy"), "agy");
        assert_eq!(provider_of(""), "agy");
    }

    #[test]
    fn conversation_known_without_waiter_is_noop() {
        // Không có lượt bàn giao đang chờ: không panic, không để lại trạng thái
        on_conversation_known(Some("handoff:nobody"), "cid-1");
        on_conversation_known(Some("zalo:g:m"), "cid-2");
        on_conversation_known(None, "cid-3");
        assert!(waiters().lock().unwrap().is_empty());
    }

    #[tokio::test]
    async fn waiter_receives_conversation_id() {
        let (tx, rx) = oneshot::channel();
        waiters()
            .lock()
            .unwrap()
            .insert("handoff:test-wait".to_string(), tx);
        on_conversation_known(Some("handoff:test-wait"), "cid-new");
        assert_eq!(rx.await.unwrap(), "cid-new");
    }
}
