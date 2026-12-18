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
use crate::models::{AgentStep, ChatTurnStreamState, ConversationSession};
use crate::scanner;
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
        Some(existing) if existing.is_running && !value.is_running => {}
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

/// Chi tiết để hiển thị cho `id`. Nếu `id` thuộc chuỗi có nhiều thành viên thì trả về root với steps
/// gộp từ mọi thành viên; còn lại trả chi tiết của chính conversation đó.
pub fn session_view(
    id: &str,
    streams: &HashMap<String, ChatTurnStreamState>,
) -> Option<ConversationSession> {
    let root = root_of(id);
    let members = store::thread_members(&root);
    if members.len() <= 1 {
        return scanner::get_single_session_with_streams(id, streams);
    }
    let mapped = root_streams(streams);
    let mut base = scanner::get_single_session_with_streams(&root, &mapped)?;
    let mut updated = base.updated_at.clone();
    let mut active_model = String::new();
    let mut parts = Vec::with_capacity(members.len());
    for m in &members {
        let Some(sess) = scanner::get_single_session_with_streams(&m.conversation_id, streams)
        else {
            continue;
        };
        if sess.updated_at > updated {
            updated = sess.updated_at.clone();
        }
        if m.is_active {
            active_model = sess.selected_model.clone();
        }
        parts.push(sess.steps);
    }
    base.steps = merge_steps(parts);
    base.updated_at = updated;
    if !active_model.is_empty() {
        base.selected_model = active_model;
    }
    Some(base)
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
        if let Some(s) = scanner::get_single_session_with_streams(id, &HashMap::new()) {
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
        infos.insert("claude".to_string(), info("2026-12-18T18:37:00", "claude-cli"));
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
            vec![step(1, "2026-12-18T10:00:00"), step(2, "2026-12-18T10:05:00")],
            vec![step(1, "2026-12-18T10:02:00")],
        ]);
        let order: Vec<&str> = merged.iter().map(|s| s.created_at.as_str()).collect();
        assert_eq!(
            order,
            vec!["2026-12-18T10:00:00", "2026-12-18T10:02:00", "2026-12-18T10:05:00"]
        );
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
}
