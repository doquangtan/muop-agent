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

use crate::chat::handoff_prompt::{build_delta_prompt, build_handoff_prompt, share_url};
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
    /// Tài khoản sandbox của conversation ĐÍCH (`sb-...`, hoặc `"main"` = tài khoản chính) cho mọi provider
    /// (`claude-cli`, `codex`, `agy`). Chấp nhận alias `cliAccountId`.
    #[serde(default, alias = "cliAccountId")]
    pub account_id: Option<String>,
}

/// Khóa provider dùng để so sánh nguồn/đích và lưu liên kết bàn giao: tài khoản sandbox của cả ba provider
/// là một "provider" riêng (`agy@<id>`, `claude-cli@<id>`, `codex@<id>`), tài khoản chính giữ nguyên tên.
fn provider_key(provider: &str, account_id: &str) -> String {
    let acc = account_id.trim();
    let supports_account =
        matches!(provider, "agy" | "claude-cli") || provider == chat::CODEX_SOURCE;
    if supports_account && !acc.is_empty() && !acc.eq_ignore_ascii_case("main") {
        format!("{provider}@{acc}")
    } else {
        provider.to_string()
    }
}

/// Đọc tài khoản sandbox đã gắn với conversation cho đúng `provider` (rỗng = Main).
fn stored_account_of(cid: &str, provider: &str) -> String {
    match provider {
        "agy" => store::get_conversation_agy_account(cid).unwrap_or_default(),
        "claude-cli" => store::get_conversation_cli_account(cid)
            .filter(|r| r.provider == crate::cli_sandbox::CliKind::Claude.provider_key())
            .map(|r| r.account_id)
            .unwrap_or_default(),
        p if p == chat::CODEX_SOURCE => store::get_conversation_cli_account(cid)
            .filter(|r| r.provider == crate::cli_sandbox::CliKind::Codex.provider_key())
            .map(|r| r.account_id)
            .unwrap_or_default(),
        _ => String::new(),
    }
}

/// Chuẩn hóa tài khoản client yêu cầu: `None`/rỗng -> `None` (không chỉ định), `"main"` -> `Some("")`
/// (chọn tài khoản chính tường minh), khác -> `Some(id)`.
fn normalize_requested_account(raw: Option<&str>) -> Option<String> {
    raw.map(str::trim).filter(|a| !a.is_empty()).map(|a| {
        if a.eq_ignore_ascii_case("main") {
            String::new()
        } else {
            a.to_string()
        }
    })
}

/// Chọn tài khoản đích cho lượt bàn giao theo đúng provider đích (hàm thuần để kiểm thử):
/// - `agy`: ưu tiên `agyAccountId`, rồi `accountId`, rồi hậu tố `@id` trong model.
/// - `claude-cli` / `codex`: ưu tiên `accountId` (hoặc `cliAccountId`), rồi hậu tố `@id`; không lấy nhầm `agyAccountId`.
/// - Không chỉ định: cùng provider với nguồn thì giữ `src_account` (tránh vô tình rơi về Main); khác provider thì Main (`""`).
fn resolve_handoff_target_account(
    model_provider: &str,
    src_provider: &str,
    src_account: &str,
    model_suffix: Option<&str>,
    account_id: Option<&str>,
    agy_account_id: Option<&str>,
) -> String {
    let explicit = if model_provider == "agy" {
        normalize_requested_account(agy_account_id)
            .or_else(|| normalize_requested_account(account_id))
            .or_else(|| normalize_requested_account(model_suffix))
    } else if model_provider == "claude-cli" || model_provider == chat::CODEX_SOURCE {
        normalize_requested_account(account_id)
            .or_else(|| normalize_requested_account(model_suffix))
    } else {
        None
    };
    explicit.unwrap_or_else(|| {
        if src_provider == model_provider {
            src_account.to_string()
        } else {
            String::new()
        }
    })
}

/// Quyết định một lượt gửi vào conversation đã có cần đi qua bàn giao không (hàm thuần để kiểm thử):
/// - Thuộc chuỗi (`in_thread`): luôn qua bàn giao để định tuyến tới thành viên đang hoạt động.
/// - Khác provider hoặc khác tài khoản cùng provider (Main↔sandbox, sandbox↔sandbox): đi qua bàn giao.
fn needs_handoff_decision(
    in_thread: bool,
    src_provider: &str,
    src_account: &str,
    target_provider: &str,
    requested_account: Option<&str>,
) -> bool {
    if in_thread {
        return true;
    }
    if src_provider != target_provider {
        return true;
    }
    let Some(want) = requested_account else {
        return false;
    };
    provider_key(src_provider, src_account) != provider_key(target_provider, want)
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
    // Model của điều phối có dạng `<provider>:<model>@<tài khoản>`: tách tài khoản trước khi quyết định bàn giao
    chat::provider::normalize_account_model(&mut req);
    if let Some(res) = pm_lock_rejection(&state, &req, attempt).await {
        return res;
    }
    let cid = req.conversation_id.trim().to_string();
    let model = req.model.trim().to_string();
    // Tài khoản mà người dùng chọn cho lượt này (`main` = tài khoản chính); rỗng là không chỉ định
    let requested_account = normalize_requested_account(req.agy_account_id.as_deref());
    // Đi qua bàn giao khi conversation thuộc chuỗi, hoặc khi nó chạy provider khác model được chọn
    // (ví dụ conversation Claude nhận model agy: agy không mở được session Claude, báo "Session not found"),
    // hoặc khi cùng provider nhưng khác tài khoản (Main↔sandbox, sandbox↔sandbox: dữ liệu hội thoại nằm riêng).
    let needs_handoff = !cid.is_empty()
        && tokio::task::spawn_blocking(move || {
            if store::thread_member(&cid).is_some() {
                return true;
            }
            if model.is_empty() {
                return false;
            }
            let Some(session) = scanner::get_single_session_with_streams(&cid, &HashMap::new())
            else {
                return false;
            };
            let src_provider = provider_of(&session.source);
            let target_provider = source_of_model(&model);
            let src_account = stored_account_of(&cid, src_provider);
            needs_handoff_decision(
                false,
                src_provider,
                &src_account,
                target_provider,
                requested_account.as_deref(),
            )
        })
        .await
        .unwrap_or(false);
    if !needs_handoff {
        return chat::start_chat_turn_attempt(state, req, attempt).await;
    }
    let target_provider = source_of_model(&req.model);
    let (agy_account_id, account_id) = if target_provider == "agy" {
        (req.agy_account_id, None)
    } else {
        (None, req.agy_account_id)
    };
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
            agy_account_id,
            account_id,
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
    let (clean_model, model_suffix) = chat::provider::split_account(&req.model);
    let model = clean_model.trim().to_string();
    let model_suffix = model_suffix.map(str::to_string);
    if ui_cid.is_empty() {
        return error("", "", "Chọn conversation trước khi đổi model");
    }
    if model.is_empty() {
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

    // Đọc nguồn và tài khoản đã gắn (agy / claude-cli / codex) ngoài luồng async
    let lookup_src = src.clone();
    let (src_sess, src_account) = match tokio::task::spawn_blocking(move || {
        let sess = scanner::get_single_session_with_streams(&lookup_src, &HashMap::new());
        let acc = sess
            .as_ref()
            .map(|s| stored_account_of(&lookup_src, provider_of(&s.source)))
            .unwrap_or_default();
        (sess, acc)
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

    // Tài khoản đích theo đúng provider (`accountId` / `agyAccountId` / hậu tố `@id`).
    // Không chỉ định: cùng provider với nguồn thì giữ tài khoản nguồn (tránh vô tình rơi về Main);
    // `main` chọn tài khoản chính một cách tường minh.
    let target_account = resolve_handoff_target_account(
        model_provider,
        src_provider,
        &src_account,
        model_suffix.as_deref(),
        req.account_id.as_deref(),
        req.agy_account_id.as_deref(),
    );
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
                build_delta_prompt(&delta, &prompt, Some(&share_url(&src))),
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
            (
                String::new(),
                build_handoff_prompt(&src_sess, Some(&share_url(&src)), pages, &prompt),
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

/// Provider đích của một model: `codex` cho `codex:`, `claude-cli` cho model Claude, còn lại là `agy`
fn source_of_model(model: &str) -> &'static str {
    let raw = model.trim();
    if raw.starts_with(chat::CODEX_PREFIX) {
        chat::CODEX_SOURCE
    } else if raw.starts_with("claude-cli:") || raw == "sonnet" || raw == "opus" || raw == "haiku" {
        "claude-cli"
    } else {
        "agy"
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

    #[test]
    fn provider_key_separates_claude_and_codex_accounts() {
        assert_eq!(provider_key("claude-cli", ""), "claude-cli");
        assert_eq!(provider_key("claude-cli", "main"), "claude-cli");
        assert_eq!(provider_key("claude-cli", " sb-1 "), "claude-cli@sb-1");
        assert_ne!(
            provider_key("claude-cli", ""),
            provider_key("claude-cli", "sb-1")
        );
        assert_ne!(
            provider_key("claude-cli", "sb-1"),
            provider_key("claude-cli", "sb-2")
        );

        assert_eq!(provider_key("codex", ""), "codex");
        assert_eq!(provider_key("codex", "MAIN"), "codex");
        assert_eq!(provider_key("codex", "sb-a"), "codex@sb-a");
        assert_ne!(provider_key("codex", ""), provider_key("codex", "sb-a"));
        assert_ne!(provider_key("codex", "sb-a"), provider_key("codex", "sb-b"));
    }

    #[test]
    fn handoff_request_accepts_account_id_cli_account_id_and_agy_account_id() {
        let req: HandoffRequest = serde_json::from_str(
            r#"{"conversationId":"c1","prompt":"hi","model":"claude-cli:sonnet","accountId":"sb-1"}"#,
        )
        .unwrap();
        assert_eq!(req.account_id.as_deref(), Some("sb-1"));
        assert!(req.agy_account_id.is_none());

        let req_alias: HandoffRequest = serde_json::from_str(
            r#"{"conversationId":"c1","prompt":"hi","model":"codex:gpt-6-sol","cliAccountId":"sb-2"}"#,
        )
        .unwrap();
        assert_eq!(req_alias.account_id.as_deref(), Some("sb-2"));

        let req_agy: HandoffRequest = serde_json::from_str(
            r#"{"conversationId":"c1","prompt":"hi","model":"agy:gemini","agyAccountId":"sb-3"}"#,
        )
        .unwrap();
        assert_eq!(req_agy.agy_account_id.as_deref(), Some("sb-3"));
        assert!(req_agy.account_id.is_none());
    }

    #[test]
    fn resolve_handoff_target_account_and_needs_handoff_cover_main_and_sandbox_switches() {
        // Claude: Main -> sandbox, sandbox -> Main, sandbox A -> sandbox B
        assert_eq!(
            resolve_handoff_target_account(
                "claude-cli",
                "claude-cli",
                "",
                None,
                Some("sb-1"),
                None
            ),
            "sb-1"
        );
        assert_eq!(
            resolve_handoff_target_account(
                "claude-cli",
                "claude-cli",
                "sb-1",
                None,
                Some("main"),
                None
            ),
            ""
        );
        assert_eq!(
            resolve_handoff_target_account(
                "claude-cli",
                "claude-cli",
                "sb-1",
                None,
                Some("sb-2"),
                None
            ),
            "sb-2"
        );
        // Không chỉ định tài khoản khi cùng provider -> giữ tài khoản nguồn (không rơi về Main)
        assert_eq!(
            resolve_handoff_target_account("claude-cli", "claude-cli", "sb-1", None, None, None),
            "sb-1"
        );
        // Hậu tố @id trên model được dùng khi không truyền accountId
        assert_eq!(
            resolve_handoff_target_account("codex", "codex", "", Some("sb-x"), None, None),
            "sb-x"
        );
        // agyAccountId KHÔNG rò sang Claude/Codex
        assert_eq!(
            resolve_handoff_target_account(
                "claude-cli",
                "agy",
                "sb-agy",
                None,
                None,
                Some("sb-agy")
            ),
            ""
        );
        assert_eq!(
            resolve_handoff_target_account("codex", "agy", "sb-agy", None, None, Some("sb-agy")),
            ""
        );
        // agy nhận cả agyAccountId lẫn accountId
        assert_eq!(
            resolve_handoff_target_account("agy", "claude-cli", "sb-c", None, Some("sb-agy"), None),
            "sb-agy"
        );
        assert_eq!(
            resolve_handoff_target_account("agy", "agy", "sb-1", None, Some("sb-2"), Some("sb-3")),
            "sb-3"
        );

        // Quyết định needs_handoff cho cùng provider khác tài khoản (Claude, Codex, Agy)
        for prov in ["claude-cli", "codex", "agy"] {
            assert!(needs_handoff_decision(false, prov, "", prov, Some("sb-1")));
            assert!(needs_handoff_decision(false, prov, "sb-1", prov, Some("")));
            assert!(needs_handoff_decision(
                false,
                prov,
                "sb-1",
                prov,
                Some("main")
            ));
            assert!(needs_handoff_decision(
                false,
                prov,
                "sb-1",
                prov,
                Some("sb-2")
            ));
            assert!(!needs_handoff_decision(
                false,
                prov,
                "sb-1",
                prov,
                Some("sb-1")
            ));
            assert!(!needs_handoff_decision(false, prov, "sb-1", prov, None));
            assert!(!needs_handoff_decision(false, prov, "", prov, Some("")));
        }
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
