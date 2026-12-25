//! Tiếp tục thực thi conversation cục bộ bằng model trên máy phụ (qua bridge),
//! và gộp ngữ cảnh/bước thực thi hai chiều để cuộc hội thoại liền mạch trong cùng một phiên.

use crate::chat::attachments::{
    file_names_of, split_agy_attachments, split_file_block, strip_agy_workdir_note,
    strip_bridge_context, BRIDGE_CONTEXT_END, BRIDGE_CONTEXT_START,
};
use crate::infra::store::{self, BridgeContinuationRow};
use crate::models::{
    AgentStep, ChatImage, ChatTurnStreamState, ConversationSession, FileTouchRecord,
};
use crate::scanner;
use chrono::{DateTime, Utc};
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::sync::{Mutex, OnceLock};

use super::verify::{detect_verify_steps, origin_base_url, verify_section, OriginVerify};

/// Ngưỡng ký tự tối đa của ngữ cảnh tóm tắt chèn trực tiếp vào prompt khi bàn giao sang máy khác
const MAX_INLINE_CONTEXT_CHARS: usize = 20_000;
/// Số lượt gần nhất ưu tiên giữ lại khi lịch sử quá dài
const MAX_TURN_TEXT_CHARS: usize = 2_400;

static PEER_STREAMS: OnceLock<Mutex<HashMap<String, ChatTurnStreamState>>> = OnceLock::new();

fn peer_streams() -> &'static Mutex<HashMap<String, ChatTurnStreamState>> {
    PEER_STREAMS.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Ghi nhận lượt đang chạy trên máy phụ gắn với `local_cid` ngay khi gửi lệnh
pub fn set_peer_stream_starting(
    local_cid: &str,
    project_path: &str,
    prompt: &str,
    remote_model: &str,
) {
    let raw_provider = if remote_model.starts_with("claude-cli:")
        || matches!(remote_model, "sonnet" | "opus" | "haiku")
    {
        "claude-cli"
    } else {
        "agy"
    };
    let peer_model = if remote_model.is_empty() {
        String::new()
    } else if remote_model.starts_with("peer:") {
        remote_model.to_string()
    } else {
        format!("peer:{remote_model}")
    };
    let state = ChatTurnStreamState {
        conversation_id: local_cid.to_string(),
        project_path: project_path.to_string(),
        user_prompt: prompt.to_string(),
        streaming_text: String::new(),
        is_running: true,
        active_step_type: "starting".to_string(),
        started_at: Utc::now().to_rfc3339(),
        error: String::new(),
        thinking_text: String::new(),
        thinking_tokens: 0,
        awaiting_answer: false,
        verification_url: String::new(),
        permission_request: None,
        background_tasks: Vec::new(),
        provider: format!("peer:{raw_provider}"),
        model: peer_model,
    };
    if let Ok(mut map) = peer_streams().lock() {
        map.insert(local_cid.to_string(), state);
    }
}

/// Cập nhật trạng thái stream nhận từ máy phụ cho `local_cid` (xóa khi lượt đã dừng)
pub fn update_peer_stream(local_cid: &str, stream: ChatTurnStreamState) {
    if let Ok(mut map) = peer_streams().lock() {
        if stream.is_running {
            map.insert(local_cid.to_string(), stream);
        } else {
            map.remove(local_cid);
        }
    }
}

/// Máy phụ báo conversation không còn chạy: bỏ trạng thái stream đã ghi. Lượt vừa gửi (`starting`) giữ
/// tối đa 30 giây, vì tóm tắt cũ có thể đến sau khi gửi mà trước khi máy phụ bắt đầu chạy.
pub fn settle_peer_stream(local_cid: &str) {
    if let Ok(mut map) = peer_streams().lock() {
        let finished = map.get(local_cid).is_some_and(|s| {
            s.active_step_type != "starting"
                || DateTime::parse_from_rfc3339(&s.started_at)
                    .map(|t| Utc::now().signed_duration_since(t).num_seconds() > 30)
                    .unwrap_or(true)
        });
        if finished {
            map.remove(local_cid);
        }
    }
}

pub fn clear_peer_stream(local_cid: &str) {
    if let Ok(mut map) = peer_streams().lock() {
        map.remove(local_cid);
    }
}

pub fn active_peer_streams() -> HashMap<String, ChatTurnStreamState> {
    peer_streams().lock().map(|m| m.clone()).unwrap_or_default()
}

pub fn is_peer_stream_running(local_cid: &str) -> bool {
    peer_streams()
        .lock()
        .map(|m| m.get(local_cid).is_some_and(|s| s.is_running))
        .unwrap_or(false)
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct BridgeContinueRequest {
    pub conversation_id: String,
    #[serde(default)]
    pub prompt: String,
    #[serde(default)]
    pub project_path: String,
    #[serde(default)]
    pub model: String,
    #[serde(default)]
    pub agent_name: String,
    #[serde(default)]
    pub images: Vec<ChatImage>,
}

/// Xác định provider (`claude-cli` hoặc `agy`) từ id model trên máy phụ
pub fn source_of_model(model: &str) -> &'static str {
    let raw = model.trim().strip_prefix("peer:").unwrap_or(model.trim());
    if raw.starts_with("claude-cli:") || raw == "sonnet" || raw == "opus" || raw == "haiku" {
        "claude-cli"
    } else {
        "agy"
    }
}

/// Chuyển một lượt tiếp tục sang model trên máy phụ qua bridge.
/// - Lần đầu với `(local_cid, peer_url, peer_source)`: tạo conversation mới trên máy phụ kèm
///   ngữ cảnh hội thoại hiện tại (và link `/api/session/share` khi lịch sử dài).
/// - Các lần sau: tiếp tục thẳng vào `peer_conversation_id` đã liên kết (kèm delta nếu máy chính
///   vừa chạy thêm lượt cục bộ xen giữa).
pub async fn continue_chat(req: BridgeContinueRequest) -> Result<Value, String> {
    let local_cid = req.conversation_id.trim().to_string();
    if local_cid.is_empty() {
        return Err("Thiếu conversationId".into());
    }
    let remote_model = req
        .model
        .trim()
        .strip_prefix("peer:")
        .unwrap_or(req.model.trim())
        .to_string();
    if remote_model.is_empty() {
        return Err("Thiếu model máy phụ để tiếp tục".into());
    }
    let user_prompt = req.prompt.trim().to_string();
    if user_prompt.is_empty() && req.images.is_empty() {
        return Err("Nội dung tin nhắn trống".into());
    }
    let peer_url = super::configured_peer_url()?;
    if !super::status().connected {
        return Err("Chưa kết nối tới máy phụ qua bridge".into());
    }
    let peer_source = source_of_model(&remote_model);

    // Đọc session cục bộ + các continuation hiện có (tránh nghẽn worker async)
    let lookup_cid = local_cid.clone();
    let lookup_url = peer_url.clone();
    let (local_sess, existing_row, all_rows) = tokio::task::spawn_blocking(move || {
        let sess = scanner::get_single_session_with_streams(&lookup_cid, &HashMap::new());
        let row = store::get_bridge_continuation(&lookup_cid, &lookup_url, peer_source);
        let rows = store::list_bridge_continuations_for_local(&lookup_cid);
        (sess, row, rows)
    })
    .await
    .map_err(|e| format!("Lỗi đọc phiên cục bộ: {e}"))?;

    let Some(local_sess) = local_sess else {
        return Err("Không tìm thấy conversation trên máy chính".into());
    };

    let project_path = if !req.project_path.trim().is_empty() {
        req.project_path.trim().to_string()
    } else {
        local_sess.project_path.clone()
    };
    if project_path.is_empty() {
        return Err("Conversation chưa có thư mục project".into());
    }

    let last_local_step = local_last_step_index(&local_sess);

    // Nếu các continuation khác vừa chạy trên máy phụ, kéo bản mới nhất về để gộp ngữ cảnh khi bàn giao
    let mut peer_sessions: Vec<ConversationSession> = Vec::new();
    if existing_row.is_none() && !all_rows.is_empty() {
        for r in &all_rows {
            if let Some(ps) = fetch_or_cached_peer_session(r, true).await {
                peer_sessions.push(ps);
            }
        }
    }

    // Quy tắc làm việc với máy chính (sửa file qua mount, thao tác khác qua API SSH) và lệnh analyze/build/test
    // đưa vào prompt bàn giao; chỉ lượt bàn giao đầu tiên mang khối này
    let verify = origin_verify_for(&project_path, &peer_url).await;

    let (target_peer_cid, final_prompt) = match existing_row.as_ref() {
        Some(row) => {
            // Đã có session trên máy phụ: kiểm tra có lượt cục bộ mới phát sinh sau lần đồng bộ trước không
            let delta_steps: Vec<AgentStep> = local_sess
                .steps
                .iter()
                .filter(|s| (s.step_index as i64) > row.synced_local_step)
                .cloned()
                .collect();
            // Quy tắc làm việc với máy chính đã nằm trong prompt bàn giao (lịch sử của máy phụ), nên không nhắc lại
            let prompt =
                build_delta_prompt(&delta_steps, &super::origin_label(), None, &user_prompt);
            (row.peer_conversation_id.clone(), prompt)
        }
        None => {
            let merged_for_handoff = if peer_sessions.is_empty() {
                local_sess.clone()
            } else {
                merge_session_with_continuations(local_sess.clone(), peer_sessions, None)
            };
            let share_info = tokio::task::spawn_blocking({
                let cid = local_cid.clone();
                move || scanner::get_session_share_page(&cid, 0, 0, 50)
            })
            .await
            .ok()
            .flatten();
            let total_pages = share_info.map(|p| p.total_pages).unwrap_or(0);
            let share_url = best_share_url(&local_cid, &peer_url);
            let prompt = build_handoff_prompt(
                &merged_for_handoff,
                Some(&share_url),
                total_pages,
                &super::origin_label(),
                verify.as_ref(),
                &user_prompt,
            );
            (String::new(), prompt)
        }
    };

    let body = json!({
        "prompt": final_prompt,
        "projectPath": project_path,
        "conversationId": target_peer_cid,
        "agentName": req.agent_name,
        "model": remote_model,
        "images": req.images,
    });

    let display_prompt = if user_prompt.is_empty() {
        format!("Đính kèm ({})", req.images.len())
    } else {
        user_prompt.clone()
    };
    set_peer_stream_starting(&local_cid, &project_path, &display_prompt, &remote_model);

    let ack = match super::send_chat(body).await {
        Ok(v) => v,
        Err(e) => {
            clear_peer_stream(&local_cid);
            return Err(e);
        }
    };

    if ack.get("ok") != Some(&json!(true)) {
        clear_peer_stream(&local_cid);
        return Ok(ack);
    }

    let peer_cid = ack
        .get("conversationId")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    if peer_cid.is_empty() {
        clear_peer_stream(&local_cid);
        return Err("Máy phụ không trả về mã conversation".into());
    }

    let now = Utc::now().to_rfc3339();
    let created_at = existing_row
        .as_ref()
        .map(|r| r.created_at.clone())
        .unwrap_or_else(|| now.clone());
    let synced_peer_step = existing_row
        .as_ref()
        .map(|r| r.synced_peer_step)
        .unwrap_or(-1);
    let row = BridgeContinuationRow {
        local_conversation_id: local_cid.clone(),
        peer_url,
        peer_source: peer_source.to_string(),
        peer_conversation_id: peer_cid.clone(),
        synced_local_step: last_local_step,
        synced_peer_step,
        cached_session_json: String::new(),
        created_at,
        updated_at: now,
    };
    store::upsert_bridge_continuation(&row);
    // Liên kết mới: những ChatView đang xem root này phải đăng ký thêm room bên máy phụ
    let linked = local_cid.clone();
    tokio::task::spawn_blocking(move || {
        super::rewatch_root(&crate::conversation_sync::root_id(&linked));
    });
    // Lưu model đang dùng (kèm tiền tố peer:) để lần sau mở lại chọn đúng model máy phụ
    store::set_conversation_model(&local_cid, &format!("peer:{remote_model}"));

    // Trả về conversationId là local_cid để client giữ nguyên cuộc hội thoại hiện tại
    let mut out = ack;
    out["conversationId"] = json!(local_cid);
    out["peerConversationId"] = json!(peer_cid);
    out["projectPath"] = json!(project_path);
    Ok(out)
}

fn local_last_step_index(sess: &ConversationSession) -> i64 {
    sess.steps
        .last()
        .map(|s| s.step_index as i64)
        .or_else(|| {
            scanner::get_session_steps_page(&sess.id, None, 1)
                .and_then(|p| p.steps.last().map(|s| s.step_index as i64))
        })
        .unwrap_or(-1)
}

/// Dựng URL `/api/session/share` mà máy phụ có thể truy cập được (ưu tiên IP cùng lớp /24 với `peer_url`)
pub fn best_share_url(local_cid: &str, peer_url: &str) -> String {
    let port = scanner::listen_port();
    let ips = scanner::detect_lan_ips();
    let peer_host = peer_url
        .trim_start_matches("http://")
        .split(':')
        .next()
        .unwrap_or("");
    let peer_prefix: Option<&str> = peer_host.rsplit_once('.').map(|(p, _)| p);
    let chosen_ip = peer_prefix
        .and_then(|prefix| ips.iter().find(|ip| ip.starts_with(prefix)))
        .or_else(|| ips.first())
        .map(String::as_str)
        .unwrap_or("127.0.0.1");
    format!(
        "http://{chosen_ip}:{port}/api/session/share?id={local_cid}&from_step=0&page=0&limit=50"
    )
}

/// Trạng thái một lượt đã nhóm (USER_INPUT + các bước phản hồi của agent)
#[derive(Clone)]
struct TurnSlice {
    created_at: Option<DateTime<Utc>>,
    steps: Vec<AgentStep>,
    is_peer: bool,
}

fn parse_rfc3339_utc(s: &str) -> Option<DateTime<Utc>> {
    DateTime::parse_from_rfc3339(s)
        .ok()
        .map(|dt| dt.with_timezone(&Utc))
}

fn group_into_turns(steps: Vec<AgentStep>, is_peer: bool) -> Vec<TurnSlice> {
    let mut turns: Vec<TurnSlice> = Vec::new();
    let mut current: Vec<AgentStep> = Vec::new();
    for step in steps {
        if step.step_type == "USER_INPUT" && !current.is_empty() {
            let ts = current
                .first()
                .and_then(|s| parse_rfc3339_utc(&s.created_at));
            turns.push(TurnSlice {
                created_at: ts,
                steps: std::mem::take(&mut current),
                is_peer,
            });
        }
        current.push(step);
    }
    if !current.is_empty() {
        let ts = current
            .first()
            .and_then(|s| parse_rfc3339_utc(&s.created_at));
        turns.push(TurnSlice {
            created_at: ts,
            steps: current,
            is_peer,
        });
    }
    turns
}

fn truncate_chars(text: &str, max_chars: usize) -> String {
    let trimmed = text.trim();
    if trimmed.chars().count() <= max_chars {
        return trimmed.to_string();
    }
    let head: String = trimmed.chars().take(max_chars).collect();
    format!("{head}…")
}

/// Nội dung người dùng đã gỡ khối ảnh, ghi chú thư mục, khối tệp và khối ngữ cảnh bridge; kèm tên các tệp đính kèm
fn clean_user_text_and_files(raw: &str) -> (String, Vec<String>) {
    let (without_img, _) = split_agy_attachments(raw);
    let without_wd = strip_agy_workdir_note(&without_img);
    let (without_files, files) = split_file_block(&without_wd);
    (strip_bridge_context(&without_files), file_names_of(&files))
}

/// Văn bản người dùng cho delta/bàn giao/mục lục: không lộ khối tệp thô, ghi `[kèm N tệp]` nếu có tệp
fn clean_user_display_text(raw: &str) -> String {
    let (text, files) = clean_user_text_and_files(raw);
    match (files.len(), text.is_empty()) {
        (0, _) => text,
        (n, true) => format!("[kèm {n} tệp]"),
        (n, false) => format!("{text} [kèm {n} tệp]"),
    }
}

/// Phần cuối của văn bản, tối đa `max_chars` ký tự (giữ câu trả lời kết luận nằm cuối lượt)
fn tail_chars(text: &str, max_chars: usize) -> String {
    let trimmed = text.trim();
    let total = trimmed.chars().count();
    if total <= max_chars {
        return trimmed.to_string();
    }
    let skip = total - max_chars;
    let tail: String = trimmed.chars().skip(skip).collect();
    format!("…{tail}")
}

/// Số ký tự câu hỏi giữ trong dòng mục lục của một lượt cũ
const OUTLINE_QUESTION_CHARS: usize = 120;

/// Một dòng mục lục cho lượt cũ: câu hỏi rút gọn và số thao tác (không có nội dung trả lời)
fn format_turn_outline(turn: &TurnSlice, idx: usize) -> String {
    let question = turn
        .steps
        .iter()
        .find(|s| s.step_type == "USER_INPUT")
        .map(|s| clean_user_display_text(&s.content))
        .unwrap_or_default();
    let question = truncate_chars(&question.replace('\n', " "), OUTLINE_QUESTION_CHARS);
    let question = if question.is_empty() {
        "(không có nội dung)".to_string()
    } else {
        question
    };
    let tools: usize = turn.steps.iter().map(|s| s.tool_calls.len()).sum();
    let tools_note = if tools > 0 {
        format!(" · {tools} thao tác")
    } else {
        String::new()
    };
    format!("- Lượt {}: {}{}", idx + 1, question, tools_note)
}

/// Nội dung lịch sử đã chọn cho prompt và thống kê để báo cho model biết phần nào chỉ có mục lục
#[derive(Debug, Default, PartialEq)]
struct ContextBody {
    text: String,
    full: usize,
    outlined: usize,
    dropped: usize,
}

/// Chọn lượt cho prompt trong `budget` ký tự. Lượt mới nhất đi trước và được giữ đầy đủ; lượt cũ hơn
/// chuyển thành một dòng mục lục khi hết chỗ; mục lục không vừa thì bỏ (đếm vào `dropped`, phần chi tiết
/// còn đọc được qua link). `pin_first`: lượt đầu luôn đầy đủ (mục tiêu ban đầu của cuộc trò chuyện).
fn build_context_body(turns: &[TurnSlice], budget: usize, pin_first: bool) -> ContextBody {
    let n = turns.len();
    if n == 0 {
        return ContextBody::default();
    }
    let fulls: Vec<String> = turns
        .iter()
        .enumerate()
        .map(|(i, t)| format_turn_summary(t, i))
        .collect();
    let outlines: Vec<String> = turns
        .iter()
        .enumerate()
        .map(|(i, t)| format_turn_outline(t, i))
        .collect();
    let outline_len = |i: usize| outlines[i].chars().count() + 1;

    let mut full = vec![false; n];
    let mut used = 0usize;
    if pin_first {
        full[0] = true;
        used += fulls[0].chars().count() + 1;
    }
    for i in (0..n).rev() {
        if full[i] {
            continue;
        }
        let len = fulls[i].chars().count() + 1;
        // Chỗ dành cho mục lục của các lượt cũ hơn vẫn chưa được chọn đầy đủ
        let older_outlines: usize = (0..i).filter(|j| !full[*j]).map(outline_len).sum();
        let newest_forced = i == n - 1 && used == 0;
        if newest_forced || used + len + older_outlines <= budget {
            full[i] = true;
            used += len;
        } else {
            break;
        }
    }

    let remaining = budget.saturating_sub(used);
    let mut picked_outlines: Vec<usize> = Vec::new();
    let mut outline_used = 0usize;
    for i in (0..n).rev().filter(|i| !full[*i]) {
        let len = outline_len(i);
        if outline_used + len > remaining {
            break;
        }
        outline_used += len;
        picked_outlines.push(i);
    }
    let unchosen = (0..n).filter(|i| !full[*i]).count();
    let dropped = unchosen - picked_outlines.len();
    picked_outlines.sort_unstable();

    let mut text = String::new();
    if dropped > 0 {
        text.push_str(&format!("- ... đã lược {dropped} lượt cũ hơn\n"));
    }
    for i in 0..n {
        if full[i] {
            text.push('\n');
            text.push_str(&fulls[i]);
            text.push('\n');
        } else if picked_outlines.contains(&i) {
            text.push_str(&outlines[i]);
            text.push('\n');
        }
    }
    ContextBody {
        text,
        full: full.iter().filter(|b| **b).count(),
        outlined: picked_outlines.len(),
        dropped,
    }
}

fn format_turn_summary(turn: &TurnSlice, idx: usize) -> String {
    let mut lines: Vec<String> = Vec::new();
    let mut user_text = String::new();
    let mut assistant_parts: Vec<String> = Vec::new();
    let mut tools: Vec<String> = Vec::new();

    for step in &turn.steps {
        if step.step_type == "USER_INPUT" {
            let clean = clean_user_display_text(&step.content);
            if !clean.is_empty() {
                user_text = truncate_chars(&clean, MAX_TURN_TEXT_CHARS);
            }
        } else {
            for tc in &step.tool_calls {
                let label = if !tc.summary_label.trim().is_empty() {
                    tc.summary_label.trim().to_string()
                } else {
                    tc.name.clone()
                };
                let label = if tc.result_brief.trim().is_empty() {
                    label
                } else {
                    format!("{label} → {}", tc.result_brief.trim())
                };
                if !label.is_empty() && tools.len() < 12 {
                    tools.push(label);
                }
            }
            if step.step_type == "PLANNER_RESPONSE" && !step.content.trim().is_empty() {
                assistant_parts.push(truncate_chars(&step.content, MAX_TURN_TEXT_CHARS));
            }
        }
    }

    lines.push(format!("### Lượt {}", idx + 1));
    if !user_text.is_empty() {
        lines.push(format!("Người dùng: {user_text}"));
    }
    if !tools.is_empty() {
        lines.push(format!("Thao tác đã chạy: {}", tools.join("; ")));
    }
    if !assistant_parts.is_empty() {
        lines.push(format!(
            "Trợ lý: {}",
            tail_chars(&assistant_parts.join("\n"), MAX_TURN_TEXT_CHARS)
        ));
    }
    lines.join("\n")
}

/// Tạo prompt bàn giao ngữ cảnh đầy đủ khi bắt đầu tiếp tục một conversation cục bộ trên máy phụ
pub fn build_handoff_prompt(
    session: &ConversationSession,
    share_url: Option<&str>,
    total_share_pages: usize,
    origin_host: &str,
    verify: Option<&OriginVerify>,
    user_prompt: &str,
) -> String {
    let turns = group_into_turns(session.steps.clone(), false);
    let body_pick = build_context_body(&turns, MAX_INLINE_CONTEXT_CHARS, true);
    let truncated = body_pick.dropped > 0 || body_pick.outlined > 0;

    let mut header = format!(
        "{BRIDGE_CONTEXT_START}\n\
         Cuộc hội thoại \"{}\" đang được chuyển tiếp từ máy chính ({origin_host}) sang bạn để tiếp tục thực thi.\n\
         Project gốc: {} (đã mount vào thư mục làm việc hiện tại).",
        session.title.trim(),
        session.project_path.trim(),
    );

    // Liệt kê tối đa 20 file gần nhất đã chạm tới
    let mut files: Vec<String> = Vec::new();
    for f in session.files_touched.iter().rev() {
        if !files.contains(&f.path) {
            files.push(f.path.clone());
            if files.len() >= 20 {
                break;
            }
        }
    }
    if !files.is_empty() {
        files.reverse();
        header.push_str("\nFile liên quan gần đây:\n- ");
        header.push_str(&files.join("\n- "));
    }

    let mut body = String::new();
    if !body_pick.text.is_empty() {
        body.push_str("\n\nLịch sử hội thoại trước đó:\n");
        body.push_str(&body_pick.text);
    }

    if truncated || total_share_pages > 1 {
        if let Some(url) = share_url {
            let last = total_share_pages.saturating_sub(1);
            body.push_str(&format!(
                "\nNếu cần xem đầy đủ toàn bộ các bước trước đó, hãy đọc API phân trang: {url} \
                 (tổng {total_share_pages} trang, tham số page từ 0 đến {last}).\n"
            ));
        }
    }

    let verify_block = verify.map(verify_section).unwrap_or_default();
    format!(
        "{header}{body}\n{verify_block}{BRIDGE_CONTEXT_END}\n\n{}",
        user_prompt.trim()
    )
}

/// Prompt cho lượt tiếp tục trên máy phụ: kèm các lượt mới phát sinh ở máy chính (nếu có) và hướng dẫn
/// kiểm tra trên máy chính (nếu có `verify`). Không có gì để kèm thì trả về đúng nội dung người dùng.
pub fn build_delta_prompt(
    delta_steps: &[AgentStep],
    from_host: &str,
    verify: Option<&OriginVerify>,
    user_prompt: &str,
) -> String {
    build_delta_prompt_with_link(delta_steps, from_host, verify, user_prompt, None)
}

/// Như `build_delta_prompt`, thêm `share_url` (trang chi tiết của conversation nguồn) để đọc các lượt chỉ có
/// mục lục hoặc đã bị lược.
pub fn build_delta_prompt_with_link(
    delta_steps: &[AgentStep],
    from_host: &str,
    verify: Option<&OriginVerify>,
    user_prompt: &str,
    share_url: Option<&str>,
) -> String {
    let turns = group_into_turns(delta_steps.to_vec(), false);
    let pick = build_context_body(&turns, MAX_INLINE_CONTEXT_CHARS, false);
    let verify_block = verify.map(verify_section).unwrap_or_default();
    if pick.text.is_empty() && verify_block.is_empty() {
        return user_prompt.trim().to_string();
    }
    let mut intro = String::new();
    if !pick.text.is_empty() {
        intro.push_str(&format!(
            "Các lượt trao đổi mới vừa diễn ra trên {from_host} sau lần bạn xử lý gần nhất:\n{}\n",
            pick.text
        ));
    }
    if pick.outlined > 0 || pick.dropped > 0 {
        if let Some(url) = share_url {
            intro.push_str(&format!(
                "Các lượt cũ chỉ có mục lục. Muốn xem chi tiết, đọc trang: {url}\n"
            ));
        }
    }
    format!(
        "{BRIDGE_CONTEXT_START}\n{intro}{verify_block}{BRIDGE_CONTEXT_END}\n\n{}",
        user_prompt.trim()
    )
}

/// Thông tin để máy phụ gọi API SSH của máy chính (đọc đĩa và DB ở luồng blocking).
/// None khi không xác định được máy "Máy này" của máy chính. Project không có manifest vẫn có thông tin
/// (danh sách lệnh rỗng): quy tắc làm việc qua API SSH vẫn cần được đưa vào prompt bàn giao.
async fn origin_verify_for(project_path: &str, peer_url: &str) -> Option<OriginVerify> {
    let project = project_path.to_string();
    let peer = peer_url.to_string();
    tokio::task::spawn_blocking(move || {
        let host_id = crate::setup::ssh::ensure_local_host()?;
        let steps = detect_verify_steps(std::path::Path::new(&project));
        Some(OriginVerify {
            base_url: origin_base_url(&peer),
            host_id,
            project_path: project,
            steps,
        })
    })
    .await
    .ok()
    .flatten()
}

/// Lấy chi tiết session máy phụ (tươi từ máy phụ khi đang kết nối, hoặc từ cache SQLite)
pub(super) async fn fetch_or_cached_peer_session(
    row: &BridgeContinuationRow,
    refresh_live: bool,
) -> Option<ConversationSession> {
    if refresh_live && super::status().connected && super::status().url == row.peer_url {
        let path = format!("/api/session?id={}", row.peer_conversation_id);
        if let Ok(mut val) = super::get_peer(&path).await {
            if val.get("id").and_then(Value::as_str).is_some() {
                if let Some(mapped) = super::map_peer_session(&val) {
                    val = mapped;
                }
                if let Ok(json_str) = serde_json::to_string(&val) {
                    let updated_at = val
                        .get("updatedAt")
                        .and_then(Value::as_str)
                        .unwrap_or(&row.updated_at)
                        .to_string();
                    store::update_bridge_continuation_cache(
                        &row.peer_conversation_id,
                        &json_str,
                        &updated_at,
                    );
                }
                if let Ok(sess) = serde_json::from_value::<ConversationSession>(val) {
                    return Some(sess);
                }
            }
        }
    }
    if !row.cached_session_json.is_empty() {
        if let Ok(sess) = serde_json::from_str::<ConversationSession>(&row.cached_session_json) {
            return Some(sess);
        }
    }
    None
}

/// Gộp session cục bộ với các session máy phụ (chỉ đọc từ cache SQLite, không chặn I/O mạng)
pub fn enrich_local_session_cached(mut local: ConversationSession) -> ConversationSession {
    let rows = store::list_bridge_continuations_for_local(&local.id);
    if rows.is_empty() {
        return local;
    }
    let mut peers: Vec<ConversationSession> = Vec::new();
    for r in &rows {
        if !r.cached_session_json.is_empty() {
            if let Ok(sess) = serde_json::from_str::<ConversationSession>(&r.cached_session_json) {
                peers.push(sess);
            }
        }
    }
    let running = active_peer_streams().remove(&local.id);
    if peers.is_empty() {
        if running.is_some() {
            local.status = "running".to_string();
            local.is_interrupted = false;
        }
        return local;
    }
    merge_session_with_continuations(local, peers, running.as_ref())
}

/// Gộp session cục bộ với các session máy phụ, có làm mới dữ liệu tươi từ máy phụ nếu đang kết nối
pub async fn enrich_local_session_live(local: ConversationSession) -> ConversationSession {
    let rows = tokio::task::spawn_blocking({
        let id = local.id.clone();
        move || store::list_bridge_continuations_for_local(&id)
    })
    .await
    .unwrap_or_default();
    if rows.is_empty() {
        return local;
    }
    let mut peers: Vec<ConversationSession> = Vec::new();
    for r in &rows {
        if let Some(sess) = fetch_or_cached_peer_session(r, true).await {
            peers.push(sess);
        }
    }
    let running = active_peer_streams().remove(&local.id);
    if peers.is_empty() {
        let mut out = local;
        if running.is_some() {
            out.status = "running".to_string();
            out.is_interrupted = false;
        }
        return out;
    }
    merge_session_with_continuations(local, peers, running.as_ref())
}

/// Delta chờ đưa vào lượt local: nội dung prompt và các mốc đồng bộ `(peer_conversation_id, bước lớn nhất)`.
/// Mốc chỉ được ghi (`commit_peer_delta`) khi tiến trình của lượt đã khởi chạy, để lượt lỗi trước đó không làm mất delta.
pub struct PeerDelta {
    pub text: String,
    pub commits: Vec<(String, i64)>,
}

/// Nếu `local_cid` đang có các lượt máy phụ chưa được đồng bộ vào prompt cục bộ, trả về phần delta
/// để gắn vào lượt chạy cục bộ khi người dùng chuyển từ model máy phụ về lại model máy chính.
/// Hàm này không ghi gì vào DB.
pub async fn take_peer_delta_for_local(local_cid: &str) -> Option<PeerDelta> {
    let rows = tokio::task::spawn_blocking({
        let id = local_cid.to_string();
        move || store::list_bridge_continuations_for_local(&id)
    })
    .await
    .ok()?;
    if rows.is_empty() {
        return None;
    }
    let mut delta_steps: Vec<AgentStep> = Vec::new();
    let mut commits: Vec<(String, i64)> = Vec::new();
    let mut share_url: Option<String> = None;
    for r in &rows {
        let Some(peer) = fetch_or_cached_peer_session(r, true).await else {
            continue;
        };
        let max_step = peer
            .steps
            .iter()
            .map(|s| s.step_index as i64)
            .max()
            .unwrap_or(-1);
        let new_steps: Vec<AgentStep> = peer
            .steps
            .into_iter()
            .filter(|s| (s.step_index as i64) > r.synced_peer_step)
            .collect();
        if !new_steps.is_empty() {
            share_url.get_or_insert_with(|| {
                format!(
                    "{}/api/session/share?id={}&from_step=0&page=0&limit=50",
                    r.peer_url.trim_end_matches('/'),
                    r.peer_conversation_id
                )
            });
            delta_steps.extend(new_steps);
            commits.push((r.peer_conversation_id.clone(), max_step));
        }
    }
    if delta_steps.is_empty() {
        return None;
    }
    let text =
        build_delta_prompt_with_link(&delta_steps, "máy phụ", None, "", share_url.as_deref());
    Some(PeerDelta { text, commits })
}

/// Ghi các mốc đồng bộ delta sau khi lượt local đã khởi chạy
pub fn commit_peer_delta(local_cid: &str, commits: &[(String, i64)]) {
    for (peer_cid, max_step) in commits {
        store::update_bridge_synced_peer_step(local_cid, peer_cid, *max_step);
    }
}

/// Chuyển đường dẫn nằm trong thư mục mount của máy phụ về đúng đường dẫn project trên máy chính
pub fn rewrite_mount_path(path: &str, local_project_path: &str) -> String {
    let marker = "/.local/share/muop-agent/mounts/";
    let Some(pos) = path.find(marker) else {
        return path.to_string();
    };
    let after = &path[pos + marker.len()..];
    let base = local_project_path.trim_end_matches('/');
    match after.find('/') {
        Some(slash) => format!("{base}{}", &after[slash..]),
        None => base.to_string(),
    }
}

fn normalize_peer_step(
    mut step: AgentStep,
    peer_source: &str,
    local_project_path: &str,
) -> AgentStep {
    if step.step_type == "USER_INPUT" {
        let (content, files) = clean_user_text_and_files(&step.content);
        step.content = content;
        if !files.is_empty() {
            step.file_names = files;
        }
    } else if step.step_type == "PLANNER_RESPONSE" {
        let base_provider = peer_source.strip_prefix("peer:").unwrap_or(peer_source);
        step.provider = format!("peer:{base_provider}");
        if step.model.is_empty() {
            step.model = format!("peer:{peer_source}");
        } else if !step.model.starts_with("peer:") {
            step.model = format!("peer:{}", step.model);
        }
    }
    step.image_urls = step
        .image_urls
        .into_iter()
        .map(|u| u.replace("/api/chat/attachment?", "/api/bridge/attachment?"))
        .collect();
    for tc in &mut step.tool_calls {
        if let Some(p) = &tc.target_path {
            tc.target_path = Some(rewrite_mount_path(p, local_project_path));
        }
    }
    step
}

fn normalize_peer_file(mut f: FileTouchRecord, local_project_path: &str) -> FileTouchRecord {
    f.path = rewrite_mount_path(&f.path, local_project_path);
    f
}

/// Gộp `local` với các `peers` thành một `ConversationSession` thống nhất:
/// - Giữ nguyên `step_index` của các lượt cục bộ trước lượt máy phụ đầu tiên (để phân trang cuộn
///   lên không bị lệch chỉ số).
/// - Các lượt từ lượt máy phụ đầu tiên trở đi được đánh số nối tiếp theo thứ tự thời gian.
pub fn merge_session_with_continuations(
    mut local: ConversationSession,
    peers: Vec<ConversationSession>,
    running_stream: Option<&ChatTurnStreamState>,
) -> ConversationSession {
    let local_project_path = local.project_path.clone();
    let local_steps = std::mem::take(&mut local.steps);
    let local_own_steps = local_steps.clone();
    let mut all_turns = group_into_turns(local_steps, false);

    // Conversation ghép với máy phụ: đưa nút gốc máy chính và từng máy phụ vào `merged_members`,
    // gắn sub-agent của từng thành viên vào đúng nút gốc của nó thay vì ghi đè `subagent_lanes`.
    if !peers.is_empty() && local.merged_members.is_empty() {
        local
            .merged_members
            .push(crate::chat::thread::member_summary(
                &local,
                None,
                None,
                Some(local_own_steps),
                None,
            ));
        local.subagent_lanes = crate::chat::thread::reparent_member_lanes(
            &local.id,
            &local.source,
            &local.subagent_lanes,
        );
    }

    let mut latest_peer_meta: Option<(DateTime<Utc>, &ConversationSession)> = None;
    for peer in &peers {
        let cleaned_steps: Vec<AgentStep> = peer
            .steps
            .iter()
            .cloned()
            .map(|s| normalize_peer_step(s, &peer.source, &local_project_path))
            .collect();
        let peer_files_paths: Vec<String> = {
            let mut seen = HashSet::new();
            let mut out = Vec::new();
            for f in &peer.files_touched {
                let p = rewrite_mount_path(&f.path, &local_project_path);
                if !p.is_empty() && seen.insert(p.clone()) {
                    out.push(p);
                }
            }
            out
        };
        let peer_source = format!(
            "peer:{}",
            peer.source.strip_prefix("peer:").unwrap_or(&peer.source)
        );
        let mut peer_summary = crate::chat::thread::member_summary(
            peer,
            None,
            Some(peer_source),
            Some(cleaned_steps.clone()),
            Some(peer_files_paths),
        );
        if !peer_summary.context_model.is_empty()
            && !peer_summary.context_model.starts_with("peer:")
        {
            peer_summary.context_model = format!("peer:{}", peer_summary.context_model);
        }
        local.merged_members.push(peer_summary);
        local
            .subagent_lanes
            .extend(crate::chat::thread::reparent_member_lanes(
                &peer.id,
                &peer.source,
                &peer.subagent_lanes,
            ));
        local.lanes_loaded |= peer.lanes_loaded;
        local.has_parallel_flow = !local.subagent_lanes.is_empty();

        all_turns.extend(group_into_turns(cleaned_steps, true));

        local.total_input_tokens += peer.total_input_tokens;
        local.total_output_tokens += peer.total_output_tokens;
        local.total_cache_tokens += peer.total_cache_tokens;

        if peer.updated_at > local.updated_at {
            local.updated_at = peer.updated_at.clone();
        }
        if let Some(ts) = parse_rfc3339_utc(&peer.updated_at) {
            if latest_peer_meta.as_ref().is_none_or(|(best, _)| ts > *best) {
                latest_peer_meta = Some((ts, peer));
            }
        }
        for f in &peer.files_touched {
            local
                .files_touched
                .push(normalize_peer_file(f.clone(), &local_project_path));
        }
        for cmd in &peer.commands_run {
            local.commands_run.push(cmd.clone());
        }
        for plan in &peer.pending_plans {
            if !local
                .pending_plans
                .iter()
                .any(|p| p.file_name == plan.file_name)
            {
                local.pending_plans.push(plan.clone());
            }
        }
    }

    // Sắp xếp ổn định theo thời điểm bắt đầu từng lượt (lượt máy phụ và lượt máy chính không bị cắt ngang)
    all_turns.sort_by(|a, b| a.created_at.cmp(&b.created_at));

    let first_peer_pos = all_turns.iter().position(|t| t.is_peer);
    let mut merged_steps: Vec<AgentStep> = Vec::new();
    let mut next_index: usize = 0;

    for (turn_pos, mut turn) in all_turns.into_iter().enumerate() {
        let renumber = first_peer_pos.is_some_and(|fp| turn_pos >= fp);
        if !renumber {
            for s in turn.steps {
                if s.step_index >= next_index {
                    next_index = s.step_index + 1;
                }
                merged_steps.push(s);
            }
        } else {
            for s in &mut turn.steps {
                s.step_index = next_index;
                next_index += 1;
            }
            merged_steps.extend(turn.steps);
        }
    }

    let last_turn_is_peer = merged_steps
        .iter()
        .rev()
        .find(|s| s.step_type == "PLANNER_RESPONSE")
        .is_some_and(|s| s.model.starts_with("peer:"));

    local.steps = merged_steps;

    let any_peer_running = peers.iter().any(|p| p.status == "running");
    if running_stream.is_some_and(|s| s.is_running) || any_peer_running {
        local.status = "running".to_string();
        local.is_interrupted = false;
        local.interrupted_reason = None;
    } else if last_turn_is_peer {
        if let Some((_, latest_peer)) = latest_peer_meta {
            local.status = latest_peer.status.clone();
            local.is_interrupted = latest_peer.is_interrupted;
            local.interrupted_reason = latest_peer.interrupted_reason.clone();
            if latest_peer.context_tokens > 0 {
                local.context_tokens = latest_peer.context_tokens;
                if !latest_peer.context_model.is_empty() {
                    local.context_model = if latest_peer.context_model.starts_with("peer:") {
                        latest_peer.context_model.clone()
                    } else {
                        format!("peer:{}", latest_peer.context_model)
                    };
                }
            }
        }
    }

    // Bảo đảm `selected_model` giữ bản ghi mới nhất từ DB (có thể là `peer:...`)
    if let Some(saved_model) = store::conversation_model(&local.id) {
        if !saved_model.is_empty() {
            local.selected_model = saved_model;
        }
    }

    local
}

/// Kiểm tra nhanh `id` có phải conversation phụ thuộc một conversation cục bộ không (để ẩn khỏi
/// danh sách peer riêng lẻ).
pub fn linked_peer_ids() -> HashSet<String> {
    store::list_all_bridge_continuations()
        .into_iter()
        .map(|r| r.peer_conversation_id)
        .collect()
}

/// Xử lý `chat:stream` nhận từ máy phụ: nếu thuộc một conversation cục bộ thì đổi `conversationId`
/// về id cục bộ, làm sạch `userPrompt`, và cập nhật bộ theo dõi stream. Trả về `Some(rewritten)`.
pub fn remap_peer_stream_event(data: &Value) -> Option<Value> {
    let peer_cid = data.get("conversationId").and_then(Value::as_str)?;
    let row = store::find_local_by_peer_conversation(peer_cid)?;
    let mut out = data.clone();
    out["conversationId"] = json!(row.local_conversation_id);
    if let Some(prompt) = out.get("userPrompt").and_then(Value::as_str) {
        out["userPrompt"] = json!(clean_user_display_text(prompt));
    }
    if let Some(provider) = out.get("provider").and_then(Value::as_str) {
        if !provider.is_empty() && !provider.starts_with("peer:") {
            out["provider"] = json!(format!("peer:{provider}"));
        }
    }
    if let Some(model) = out.get("model").and_then(Value::as_str) {
        if !model.is_empty() && !model.starts_with("peer:") {
            out["model"] = json!(format!("peer:{model}"));
        }
    }
    // Máy phụ chạy trong thư mục mount: trả về project của máy chính như conversation đã gộp
    if let Some(local_project) = local_stream_project(&row.local_conversation_id) {
        localize_stream_project(&mut out, &local_project);
    }
    if let Ok(stream) = serde_json::from_value::<ChatTurnStreamState>(out.clone()) {
        update_peer_stream(&row.local_conversation_id, stream);
    }
    Some(out)
}

/// Project của máy chính đã ghi khi bắt đầu lượt tiếp tục (xem `set_peer_stream_starting`)
fn local_stream_project(local_cid: &str) -> Option<String> {
    peer_streams()
        .lock()
        .ok()?
        .get(local_cid)
        .map(|s| s.project_path.clone())
        .filter(|p| !p.is_empty())
}

/// Đổi `projectPath` của sự kiện stream nếu nó là thư mục mount của máy phụ
fn localize_stream_project(data: &mut Value, local_project: &str) {
    let Some(path) = data.get("projectPath").and_then(Value::as_str) else {
        return;
    };
    let localized = rewrite_mount_path(path, local_project);
    if localized != path {
        data["projectPath"] = json!(localized);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_step(idx: usize, kind: &str, content: &str, ts: &str, model: &str) -> AgentStep {
        AgentStep {
            step_index: idx,
            source: "MODEL".into(),
            step_type: kind.into(),
            status: "DONE".into(),
            created_at: ts.into(),
            content: content.into(),
            thinking: String::new(),
            tool_calls: Vec::new(),
            input_tokens: 10,
            output_tokens: 20,
            cache_read_tokens: 0,
            agent_name: "Coordinator".into(),
            phase: String::new(),
            vietnamese_title: String::new(),
            vietnamese_detail: String::new(),
            model: model.into(),
            model_effort: String::new(),
            provider: String::new(),
            image_count: 0,
            image_urls: Vec::new(),
            file_names: Vec::new(),
            pm_mode: false,
        }
    }

    fn sample_session(
        id: &str,
        source: &str,
        project_path: &str,
        steps: Vec<AgentStep>,
    ) -> ConversationSession {
        ConversationSession {
            id: id.into(),
            title: "Sửa lỗi auth".into(),
            created_at: "2026-12-05T01:00:00Z".into(),
            updated_at: "2026-12-05T01:05:00Z".into(),
            status: "completed".into(),
            current_phase: String::new(),
            steps,
            subagent_lanes: Vec::new(),
            lanes_loaded: false,
            files_touched: Vec::new(),
            commands_run: Vec::new(),
            total_input_tokens: 10,
            total_output_tokens: 20,
            total_cache_tokens: 0,
            project_name: "muop-agent".into(),
            project_path: project_path.into(),
            is_simulated: false,
            pending_plans: Vec::new(),
            git_sync_status: None,
            is_interrupted: false,
            interrupted_reason: None,
            custom_agents: Vec::new(),
            available_agents: Vec::new(),
            has_parallel_flow: false,
            source: source.into(),
            context_tokens: 0,
            context_model: String::new(),
            selected_model: String::new(),
            pinned: false,
            merged_members: Vec::new(),
        }
    }

    #[test]
    fn delta_and_peer_steps_never_show_the_raw_file_block() {
        let raw = "Xem giúp\n\n[Tệp đính kèm]\n- a.pdf (2.0 KB) -> /u/files/1/a.pdf\n- b.txt (3 B) -> /u/files/2/b.txt\nHãy đọc các tệp trên bằng công cụ đọc file trước khi trả lời.";
        let shown = clean_user_display_text(raw);
        assert_eq!(shown, "Xem giúp [kèm 2 tệp]");
        assert!(!shown.contains("/u/files"));
        assert_eq!(
            clean_user_display_text(
                "[Tệp đính kèm]\n- a.pdf (2.0 KB) -> /u/files/1/a.pdf\nHãy đọc các tệp trên bằng công cụ đọc file trước khi trả lời."
            ),
            "[kèm 1 tệp]"
        );
        let mut step = sample_step(1, "USER_INPUT", raw, "2026-12-24T00:00:00Z", "");
        step = normalize_peer_step(step, "claude-cli", "/p");
        assert_eq!(step.content, "Xem giúp");
        assert_eq!(step.file_names, vec!["a.pdf", "b.txt"]);
    }

    #[test]
    fn stream_event_project_path_is_localized_only_for_mount_paths() {
        let local = "/home/john/Documents/muop-ecosystem/bridge-continue-test";
        let mut mounted = json!({
            "projectPath": "/Users/johndylan/.local/share/muop-agent/mounts/237fb54c56e9fe01"
        });
        localize_stream_project(&mut mounted, local);
        assert_eq!(mounted["projectPath"], json!(local));

        let mut plain = json!({ "projectPath": "/tmp/other" });
        localize_stream_project(&mut plain, local);
        assert_eq!(plain["projectPath"], json!("/tmp/other"));

        let mut missing = json!({ "conversationId": "x" });
        localize_stream_project(&mut missing, local);
        assert!(missing.get("projectPath").is_none());
    }

    #[test]
    fn rewrites_mount_paths_back_to_local_project() {
        assert_eq!(
            rewrite_mount_path(
                "/Users/johndylan/.local/share/muop-agent/mounts/3b0cf23755d3e304/lib/main.dart",
                "/home/john/Documents/muop-ecosystem/muop-agent"
            ),
            "/home/john/Documents/muop-ecosystem/muop-agent/lib/main.dart"
        );
        assert_eq!(
            rewrite_mount_path("/tmp/other.txt", "/home/john/p"),
            "/tmp/other.txt"
        );
    }

    #[test]
    fn handoff_prompt_carries_standing_work_rules_inside_context_block() {
        // Quy tắc làm việc (sửa file qua mount, thao tác khác qua API SSH) phải có trong prompt khởi tạo
        // ngay cả khi project không có manifest, và nằm trong khối ngữ cảnh (không lộ ra chat)
        let local = sample_session(
            "loc-rules",
            "agy",
            "/home/john/p",
            vec![sample_step(
                0,
                "USER_INPUT",
                "Thêm hàm",
                "2026-12-05T01:00:00Z",
                "",
            )],
        );
        let verify = crate::bridge::verify::OriginVerify {
            base_url: "http://192.168.31.96:8787".into(),
            host_id: 8,
            project_path: "/home/john/p".into(),
            steps: vec![],
        };
        let prompt = build_handoff_prompt(&local, None, 1, "Desktop", Some(&verify), "Sửa nốt");
        assert!(prompt.contains("KHÔNG dùng API SSH để sửa file"));
        assert!(prompt.contains("POST http://192.168.31.96:8787/api/ssh/exec"));
        assert_eq!(strip_bridge_context(&prompt), "Sửa nốt");
    }

    #[test]
    fn handoff_prompt_wraps_context_and_keeps_user_prompt_after_marker() {
        let local = sample_session(
            "loc-1",
            "claude-cli",
            "/home/john/p",
            vec![
                sample_step(
                    0,
                    "USER_INPUT",
                    "Kiểm tra login",
                    "2026-12-05T01:00:00Z",
                    "",
                ),
                sample_step(
                    1,
                    "PLANNER_RESPONSE",
                    "Đã thấy lỗi ở token.rs",
                    "2026-12-05T01:01:00Z",
                    "claude-sonnet-4-6",
                ),
            ],
        );
        let prompt = build_handoff_prompt(
            &local,
            Some("http://192.168.1.5:8787/api/session/share?id=loc-1&from_step=0&page=0&limit=50"),
            1,
            "Desktop",
            None,
            "Sửa nốt unit test",
        );
        assert!(prompt.starts_with(BRIDGE_CONTEXT_START));
        assert!(prompt.contains("Kiểm tra login"));
        assert!(prompt.contains("Đã thấy lỗi ở token.rs"));
        assert_eq!(strip_bridge_context(&prompt), "Sửa nốt unit test");
    }

    #[test]
    fn merge_keeps_local_indices_before_peer_and_renumbers_after() {
        let local = sample_session(
            "loc-1",
            "agy",
            "/home/john/p",
            vec![
                sample_step(10, "USER_INPUT", "Bước cũ 1", "2026-12-05T01:00:00Z", ""),
                sample_step(
                    11,
                    "PLANNER_RESPONSE",
                    "Trả lời 1",
                    "2026-12-05T01:01:00Z",
                    "gemini-4",
                ),
                sample_step(
                    12,
                    "USER_INPUT",
                    "Quay lại máy chính",
                    "2026-12-05T01:10:00Z",
                    "",
                ),
                sample_step(
                    13,
                    "PLANNER_RESPONSE",
                    "Xong cục bộ",
                    "2026-12-05T01:11:00Z",
                    "gemini-4",
                ),
            ],
        );
        let peer = sample_session(
            "peer-1",
            "claude-cli",
            "/mnt/p",
            vec![
                sample_step(
                    0,
                    "USER_INPUT",
                    &format!("{BRIDGE_CONTEXT_START}\nhistory\n{BRIDGE_CONTEXT_END}\n\nTiếp tục trên máy phụ"),
                    "2026-12-05T01:05:00Z",
                    "",
                ),
                sample_step(1, "PLANNER_RESPONSE", "Máy phụ đã sửa", "2026-12-05T01:06:00Z", "claude-opus-4-6"),
            ],
        );
        let merged = merge_session_with_continuations(local, vec![peer], None);
        let contents: Vec<&str> = merged.steps.iter().map(|s| s.content.as_str()).collect();
        assert_eq!(
            contents,
            vec![
                "Bước cũ 1",
                "Trả lời 1",
                "Tiếp tục trên máy phụ",
                "Máy phụ đã sửa",
                "Quay lại máy chính",
                "Xong cục bộ",
            ]
        );
        let indices: Vec<usize> = merged.steps.iter().map(|s| s.step_index).collect();
        assert_eq!(indices, vec![10, 11, 12, 13, 14, 15]);
        assert_eq!(merged.steps[3].model, "peer:claude-opus-4-6");
        assert_eq!(merged.total_output_tokens, 40);
    }
}

#[cfg(test)]
mod peer_stream_settle_tests {
    use super::*;

    #[test]
    fn finished_peer_summary_clears_running_stream_but_not_a_fresh_start() {
        let id = "settle-test-conversation";
        set_peer_stream_starting(id, "/p", "hi", "claude-cli:x");
        // Tóm tắt cũ đến ngay sau khi gửi: lượt còn ở trạng thái khởi động, giữ lại
        settle_peer_stream(id);
        assert!(is_peer_stream_running(id));
        // Máy phụ đã báo chạy (stream thật), rồi báo xong: bỏ
        let mut stream = active_peer_streams().remove(id).unwrap();
        stream.active_step_type = "agent_response".into();
        update_peer_stream(id, stream);
        settle_peer_stream(id);
        assert!(!is_peer_stream_running(id));
    }
}

#[cfg(test)]
mod delta_budget_tests {
    use super::*;

    fn step(idx: usize, kind: &str, content: &str) -> AgentStep {
        AgentStep {
            step_index: idx,
            source: "MODEL".into(),
            step_type: kind.into(),
            status: "DONE".into(),
            created_at: "2026-12-07T01:00:00Z".into(),
            content: content.into(),
            thinking: String::new(),
            tool_calls: Vec::new(),
            input_tokens: 0,
            output_tokens: 0,
            cache_read_tokens: 0,
            agent_name: "Coordinator".into(),
            phase: String::new(),
            vietnamese_title: String::new(),
            vietnamese_detail: String::new(),
            model: String::new(),
            model_effort: String::new(),
            provider: String::new(),
            image_count: 0,
            image_urls: Vec::new(),
            file_names: Vec::new(),
            pm_mode: false,
        }
    }

    /// Một lượt: câu hỏi người dùng + `replies` câu trả lời dài `reply_len` ký tự mỗi câu
    fn turn(i: usize, replies: usize, reply_len: usize) -> Vec<AgentStep> {
        let mut out = vec![step(
            i * 100,
            "USER_INPUT",
            &format!("Yêu cầu số {i}: kiểm tra mục {i}."),
        )];
        for r in 0..replies {
            out.push(step(
                i * 100 + r + 1,
                "PLANNER_RESPONSE",
                &"a".repeat(reply_len),
            ));
        }
        out
    }

    #[test]
    fn delta_keeps_newest_turn_when_history_exceeds_budget() {
        let steps: Vec<AgentStep> = (1..=30).flat_map(|i| turn(i, 1, 1500)).collect();
        let prompt = build_delta_prompt(&steps, "máy phụ", None, "");
        assert!(prompt.contains("Yêu cầu số 30:"), "thiếu lượt mới nhất");
        assert!(prompt.chars().count() <= MAX_INLINE_CONTEXT_CHARS + 500);
    }

    #[test]
    fn turn_summary_shows_tool_result_brief_next_to_tool_name() {
        let mut s = step(1, "PLANNER_RESPONSE", "Đã chạy xong.");
        s.tool_calls.push(crate::models::ToolCallInfo {
            name: "mcp__muop-agent__verify_start".into(),
            args: std::collections::HashMap::new(),
            summary_label: "mcp__muop-agent__verify_start".into(),
            target_path: None,
            repo_tag: String::new(),
            tool_use_id: "toolu_1".into(),
            result_brief: "jobId=job-42, ok=true".into(),
            image_urls: Vec::new(),
        });
        let turns = group_into_turns(vec![step(0, "USER_INPUT", "Verify đi."), s], false);
        let summary = format_turn_summary(&turns[0], 0);
        assert!(
            summary.contains("mcp__muop-agent__verify_start → jobId=job-42, ok=true"),
            "{summary}"
        );
    }

    #[test]
    fn old_turns_become_outline_lines_and_link_is_added() {
        let steps: Vec<AgentStep> = (1..=30).flat_map(|i| turn(i, 1, 1500)).collect();
        let turns = group_into_turns(steps.clone(), false);
        let pick = build_context_body(&turns, MAX_INLINE_CONTEXT_CHARS, false);
        assert!(
            pick.full >= 1 && pick.outlined + pick.dropped > 0,
            "{pick:?}"
        );
        assert!(
            pick.text.contains("- Lượt 1: Yêu cầu số 1:"),
            "thiếu mục lục lượt cũ"
        );
        assert!(pick.text.contains("Yêu cầu số 30:"), "thiếu lượt mới nhất");
        let prompt = build_delta_prompt_with_link(
            &steps,
            "máy phụ",
            None,
            "Hỏi tiếp",
            Some("http://peer:8787/api/session/share?id=x&from_step=0&page=0&limit=50"),
        );
        assert!(prompt.contains("Muốn xem chi tiết, đọc trang: http://peer:8787/api/session/share"));
        assert!(prompt.ends_with("Hỏi tiếp"));
    }

    #[test]
    fn pinned_first_turn_stays_full_in_handoff() {
        let mut steps = turn(1, 1, 3000);
        steps.extend((2..=20).flat_map(|i| turn(i, 1, 1500)));
        let turns = group_into_turns(steps, false);
        let pick = build_context_body(&turns, MAX_INLINE_CONTEXT_CHARS, true);
        assert!(
            pick.text.contains("Yêu cầu số 1: kiểm tra mục 1."),
            "lượt đầu bị mục lục hóa"
        );
        assert!(pick.text.contains("Yêu cầu số 20:"));
    }

    #[test]
    fn assistant_summary_keeps_the_final_answer() {
        let mut steps = vec![step(0, "USER_INPUT", "Viết báo cáo.")];
        for k in 0..30 {
            steps.push(step(
                k + 1,
                "PLANNER_RESPONSE",
                &format!("đoạn trung gian {k} {}", "x".repeat(300)),
            ));
        }
        steps.push(step(99, "PLANNER_RESPONSE", "KẾT LUẬN CUỐI CÙNG"));
        let turns = group_into_turns(steps, false);
        let summary = format_turn_summary(&turns[0], 0);
        assert!(
            summary.contains("KẾT LUẬN CUỐI CÙNG"),
            "mất câu trả lời cuối"
        );
        assert!(summary.chars().count() < 3_000, "vượt giới hạn một lượt");
    }

    #[test]
    fn delta_survives_one_oversized_older_turn() {
        // Lượt cũ có 25 câu trả lời dài: tổng vượt ngân sách một mình
        let mut steps = turn(1, 25, 2000);
        steps.extend(turn(2, 1, 200));
        let prompt = build_delta_prompt(&steps, "máy phụ", None, "");
        assert!(
            prompt.contains("Yêu cầu số 2:"),
            "lượt sau bị mất vì lượt cũ quá lớn"
        );
        assert!(prompt.chars().count() <= MAX_INLINE_CONTEXT_CHARS + 500);
    }
}
