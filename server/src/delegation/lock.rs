//! Khóa tin nhắn người dùng khi kế hoạch PM của chuỗi conversation đang chạy.
//!
//! PM Mode chạy theo vòng lặp sự kiện (mục 8.22): tin người dùng chen vào conversation điều phối giữa
//! chừng làm rối vòng lặp. Khi kế hoạch của root đang `approved`/`executing`/`verifying`/`needs_fix`,
//! `chat::handoff::send_routed_attempt` từ chối tin người dùng với lỗi tiếng Việt (`pmLocked: true`).
//! Không khóa: duyệt/từ chối/hủy kế hoạch, dừng lượt, trả lời câu hỏi đang chờ (endpoint riêng hoặc
//! tin `Trả lời câu hỏi:` khi có câu hỏi chờ), lượt đánh thức PM, lượt tự gửi lại.
//!
//! Worker con của kế hoạch (conversation con trong `delegated_tasks`) không thuộc chuỗi của root và
//! không gửi qua `send_routed`, nên không bị khóa.

use crate::chat::thread;
use crate::infra::store;
use crate::models::{PmPlanDto, PmPlanTaskDto};
use serde::{Deserialize, Serialize};

/// Phần đầu của thông báo lỗi khi bị khóa (dùng để nhận biết lỗi khóa ở lớp phản hồi)
pub const LOCK_ERROR_PREFIX: &str = "Kế hoạch PM đang chạy";
/// Mã lỗi ổn định cho client (`errorCode`)
pub const LOCK_ERROR_CODE: &str = "pmLocked";

/// Tiền tố mã tin nhắn của lượt hệ thống PM (không phải người dùng)
const EXEMPT_PREFIXES: [&str; 2] = ["pm-event:", "pm-coordinator:"];
/// Tiền tố mã tin của lượt bàn giao (`chat::handoff::CLIENT_PREFIX`)
const HANDOFF_PREFIX: &str = "handoff:";

/// Trạng thái khóa của một conversation (theo kế hoạch đang chạy của root chuỗi)
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PmLock {
    pub plan_id: String,
    pub status: String,
    /// Số task của kế hoạch (không tính task đã bị thay thế)
    pub total: usize,
    /// Task đã xong (`completed`) hoặc đã bỏ qua (`skipped`)
    pub completed: usize,
    /// Task đang chạy
    pub running: usize,
}

/// Trạng thái kế hoạch làm khung chat bị khóa
pub fn is_locking_status(status: &str) -> bool {
    matches!(status, "approved" | "executing" | "verifying" | "needs_fix")
}

/// Tin không bị khóa: lượt tự gửi lại (`attempt > 0`) và lượt hệ thống PM (mã `pm-event:` hoặc
/// `pm-coordinator:`, kể cả khi có tiền tố `handoff:`)
pub fn is_exempt(client_message_id: Option<&str>, attempt: u32) -> bool {
    if attempt > 0 {
        return true;
    }
    let id = client_message_id.map(str::trim).unwrap_or("");
    let id = id.strip_prefix(HANDOFF_PREFIX).unwrap_or(id);
    EXEMPT_PREFIXES.iter().any(|p| id.starts_with(p))
}

fn counts(tasks: &[PmPlanTaskDto]) -> (usize, usize, usize) {
    let total = tasks.iter().filter(|t| t.status != "superseded").count();
    let completed = tasks
        .iter()
        .filter(|t| matches!(t.status.as_str(), "completed" | "skipped"))
        .count();
    let running = tasks.iter().filter(|t| t.status == "running").count();
    (total, completed, running)
}

/// Dựng `PmLock` từ danh sách kế hoạch của root (mới nhất trước); `None` nếu không có kế hoạch khóa
pub fn lock_from_plans(plans: &[PmPlanDto]) -> Option<PmLock> {
    let plan = plans.iter().find(|p| is_locking_status(&p.status))?;
    let (total, completed, running) = counts(&plan.tasks);
    Some(PmLock {
        plan_id: plan.plan_id.clone(),
        status: plan.status.clone(),
        total,
        completed,
        running,
    })
}

/// Khóa hiện tại của conversation: dùng root của chuỗi, nên thành viên chuỗi bàn giao dùng chung khóa.
/// Gọi đồng bộ (đọc SQLite), nơi async phải bọc `spawn_blocking`.
pub fn pm_lock_for(conversation_id: &str) -> Option<PmLock> {
    let cid = conversation_id.trim();
    if cid.is_empty() {
        return None;
    }
    let root = thread::root_of(cid);
    lock_from_plans(&store::list_pm_plans_for_root(&root))
}

/// Thông báo lỗi tiếng Việt khi gửi tin bị khóa
pub fn lock_error(lock: &PmLock) -> String {
    format!(
        "{LOCK_ERROR_PREFIX} (Hoàn thành {}/{}). Khung chat bị khóa; dùng Đổi điều phối viên hoặc Hủy kế hoạch.",
        lock.completed, lock.total
    )
}

/// `true` nếu `error` là lỗi do khóa PM
pub fn is_lock_error(error: &str) -> bool {
    error.starts_with(LOCK_ERROR_PREFIX)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::infra::store::ThreadMemberRow;
    use uuid::Uuid;

    fn task(id: &str, status: &str) -> PmPlanTaskDto {
        serde_json::from_value(serde_json::json!({
            "id": id, "title": id, "role": "backend", "prompt": "p", "status": status,
        }))
        .unwrap()
    }

    fn plan(root: &str, status: &str, tasks: Vec<PmPlanTaskDto>) -> PmPlanDto {
        let now = chrono::Utc::now().to_rfc3339();
        PmPlanDto {
            plan_id: format!("lock-plan-{}", Uuid::new_v4()),
            root_conversation_id: root.to_string(),
            parent_conversation_id: root.to_string(),
            project_path: String::new(),
            goal: "g".into(),
            assumptions: vec![],
            verification_steps: vec![],
            status: status.to_string(),
            auto_approved: false,
            reject_reason: String::new(),
            tasks,
            verify_round: 0,
            revision: 0,
            revision_requested: false,
            decision_deadline_at: None,
            created_at: now.clone(),
            updated_at: now,
        }
    }

    /// Dọn kế hoạch thử khi test kết thúc (kể cả khi assert lỗi)
    struct Cleanup(Vec<String>);
    impl Drop for Cleanup {
        fn drop(&mut self) {
            for id in &self.0 {
                let _ = store::delete_pm_data_for_root(id, &[]);
                let _ = store::thread_delete(id);
            }
        }
    }

    #[test]
    fn locking_statuses() {
        for s in ["approved", "executing", "verifying", "needs_fix"] {
            assert!(is_locking_status(s), "{s} phải khóa");
        }
        for s in [
            "pending_approval",
            "completed",
            "cancelled",
            "rejected",
            "unresolved",
            "",
        ] {
            assert!(!is_locking_status(s), "{s} không được khóa");
        }
    }

    #[test]
    fn exempt_by_client_id_and_attempt() {
        assert!(is_exempt(Some("pm-event:cha:6"), 0));
        assert!(is_exempt(Some("pm-coordinator:cha:1"), 0));
        assert!(is_exempt(Some("handoff:pm-event:cha:6"), 0));
        assert!(is_exempt(Some("  pm-event:x "), 0));
        assert!(is_exempt(Some("web-1"), 1));
        assert!(is_exempt(None, 2));
        assert!(!is_exempt(Some("web-1"), 0));
        assert!(!is_exempt(Some("handoff:web-1"), 0));
        assert!(!is_exempt(None, 0));
    }

    #[test]
    fn counts_ignore_superseded_and_include_skipped() {
        let tasks = vec![
            task("a", "completed"),
            task("b", "skipped"),
            task("c", "running"),
            task("d", "superseded"),
            task("e", "planned"),
        ];
        assert_eq!(counts(&tasks), (4, 2, 1));
    }

    #[test]
    fn lock_from_plans_picks_first_locking_plan() {
        let plans = vec![
            plan("r", "completed", vec![task("a", "completed")]),
            plan(
                "r",
                "executing",
                vec![task("a", "completed"), task("b", "running")],
            ),
        ];
        let lock = lock_from_plans(&plans).expect("khóa");
        assert_eq!(lock.status, "executing");
        assert_eq!((lock.total, lock.completed, lock.running), (2, 1, 1));
        assert!(lock_from_plans(&plans[..1]).is_none());
        assert!(lock_from_plans(&[]).is_none());
        let msg = lock_error(&lock);
        assert!(msg.contains("Hoàn thành 1/2"));
        assert!(is_lock_error(&msg));
        assert!(!is_lock_error("Nội dung tin nhắn trống"));
    }

    #[test]
    fn lock_follows_plan_status_in_store() {
        let root = format!("lock-root-{}", Uuid::new_v4());
        let _cleanup = Cleanup(vec![root.clone()]);
        assert!(pm_lock_for(&root).is_none());
        assert!(pm_lock_for("").is_none());

        let mut p = plan(&root, "pending_approval", vec![task("a", "planned")]);
        assert!(store::upsert_pm_plan(&p, None, &[]));
        assert!(pm_lock_for(&root).is_none(), "chờ duyệt không khóa");

        for status in ["executing", "verifying", "needs_fix", "approved"] {
            p.status = status.to_string();
            assert!(store::upsert_pm_plan(&p, None, &[]));
            let lock = pm_lock_for(&root).unwrap_or_else(|| panic!("{status} phải khóa"));
            assert_eq!(lock.plan_id, p.plan_id);
            assert_eq!(lock.status, status);
            assert_eq!(lock.total, 1);
        }
        for status in ["completed", "cancelled", "rejected", "unresolved"] {
            p.status = status.to_string();
            assert!(store::upsert_pm_plan(&p, None, &[]));
            assert!(pm_lock_for(&root).is_none(), "{status} không khóa");
        }
    }

    #[test]
    fn chain_member_uses_root_lock_and_worker_child_is_free() {
        let root = format!("lock-root-{}", Uuid::new_v4());
        let member = format!("lock-member-{}", Uuid::new_v4());
        let worker = format!("lock-worker-{}", Uuid::new_v4());
        let _cleanup = Cleanup(vec![root.clone()]);
        let now = chrono::Utc::now().to_rfc3339();
        let rows = [(&root, "claude-cli", true), (&member, "agy", false)];
        for (cid, provider, active) in rows {
            assert!(store::thread_upsert_member(&ThreadMemberRow {
                thread_id: root.clone(),
                conversation_id: cid.clone(),
                provider: provider.to_string(),
                is_active: active,
                created_at: now.clone(),
            }));
        }
        let p = plan(&root, "executing", vec![task("a", "running")]);
        assert!(store::upsert_pm_plan(&p, None, &[]));

        assert_eq!(
            pm_lock_for(&root).map(|l| l.plan_id),
            Some(p.plan_id.clone())
        );
        assert_eq!(
            pm_lock_for(&member).map(|l| l.plan_id),
            Some(p.plan_id.clone()),
            "thành viên chuỗi dùng khóa của root"
        );
        assert!(
            pm_lock_for(&worker).is_none(),
            "worker con không thuộc chuỗi của root"
        );
    }
}
