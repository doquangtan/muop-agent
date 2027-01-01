//! Chuỗi conversation (thread) trên cùng máy: một conversation hiển thị (root) và các conversation tiếp
//! diễn trên provider khác do bàn giao tạo ra (`chat/handoff.rs`).
//!
//! Quy tắc hiển thị:
//! - Danh sách chỉ hiện root; thành viên bị ẩn (`scanner::scan_all_sessions`).
//! - Chi tiết, sự kiện `session:update`, `fileschange` và `chat:stream` của thành viên được gộp về root:
//!   steps của mọi thành viên sắp theo `created_at`, stream của thành viên hiện với id của root.
//! - Lượt gửi tới root đi tới thành viên đang hoạt động (`is_active`); khác provider thì bàn giao từ thành
//!   viên đó sang thành viên của provider mới (`handoff::handoff`).
//!
//! Bảng `conversation_threads` là nguồn sự thật. Chuỗi cũ (trước khi có bảng này) được dựng lại từ
//! `local_handoffs` khi khởi động (`backfill`).

use crate::infra::store::{self, ThreadMemberRow};
use crate::models::{
    AgentStep, ChatTurnStreamState, ConversationSession, MergedMemberSummary,
    SessionStepsPageResponse, SubagentLane,
};
use crate::scanner;
use chrono::{DateTime, NaiveDateTime, Utc};
use std::collections::{BTreeMap, HashMap, HashSet};

/// Thông tin của một conversation dùng khi dựng chuỗi: thời điểm tạo và provider (`claude-cli` | `agy`)
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConvInfo {
    pub created_at: String,
    pub provider: String,
}

/// Một liên kết bàn giao `src → target`. `updated_at` là lần bàn giao gần nhất; `synced_step` là mốc
/// đồng bộ của nguồn (liên kết xuôi lúc tạo có mốc ≥ 0, liên kết ngược lúc tạo có −1).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Edge {
    pub src: String,
    pub target: String,
    pub updated_at: String,
    pub synced_step: i64,
}

/// Chuỗi cần ghi: root, các thành viên (id, provider) và thành viên đang hoạt động
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ThreadPlan {
    pub root: String,
    pub members: Vec<(String, String)>,
    pub active: String,
}

/// Root của chuỗi chứa `conversation_id`; chính nó nếu không thuộc chuỗi nào
pub fn root_of(conversation_id: &str) -> String {
    store::thread_member(conversation_id)
        .map(|m| m.thread_id)
        .unwrap_or_else(|| conversation_id.to_string())
}

/// Thêm `value` vào `out` theo khóa; nếu đã có một lượt đang chạy ở khóa đó thì giữ lượt đang chạy
fn put_stream(
    out: &mut HashMap<String, ChatTurnStreamState>,
    key: String,
    value: ChatTurnStreamState,
) {
    match out.get(&key) {
        // HashMap iteration order is random. When two providers have a
        // retained stream, consistently pick the newest in the same state.
        Some(existing)
            if (
                existing.is_running,
                &existing.started_at,
                &existing.provider,
            ) >= (value.is_running, &value.started_at, &value.provider) => {}
        _ => {
            out.insert(key, value);
        }
    }
}

/// Đổi khóa stream của thành viên sang root (theo bản đồ `member → root`), để chi tiết root thấy lượt
/// đang chạy trên thành viên. Stream không thuộc thành viên nào giữ nguyên.
pub fn map_streams_to_roots(
    streams: &HashMap<String, ChatTurnStreamState>,
    roots: &HashMap<String, String>,
) -> HashMap<String, ChatTurnStreamState> {
    let mut out = HashMap::new();
    for (cid, state) in streams {
        match roots.get(cid) {
            None => put_stream(&mut out, cid.clone(), state.clone()),
            Some(root) => {
                let mut mapped = state.clone();
                mapped.conversation_id = root.clone();
                put_stream(&mut out, root.clone(), mapped);
            }
        }
    }
    out
}

/// `map_streams_to_roots` với bản đồ thành viên lấy từ DB
pub fn root_streams(
    streams: &HashMap<String, ChatTurnStreamState>,
) -> HashMap<String, ChatTurnStreamState> {
    let roots = store::thread_member_roots();
    if roots.is_empty() {
        return streams.clone();
    }
    map_streams_to_roots(streams, &roots)
}

/// Mọi conversation của chuỗi chứa `conversation_id` (gồm cả nó). Không thuộc chuỗi nào thì chỉ có nó.
pub fn chain_conversation_ids(conversation_id: &str) -> Vec<String> {
    let root = root_of(conversation_id);
    let mut ids: Vec<String> = store::thread_members(&root)
        .into_iter()
        .map(|m| m.conversation_id)
        .collect();
    if !ids.iter().any(|id| id == conversation_id) {
        ids.push(conversation_id.to_string());
    }
    ids
}

/// Stream gửi ra client: thành viên được đổi `conversationId` thành root
pub fn stream_for_client(state: &ChatTurnStreamState) -> ChatTurnStreamState {
    let root = root_of(&state.conversation_id);
    if root == state.conversation_id {
        return state.clone();
    }
    let mut mapped = state.clone();
    mapped.conversation_id = root;
    mapped
}

/// Gộp steps của nhiều conversation theo thời điểm tạo (ổn định: giữ thứ tự cũ khi bằng nhau)
pub fn merge_steps(parts: Vec<Vec<AgentStep>>) -> Vec<AgentStep> {
    let mut all: Vec<AgentStep> = parts.into_iter().flatten().collect();
    all.sort_by(|a, b| a.created_at.cmp(&b.created_at));
    all
}

/// Nhãn hiển thị ngắn của provider trên sơ đồ Agent map
pub fn provider_display_label(source: &str) -> String {
    match source {
        "claude-cli" => "Claude Code".to_string(),
        "codex" => "Codex".to_string(),
        super::OPENCODE_SOURCE => "OpenCode".to_string(),
        "agy" => "Antigravity".to_string(),
        other => other.to_string(),
    }
}

/// Dựng tóm tắt nút gốc của một conversation thành viên trên Agent map.
/// Giữ tối đa 50 bước gần nhất của riêng thành viên để payload gọn.
pub fn member_summary(
    sess: &ConversationSession,
    label: Option<String>,
    source_override: Option<String>,
    steps_override: Option<Vec<AgentStep>>,
    files_override: Option<Vec<String>>,
) -> MergedMemberSummary {
    let source = source_override.unwrap_or_else(|| sess.source.clone());
    let all_steps = steps_override.unwrap_or_else(|| sess.steps.clone());
    let steps = if all_steps.len() > 50 {
        all_steps[all_steps.len() - 50..].to_vec()
    } else {
        all_steps
    };
    let files_touched = files_override.unwrap_or_else(|| {
        let mut seen = HashSet::new();
        let mut paths = Vec::new();
        for f in &sess.files_touched {
            if !f.path.is_empty() && seen.insert(f.path.clone()) {
                paths.push(f.path.clone());
            }
        }
        paths
    });
    MergedMemberSummary {
        id: sess.id.clone(),
        label: label.unwrap_or_else(|| provider_display_label(&source)),
        source,
        status: sess.status.clone(),
        context_model: sess.context_model.clone(),
        context_tokens: sess.context_tokens,
        selected_model: sess.selected_model.clone(),
        steps,
        files_touched,
    }
}

/// Lấy các sub-agent được spawn thật của một thành viên (bỏ lane `Coordinator`),
/// gán `parent_id = member_id` cho các con trực tiếp để Agent map gắn đúng vào nút gốc của thành viên đó.
pub fn reparent_member_lanes(
    member_id: &str,
    member_source: &str,
    lanes: &[SubagentLane],
) -> Vec<SubagentLane> {
    lanes
        .iter()
        .filter(|lane| lane.spawned && lane.id != "Coordinator")
        .map(|lane| {
            let mut copy = lane.clone();
            if copy.parent_id.is_empty() || copy.parent_id == "Coordinator" {
                copy.parent_id = member_id.to_string();
            }
            copy.member_source = member_source.to_string();
            copy
        })
        .collect()
}

/// Gộp các conversation thành viên trong một chuỗi thành một `ConversationSession` thống nhất
/// (hàm thuần, có test). Giữ nguyên gốc `base` (root) ở vị trí đầu trong `merged_members`, mỗi
/// thành viên có tóm tắt riêng và các sub-agent con trực tiếp được gắn `parent_id` về id thành viên đó.
pub fn merge_thread_sessions(
    mut base: ConversationSession,
    mut loaded: Vec<(ConversationSession, bool)>,
    mapped_stream_running: bool,
) -> ConversationSession {
    if loaded.len() <= 1 {
        return base;
    }
    // Đặt root ở vị trí đầu tiên để nút chính luôn nằm trên cùng trong Agent map
    if let Some(pos) = loaded.iter().position(|(s, _)| s.id == base.id) {
        if pos > 0 {
            let root_entry = loaded.remove(pos);
            loaded.insert(0, root_entry);
        }
    }

    let mut updated = base.updated_at.clone();
    let mut active_model = String::new();
    let mut active_context_tokens: u64 = 0;
    let mut active_context_model = String::new();
    let mut active_status = String::new();
    let mut any_running = mapped_stream_running;
    let mut any_lanes_loaded = base.lanes_loaded;
    let mut parts = Vec::with_capacity(loaded.len());
    let mut merged_members = Vec::with_capacity(loaded.len());
    let mut merged_lanes = Vec::new();
    let mut merged_files = Vec::new();
    let mut merged_commands = Vec::new();
    let mut merged_plans = Vec::new();
    let mut seen_plans = HashSet::new();

    for (sess, is_active) in loaded {
        if sess.updated_at > updated {
            updated = sess.updated_at.clone();
        }
        if sess.status == "running" {
            any_running = true;
        }
        any_lanes_loaded |= sess.lanes_loaded;
        if is_active {
            if !sess.selected_model.is_empty() {
                active_model = sess.selected_model.clone();
            }
            if sess.context_tokens > 0 {
                active_context_tokens = sess.context_tokens;
                active_context_model = sess.context_model.clone();
            }
            active_status = sess.status.clone();
        }
        merged_members.push(member_summary(&sess, None, None, None, None));
        let member_lanes = reparent_member_lanes(&sess.id, &sess.source, &sess.subagent_lanes);
        if member_lanes.iter().any(|l| l.status == "running") {
            any_running = true;
        }
        merged_lanes.extend(member_lanes);
        merged_files.extend(sess.files_touched);
        merged_commands.extend(sess.commands_run);
        for plan in sess.pending_plans {
            if seen_plans.insert(plan.file_name.clone()) {
                merged_plans.push(plan);
            }
        }
        parts.push(sess.steps);
    }

    merged_files.sort_by(|a, b| b.timestamp.cmp(&a.timestamp));
    merged_commands.sort_by(|a, b| b.timestamp.cmp(&a.timestamp));

    base.steps = merge_steps(parts);
    base.updated_at = updated;
    base.subagent_lanes = merged_lanes;
    base.lanes_loaded = any_lanes_loaded;
    base.has_parallel_flow = !base.subagent_lanes.is_empty();
    base.merged_members = merged_members;
    base.files_touched = merged_files;
    base.commands_run = merged_commands;
    base.pending_plans = merged_plans;

    if any_running {
        base.status = "running".to_string();
        base.is_interrupted = false;
        base.interrupted_reason = None;
    } else if active_status == "completed" && base.status == "interrupted" {
        base.status = "completed".to_string();
        base.is_interrupted = false;
        base.interrupted_reason = None;
    }
    if !active_model.is_empty() {
        base.selected_model = active_model;
    }
    if active_context_tokens > 0 {
        base.context_tokens = active_context_tokens;
        if !active_context_model.is_empty() {
            base.context_model = active_context_model;
        }
    }
    base
}

pub(super) fn member_session(
    id: &str,
    streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ConversationSession> {
    scanner::get_single_session_with_streams(id, streams)
        .or_else(|| super::opencode_session::session(id, streams))
}

/// Chi tiết để hiển thị cho `id`. Nếu `id` thuộc chuỗi có nhiều thành viên thì trả về root với steps,
/// subagent lanes và danh sách thành viên gộp từ mọi thành viên; còn lại trả chi tiết của chính conversation đó.
pub fn session_view(
    id: &str,
    streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ConversationSession> {
    let root = root_of(id);
    let members = store::thread_members(&root);
    if members.len() <= 1 {
        return member_session(id, streams);
    }
    let mapped = root_streams(streams);
    let mapped_stream_running = mapped.get(&root).is_some_and(|s| s.is_running);
    // Đọc từng thành viên bằng `streams` gốc (chưa ánh xạ về root) để mỗi nút trên Agent map
    // phản ánh đúng trạng thái chạy và cây sub-agent của riêng thành viên đó.
    let base = member_session(&root, streams)?;
    let mut loaded = Vec::with_capacity(members.len());
    for m in &members {
        let Some(sess) = member_session(&m.conversation_id, streams) else {
            continue;
        };
        loaded.push((sess, m.is_active));
    }
    Some(merge_thread_sessions(base, loaded, mapped_stream_running))
}

/// Số bước tối đa đọc từ mỗi thành viên cho một trang chuỗi (một lần gọi `get_session_steps_page`).
const CHAIN_READ_PAGE: usize = 200;

/// Mốc thời gian của một bước: RFC 3339 (có múi giờ) hoặc `YYYY-MM-DDTHH:MM:SS[.f]` (coi là UTC).
/// Không đọc được thì coi là thời điểm đầu của thế giới, nên bước đó nằm ở đầu chuỗi và không chặn bước khác.
pub fn step_time(raw: &str) -> DateTime<Utc> {
    if let Ok(t) = DateTime::parse_from_rfc3339(raw) {
        return t.with_timezone(&Utc);
    }
    if let Ok(n) = NaiveDateTime::parse_from_str(raw, "%Y-%m-%dT%H:%M:%S%.f") {
        return n.and_utc();
    }
    DateTime::<Utc>::UNIX_EPOCH
}

/// Lấy các bước của MỘT conversation có thời điểm trước `before` (không có = mới nhất), đi lùi từ mới tới cũ
/// cho tới khi đủ `limit + 1` bước hoặc hết lịch sử. Trả về (bước kèm mốc thời gian, đã hết lịch sử chưa,
/// tổng số bước của conversation).
fn member_older_steps(
    conversation_id: &str,
    before: Option<DateTime<Utc>>,
    limit: usize,
) -> Option<(Vec<(DateTime<Utc>, AgentStep)>, bool, usize)> {
    let mut out: Vec<(DateTime<Utc>, AgentStep)> = Vec::new();
    let mut cursor: Option<usize> = None;
    let mut total = 0;
    let mut exhausted = false;
    let mut first = true;
    loop {
        let page = match scanner::get_session_steps_page(conversation_id, cursor, CHAIN_READ_PAGE) {
            Some(p) => p,
            None if first => return None,
            None => break,
        };
        first = false;
        total = page.total_steps;
        for step in page.steps {
            let t = step_time(&step.created_at);
            if before.map_or(true, |b| t < b) {
                out.push((t, step));
            }
        }
        if !page.has_more {
            exhausted = true;
            break;
        }
        if out.len() > limit {
            break;
        }
        // Không tiến được (chỉ số lặp lại): coi như đã hết để không lặp vô hạn
        if cursor.is_some_and(|c| page.earliest_step_index >= c) {
            exhausted = true;
            break;
        }
        cursor = Some(page.earliest_step_index);
    }
    Some((out, exhausted, total))
}

/// Chọn trang `limit` bước mới nhất trong tập ứng viên đã gộp (hàm thuần, có test).
/// Ranh giới trang là mốc của bước thứ `limit` tính từ cuối; mọi bước cùng mốc đó được giữ trong trang, nên
/// trang kế tiếp (lấy `thời điểm < mốc`) không bỏ sót bước nào cùng giây.
/// Trả về (các bước theo thứ tự thời gian tăng dần, còn lịch sử cũ hơn không).
pub fn select_latest_page(
    mut all: Vec<(DateTime<Utc>, AgentStep)>,
    exhausted_all: bool,
    limit: usize,
) -> (Vec<AgentStep>, bool) {
    // Sắp xếp ổn định: bước cùng mốc giữ thứ tự của từng thành viên
    all.sort_by(|a, b| a.0.cmp(&b.0));
    if all.len() > limit {
        let boundary = all[all.len() - limit].0;
        let has_older = all.iter().any(|(t, _)| *t < boundary);
        let page = all
            .into_iter()
            .filter(|(t, _)| *t >= boundary)
            .map(|(_, s)| s)
            .collect();
        (page, has_older || !exhausted_all)
    } else {
        (all.into_iter().map(|(_, s)| s).collect(), !exhausted_all)
    }
}

/// Trang bước của cả chuỗi `root`, gộp từ mọi thành viên theo thời gian, trước mốc `before`.
/// Đây là đường phân trang đúng cho chuỗi: `stepIndex` của các thành viên nằm trong các transcript khác nhau
/// nên không so sánh được với nhau; mốc thời gian thì so được.
pub fn chain_steps_page(
    root: &str,
    before: Option<DateTime<Utc>>,
    limit: usize,
) -> Option<SessionStepsPageResponse> {
    let members = store::thread_members(root);
    let ids: Vec<String> = if members.is_empty() {
        vec![root.to_string()]
    } else {
        members.into_iter().map(|m| m.conversation_id).collect()
    };
    let mut all = Vec::new();
    let mut exhausted_all = true;
    let mut total = 0;
    let mut found = 0;
    for cid in &ids {
        let Some((older, exhausted, count)) = member_older_steps(cid, before, limit) else {
            continue;
        };
        found += 1;
        exhausted_all &= exhausted;
        total += count;
        all.extend(older);
    }
    if found == 0 {
        return None;
    }
    let (steps, has_more) = select_latest_page(all, exhausted_all, limit);
    Some(SessionStepsPageResponse {
        session_id: root.to_string(),
        earliest_step_index: steps.first().map(|s| s.step_index).unwrap_or(0),
        steps,
        has_more,
        total_steps: total,
    })
}

/// Đường phân trang cho `GET /api/session/steps`. Conversation thuộc chuỗi nhiều thành viên dùng mốc thời gian
/// `before_at` (không có = trang mới nhất); conversation thường giữ phân trang theo `before_step`.
pub fn steps_page(
    id: &str,
    before_at: Option<&str>,
    before_step: Option<usize>,
    limit: usize,
) -> Option<SessionStepsPageResponse> {
    let root = root_of(id);
    if store::thread_members(&root).len() > 1 {
        return chain_steps_page(&root, before_at.map(step_time), limit);
    }
    scanner::get_session_steps_page(id, before_step, limit)
}

/// Dựng chuỗi từ các liên kết bàn giao (hàm thuần, có test).
/// Các liên kết nối nhau thành một nhóm. Root là thành viên tạo sớm nhất (conversation mà người dùng bắt
/// đầu). Thành viên đang hoạt động là đích của liên kết bàn giao gần nhất. Nhóm có thành viên chưa rõ
/// provider/thời điểm (conversation đã xóa) bị bỏ qua.
pub fn plan_threads(edges: &[Edge], info: &HashMap<String, ConvInfo>) -> Vec<ThreadPlan> {
    // Union-find đơn giản trên id conversation
    let mut parent: HashMap<String, String> = HashMap::new();
    fn find(parent: &mut HashMap<String, String>, x: &str) -> String {
        let mut cur = x.to_string();
        while let Some(p) = parent.get(&cur).cloned() {
            if p == cur {
                break;
            }
            cur = p;
        }
        cur
    }
    for e in edges {
        for id in [&e.src, &e.target] {
            parent.entry(id.clone()).or_insert_with(|| id.clone());
        }
        let a = find(&mut parent, &e.src);
        let b = find(&mut parent, &e.target);
        if a != b {
            parent.insert(b, a);
        }
    }

    let mut groups: BTreeMap<String, Vec<String>> = BTreeMap::new();
    let ids: Vec<String> = parent.keys().cloned().collect();
    for id in ids {
        let r = find(&mut parent, &id);
        groups.entry(r).or_default().push(id);
    }

    let mut plans = Vec::new();
    for (_, mut members) in groups {
        members.sort();
        // Bỏ nhóm có thành viên không đọc được thông tin
        if members.iter().any(|m| !info.contains_key(m)) {
            continue;
        }
        let root = members
            .iter()
            .min_by(|a, b| {
                info[*a]
                    .created_at
                    .cmp(&info[*b].created_at)
                    .then_with(|| a.cmp(b))
            })
            .cloned()
            .unwrap_or_default();
        let member_set: HashSet<&String> = members.iter().collect();
        let active = edges
            .iter()
            .filter(|e| member_set.contains(&e.target))
            // Liên kết ngược được tạo cùng lúc với liên kết xuôi: khi hòa thời điểm, mốc đồng bộ lớn hơn thắng
            .max_by(|a, b| {
                a.updated_at
                    .cmp(&b.updated_at)
                    .then(a.synced_step.cmp(&b.synced_step))
            })
            .map(|e| e.target.clone())
            .unwrap_or_else(|| root.clone());
        plans.push(ThreadPlan {
            members: members
                .iter()
                .map(|m| (m.clone(), info[m].provider.clone()))
                .collect(),
            root,
            active,
        });
    }
    plans
}

/// Dựng chuỗi từ `local_handoffs` nếu bảng `conversation_threads` còn trống (chạy khi khởi động).
/// Chạy trong `spawn_blocking`: đọc chi tiết các conversation trong liên kết.
pub fn backfill() {
    if store::thread_count() > 0 {
        return;
    }
    let edges: Vec<Edge> = store::all_local_handoffs()
        .into_iter()
        .map(|r| Edge {
            src: r.src_conversation_id,
            target: r.target_conversation_id,
            updated_at: r.updated_at,
            synced_step: r.src_synced_step,
        })
        .collect();
    if edges.is_empty() {
        return;
    }
    let ids: HashSet<&String> = edges.iter().flat_map(|e| [&e.src, &e.target]).collect();
    let mut info = HashMap::new();
    for id in ids {
        if let Some(s) = member_session(id, &HashMap::new()) {
            info.insert(
                id.clone(),
                ConvInfo {
                    created_at: s.created_at,
                    provider: s.source,
                },
            );
        }
    }
    for plan in plan_threads(&edges, &info) {
        for (cid, provider) in &plan.members {
            let created_at = info
                .get(cid)
                .map(|i| i.created_at.clone())
                .unwrap_or_default();
            store::thread_upsert_member(&ThreadMemberRow {
                conversation_id: cid.clone(),
                thread_id: plan.root.clone(),
                provider: provider.clone(),
                is_active: *cid == plan.active,
                created_at,
            });
        }
        tracing::info!(
            "[THREAD] dựng chuỗi {} với {} thành viên, đang hoạt động: {}",
            plan.root,
            plan.members.len(),
            plan.active
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn step(index: usize, created: &str) -> AgentStep {
        AgentStep {
            step_index: index,
            created_at: created.to_string(),
            ..Default::default()
        }
    }

    fn info(created: &str, provider: &str) -> ConvInfo {
        ConvInfo {
            created_at: created.to_string(),
            provider: provider.to_string(),
        }
    }

    fn edge(src: &str, target: &str, at: &str, synced: i64) -> Edge {
        Edge {
            src: src.to_string(),
            target: target.to_string(),
            updated_at: at.to_string(),
            synced_step: synced,
        }
    }

    #[test]
    fn root_is_the_oldest_member_and_active_is_latest_target() {
        // General (agy, cũ hơn) → Claude; sau đó đổi lại sang agy trên General
        let edges = vec![
            edge("general", "claude", "2026-12-18T18:37:14", 8),
            edge("claude", "general", "2026-12-18T18:37:14", -1),
        ];
        let mut infos = HashMap::new();
        infos.insert("general".to_string(), info("2026-12-18T15:00:00", "agy"));
        infos.insert(
            "claude".to_string(),
            info("2026-12-18T18:37:00", "claude-cli"),
        );
        let plans = plan_threads(&edges, &infos);
        assert_eq!(plans.len(), 1);
        assert_eq!(plans[0].root, "general");
        assert_eq!(plans[0].active, "claude");
        assert_eq!(
            plans[0].members,
            vec![
                ("claude".to_string(), "claude-cli".to_string()),
                ("general".to_string(), "agy".to_string())
            ]
        );
    }

    #[test]
    fn latest_handoff_decides_active_member() {
        // Đổi qua lại: lần gần nhất là sang agy, nên agy đang hoạt động
        let edges = vec![
            edge("a", "c", "2026-12-18T10:00:00", 3),
            edge("c", "a", "2026-12-18T11:00:00", 5),
        ];
        let mut infos = HashMap::new();
        infos.insert("a".to_string(), info("2026-12-18T09:00:00", "agy"));
        infos.insert("c".to_string(), info("2026-12-18T09:30:00", "claude-cli"));
        let plans = plan_threads(&edges, &infos);
        assert_eq!(plans[0].active, "a");
    }

    #[test]
    fn group_with_unknown_member_is_skipped_and_separate_groups_stay_apart() {
        let edges = vec![
            edge("a", "b", "2026-12-18T10:00:00", -1),
            edge("x", "y", "2026-12-18T10:00:00", -1),
        ];
        let mut infos = HashMap::new();
        infos.insert("a".to_string(), info("1", "agy"));
        infos.insert("b".to_string(), info("2", "claude-cli"));
        // x, y không có thông tin: bị bỏ, không ảnh hưởng nhóm a–b
        let plans = plan_threads(&edges, &infos);
        assert_eq!(plans.len(), 1);
        assert_eq!(plans[0].root, "a");
    }

    #[test]
    fn steps_are_interleaved_by_time() {
        let merged = merge_steps(vec![
            vec![
                step(1, "2026-12-18T10:00:00"),
                step(2, "2026-12-18T10:05:00"),
            ],
            vec![step(1, "2026-12-18T10:02:00")],
        ]);
        let order: Vec<&str> = merged.iter().map(|s| s.created_at.as_str()).collect();
        assert_eq!(
            order,
            vec![
                "2026-12-18T10:00:00",
                "2026-12-18T10:02:00",
                "2026-12-18T10:05:00"
            ]
        );
    }

    fn timed(created: &str, index: usize) -> (DateTime<Utc>, AgentStep) {
        let s = step(index, created);
        (step_time(created), s)
    }

    #[test]
    fn latest_page_takes_newest_across_members_in_time_order() {
        // Hai thành viên đan xen theo thời gian, chỉ số bước trùng nhau
        let all = vec![
            timed("2026-12-18T07:44:02", 45),
            timed("2026-12-18T19:13:17", 0),
            timed("2026-12-18T19:14:46", 1),
            timed("2026-12-18T19:20:02", 2),
        ];
        let (page, has_more) = select_latest_page(all, true, 2);
        let order: Vec<&str> = page.iter().map(|s| s.created_at.as_str()).collect();
        assert_eq!(order, vec!["2026-12-18T19:14:46", "2026-12-18T19:20:02"]);
        // Còn bước 07:44 và 19:13 ở trang sau
        assert!(has_more);
    }

    #[test]
    fn latest_page_keeps_all_steps_sharing_the_boundary_second() {
        // Ba bước cùng một giây đúng tại ranh giới: không được cắt đôi
        let all = vec![
            timed("2026-12-18T10:00:00", 1),
            timed("2026-12-18T10:05:00", 2),
            timed("2026-12-18T10:05:00", 3),
            timed("2026-12-18T10:05:00", 4),
        ];
        let (page, has_more) = select_latest_page(all, true, 2);
        assert_eq!(page.len(), 3);
        assert!(has_more);
        // Trang kế tiếp chỉ lấy bước trước mốc 10:05:00
        let cursor = step_time("2026-12-18T10:05:00");
        let older: Vec<(DateTime<Utc>, AgentStep)> = vec![timed("2026-12-18T10:00:00", 1)]
            .into_iter()
            .filter(|(t, _)| *t < cursor)
            .collect();
        let (rest, more) = select_latest_page(older, true, 2);
        assert_eq!(rest.len(), 1);
        assert!(!more);
    }

    #[test]
    fn latest_page_reports_no_more_when_everything_fits() {
        let all = vec![
            timed("2026-12-18T10:00:00", 0),
            timed("2026-12-18T10:01:00", 1),
        ];
        let (page, has_more) = select_latest_page(all.clone(), true, 5);
        assert_eq!(page.len(), 2);
        assert!(!has_more);
        // Chưa đọc hết thành viên thì vẫn còn lịch sử
        let (_, more_unread) = select_latest_page(all, false, 5);
        assert!(more_unread);
    }

    #[test]
    fn step_time_reads_both_timestamp_shapes() {
        assert_eq!(
            step_time("2026-12-18T07:41:01.998Z"),
            step_time("2026-12-18T07:41:01.998+00:00")
        );
        assert_eq!(
            step_time("2026-12-18T19:13:17"),
            step_time("2026-12-18T19:13:17.000")
        );
        assert_eq!(
            step_time("2026-12-18T19:13:17.263328751+00:00"),
            step_time("2026-12-18T19:13:17.263328751Z")
        );
        assert_eq!(step_time("khong-hop-le"), DateTime::<Utc>::UNIX_EPOCH);
    }

    #[test]
    fn member_streams_are_remapped_to_root_and_running_wins() {
        let mk = |cid: &str, running: bool| ChatTurnStreamState {
            conversation_id: cid.to_string(),
            is_running: running,
            ..Default::default()
        };
        let mut streams = HashMap::new();
        streams.insert("claude".to_string(), mk("claude", true));
        streams.insert("general".to_string(), mk("general", false));
        streams.insert("other".to_string(), mk("other", true));
        let mut roots = HashMap::new();
        roots.insert("claude".to_string(), "general".to_string());

        let out = map_streams_to_roots(&streams, &roots);
        // Lượt đang chạy của claude thay thế bản không chạy của general
        assert!(out["general"].is_running);
        assert_eq!(out["general"].conversation_id, "general");
        assert!(!out.contains_key("claude"));
        assert!(out["other"].is_running);
    }

    fn mk_lane(id: &str, name: &str, parent_id: &str, status: &str, spawned: bool) -> SubagentLane {
        SubagentLane {
            spawn_step_index: 0,
            spawned_at: String::new(),
            member_source: String::new(),
            is_delegated: false,
            task_id: String::new(),
            child_conversation_id: String::new(),
            assigned_model: String::new(),
            depth: 0,
            fallback_attempts: 0,
            summary: String::new(),
            error: String::new(),
            fallback_history: Vec::new(),
            id: id.to_string(),
            name: name.to_string(),
            role: String::new(),
            target_repo: String::new(),
            status: status.to_string(),
            current_phase: String::new(),
            current_step_index: 0,
            current_action_text: String::new(),
            current_tool_name: String::new(),
            prompt_brief: String::new(),
            steps: Vec::new(),
            progress: 0.0,
            files_modified: Vec::new(),
            last_updated: None,
            parent_id: parent_id.to_string(),
            spawned,
            ..Default::default()
        }
    }

    fn mk_session(
        id: &str,
        source: &str,
        status: &str,
        lanes: Vec<SubagentLane>,
    ) -> ConversationSession {
        ConversationSession {
            id: id.to_string(),
            title: "Phiên ghép".to_string(),
            created_at: "2026-12-20T10:00:00Z".to_string(),
            updated_at: "2026-12-20T10:10:00Z".to_string(),
            status: status.to_string(),
            current_phase: String::new(),
            steps: vec![step(1, "2026-12-20T10:01:00Z")],
            subagent_lanes: lanes,
            lanes_loaded: true,
            files_touched: Vec::new(),
            commands_run: Vec::new(),
            total_input_tokens: 0,
            total_output_tokens: 0,
            total_cache_tokens: 0,
            project_name: "muop-erp-server".to_string(),
            project_path: "/tmp/p".to_string(),
            is_simulated: false,
            pending_plans: Vec::new(),
            git_sync_status: None,
            is_interrupted: false,
            interrupted_reason: None,
            custom_agents: Vec::new(),
            available_agents: Vec::new(),
            has_parallel_flow: false,
            source: source.to_string(),
            context_tokens: 1000,
            context_model: if source == "claude-cli" {
                "claude-cli:claude-haiku-5-5".to_string()
            } else {
                "agy:gemini-4-hydrogen-high".to_string()
            },
            selected_model: String::new(),
            pinned: false,
            merged_members: Vec::new(),
        }
    }

    #[test]
    fn merge_thread_sessions_builds_parallel_members_and_reparents_subagents() {
        let claude = mk_session(
            "root-claude",
            "claude-cli",
            "completed",
            vec![
                mk_lane("c-sub-1", "Claude Sub", "", "completed", true),
                mk_lane("c-sub-2", "Claude Grandchild", "c-sub-1", "completed", true),
            ],
        );
        let agy = mk_session(
            "member-agy",
            "agy",
            "running",
            vec![
                mk_lane("Coordinator", "Coordinator", "", "running", true),
                mk_lane("a-sub-1", "erp-app-agent", "Coordinator", "running", true),
                mk_lane("a-sub-2", "nested-checker", "a-sub-1", "running", true),
                mk_lane("a-guess", "guessed", "Coordinator", "idle", false),
            ],
        );

        let merged =
            merge_thread_sessions(claude.clone(), vec![(agy, true), (claude, false)], true);

        // Root luôn đứng đầu trong merged_members, mỗi thành viên giữ đúng trạng thái riêng
        assert_eq!(merged.merged_members.len(), 2);
        assert_eq!(merged.merged_members[0].id, "root-claude");
        assert_eq!(merged.merged_members[0].status, "completed");
        assert_eq!(merged.merged_members[0].label, "Claude Code");
        assert_eq!(merged.merged_members[1].id, "member-agy");
        assert_eq!(merged.merged_members[1].status, "running");
        assert_eq!(merged.merged_members[1].label, "Antigravity");

        // Tổng thể session là running vì thành viên agy đang chạy
        assert_eq!(merged.status, "running");
        assert!(merged.lanes_loaded);

        // Không còn lane Coordinator thừa hay lane suy đoán (spawned=false); con trực tiếp gắn vào id thành viên, cháu giữ cha cũ
        let by_id: HashMap<&str, &SubagentLane> = merged
            .subagent_lanes
            .iter()
            .map(|l| (l.id.as_str(), l))
            .collect();
        assert_eq!(by_id.len(), 4);
        assert_eq!(by_id["c-sub-1"].parent_id, "root-claude");
        assert_eq!(by_id["c-sub-2"].parent_id, "c-sub-1");
        assert_eq!(by_id["a-sub-1"].parent_id, "member-agy");
        assert_eq!(by_id["a-sub-2"].parent_id, "a-sub-1");
    }

    #[test]
    fn merge_thread_sessions_stays_running_while_member_subagent_is_running() {
        let claude = mk_session("root-claude", "claude-cli", "completed", Vec::new());
        // Coordinator agy đã IDLE (completed) nhưng subagent của nó vẫn đang chạy
        let agy = mk_session(
            "member-agy",
            "agy",
            "completed",
            vec![mk_lane(
                "a-sub-1",
                "erp-go-agent",
                "Coordinator",
                "running",
                true,
            )],
        );
        let merged =
            merge_thread_sessions(claude.clone(), vec![(claude, false), (agy, true)], false);
        assert_eq!(merged.status, "running");
        assert!(!merged.is_interrupted);
    }

    #[test]
    fn same_provider_sandbox_chain_keeps_root_and_tracks_latest_active_member() {
        // Claude Main -> Claude sandbox 1 -> Claude sandbox 2 trong cùng chuỗi
        let edges = vec![
            edge("c-main", "c-sb1", "2026-12-28T10:00:00", 4),
            edge("c-sb1", "c-main", "2026-12-28T10:00:00", -1),
            edge("c-sb1", "c-sb2", "2026-12-28T11:00:00", 9),
            edge("c-sb2", "c-sb1", "2026-12-28T11:00:00", -1),
        ];
        let mut infos = HashMap::new();
        infos.insert(
            "c-main".to_string(),
            info("2026-12-28T09:00:00", "claude-cli"),
        );
        infos.insert(
            "c-sb1".to_string(),
            info("2026-12-28T10:00:00", "claude-cli"),
        );
        infos.insert(
            "c-sb2".to_string(),
            info("2026-12-28T11:00:00", "claude-cli"),
        );

        let plans = plan_threads(&edges, &infos);
        assert_eq!(plans.len(), 1);
        assert_eq!(plans[0].root, "c-main");
        assert_eq!(plans[0].active, "c-sb2");
        assert_eq!(plans[0].members.len(), 3);

        // Codex Main + Codex sandbox gộp đúng nhãn và trạng thái
        let codex_main = mk_session("x-main", "codex", "completed", Vec::new());
        let codex_sb = mk_session("x-sb", "codex", "running", Vec::new());
        let merged = merge_thread_sessions(
            codex_main.clone(),
            vec![(codex_sb, true), (codex_main, false)],
            true,
        );
        assert_eq!(merged.merged_members.len(), 2);
        assert_eq!(merged.merged_members[0].id, "x-main");
        assert_eq!(merged.merged_members[0].label, "Codex");
        assert_eq!(merged.merged_members[1].id, "x-sb");
        assert_eq!(merged.merged_members[1].label, "Codex");
        assert_eq!(merged.status, "running");
    }
}
