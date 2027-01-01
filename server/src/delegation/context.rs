//! Sinh ngữ cảnh delta PM Mode (`<muop-pm-context>...</muop-pm-context>`) để model
//! hiểu vai trò Project Manager, bảng model theo priority, hạn mức `maxDepth` / `maxSubagents`
//! và các MCP tool `delegate_*` (gọi qua API của `muop-agent`).
//! Tách và giữ lại khối này khi ẩn khỏi bong bóng chat người dùng.

use super::quota_guard::CeilingView;
use crate::models::{DelegationModelRule, DelegationSettings};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::hash_map::DefaultHasher;
use std::collections::HashMap;
use std::hash::{Hash, Hasher};

pub const PM_TAG_OPEN: &str = "<muop-pm-context";
pub const PM_TAG_CLOSE: &str = "</muop-pm-context>";
const PM_PROTOCOL: u8 = 11;
pub(super) const PM_EVENT_OPEN: &str = "<muop-pm-event ";
pub(super) const PM_EVENT_CLOSE: &str = "</muop-pm-event>";

pub(super) fn pm_event_instruction(to_seq: &str) -> String {
    format!("Đây là sự kiện hệ thống, không phải người dùng. Xử lý rồi gọi pm_next_event (afterSeq={to_seq}) để tiếp tục vòng lặp.")
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PmSnapshot {
    #[serde(default)]
    pub protocol: u8,
    pub depth: u8,
    pub max_depth: u8,
    pub used_subagents: u32,
    pub max_subagents: u32,
    pub running_subagents: u32,
    pub max_concurrent_total: u32,
    #[serde(default)]
    pub auto_approve_plan: bool,
    pub models_summary: Vec<String>,
    #[serde(default)]
    pub complexity_summary: Vec<String>,
    pub project_path: String,
    pub root_conversation_id: String,
    pub parent_conversation_id: String,
}

impl PmSnapshot {
    /// Bản không có ngưỡng quota 5h còn lại tối thiểu (dùng trong kiểm thử; đường chạy thật dùng `build_with_guard`).
    #[cfg_attr(not(test), allow(dead_code))]
    #[allow(clippy::too_many_arguments)]
    pub fn build(
        settings: &DelegationSettings,
        root_conversation_id: &str,
        parent_conversation_id: &str,
        project_path: &str,
        depth: u8,
        used_subagents: u32,
        running_subagents: u32,
        running_by_model: &HashMap<String, u32>,
        quota_pct_by_model: &HashMap<String, u8>,
    ) -> Self {
        Self::build_with_guard(
            settings,
            root_conversation_id,
            parent_conversation_id,
            project_path,
            depth,
            used_subagents,
            running_subagents,
            running_by_model,
            quota_pct_by_model,
            &CeilingView::default(),
        )
    }

    /// Như `build`, kèm ngưỡng quota 5h còn lại tối thiểu của điều phối viên: dòng model bị chặn ghi lý do trong bảng priority.
    #[allow(clippy::too_many_arguments)]
    pub fn build_with_guard(
        settings: &DelegationSettings,
        root_conversation_id: &str,
        parent_conversation_id: &str,
        project_path: &str,
        depth: u8,
        used_subagents: u32,
        running_subagents: u32,
        running_by_model: &HashMap<String, u32>,
        quota_pct_by_model: &HashMap<String, u8>,
        guard: &CeilingView,
    ) -> Self {
        let models_summary = settings
            .models
            .iter()
            .enumerate()
            .filter(|(_, r)| r.enabled)
            .map(|(i, r)| format_model_line(i + 1, r, running_by_model, quota_pct_by_model, guard))
            .collect();
        let complexity_summary = ["large", "medium", "small"]
            .into_iter()
            .filter_map(|tier| {
                let model = settings.complexity_models.get(tier)?.trim();
                if model.is_empty() {
                    return None;
                }
                let label = match tier {
                    "large" => "Khó (large)",
                    "medium" => "Vừa (medium)",
                    _ => "Dễ (small)",
                };
                Some(format!("- {label}: `{model}`"))
            })
            .collect();
        Self {
            protocol: PM_PROTOCOL,
            depth,
            max_depth: settings.max_depth,
            used_subagents,
            max_subagents: settings.max_subagents,
            running_subagents,
            max_concurrent_total: settings.max_concurrent_total,
            auto_approve_plan: settings.auto_approve_plan,
            models_summary,
            complexity_summary,
            project_path: project_path.to_string(),
            root_conversation_id: root_conversation_id.to_string(),
            parent_conversation_id: parent_conversation_id.to_string(),
        }
    }

    pub fn hash_hex(&self) -> String {
        let json = serde_json::to_string(self).unwrap_or_default();
        let mut h = DefaultHasher::new();
        json.hash(&mut h);
        format!("{:016x}", h.finish())
    }
}

fn format_model_line(
    rank: usize,
    r: &DelegationModelRule,
    running_by_model: &HashMap<String, u32>,
    quota_pct_by_model: &HashMap<String, u8>,
    guard: &CeilingView,
) -> String {
    let running = running_by_model.get(&r.model).copied().unwrap_or(0);
    let quota = quota_pct_by_model
        .get(&r.model)
        .map(|p| format!("{p}%"))
        .unwrap_or_else(|| "n/a".to_string());
    let hint = if r.role_hint.trim().is_empty() {
        "general"
    } else {
        r.role_hint.trim()
    };
    let wave_col = if r.complexities.is_empty() {
        "all".to_string()
    } else {
        r.complexities.join(", ")
    };
    let status = if running >= r.max_concurrent.max(1) {
        format!("Bận ({running}/{})", r.max_concurrent.max(1))
    } else if let Some(hit) = guard.hit(&r.model) {
        hit.table_status()
    } else if let Some(min_q) = r.skip_when_quota_below_pct {
        if let Some(cur_q) = quota_pct_by_model.get(&r.model).copied() {
            if cur_q < min_q {
                format!("Bỏ qua (quota {cur_q}% < {min_q}%)")
            } else {
                format!("Sẵn sàng (quota {quota})")
            }
        } else {
            format!("Sẵn sàng (quota {quota})")
        }
    } else {
        format!("Sẵn sàng (quota {quota})")
    };
    format!(
        "| {rank} | `{}` | `{hint}` | `{wave_col}` | {status} | {}/{} |",
        r.model,
        running,
        r.max_concurrent.max(1)
    )
}

pub fn render_pm_context(
    snap: &PmSnapshot,
    previous_json: Option<&str>,
    previous_provider: &str,
    current_provider: &str,
) -> (String, String, String) {
    let snap_json = serde_json::to_string(snap).unwrap_or_default();
    let hash = snap.hash_hex();
    let prev: Option<PmSnapshot> = previous_json.and_then(|raw| serde_json::from_str(raw).ok());
    let need_full = prev.as_ref().is_none_or(|p| p.protocol < PM_PROTOCOL)
        || (!previous_provider.is_empty() && previous_provider != current_provider);

    if snap.depth >= snap.max_depth {
        let leaf = format!(
            "<muop-pm-context version=\"1\" mode=\"leaf\">\n\
Bạn là **worker cấp lá** (`depth={}/{}`, `rootConversationId={}`). Hãy trực tiếp hoàn thành công việc được giao, **không** gọi công cụ `delegate_start` để giao việc thêm.\n\
</muop-pm-context>\n\n",
            snap.depth, snap.max_depth, snap.root_conversation_id
        );
        return (leaf, hash, snap_json);
    }

    let remaining = snap.max_subagents.saturating_sub(snap.used_subagents);
    let approval_mode_label = if snap.auto_approve_plan {
        "TỰ ĐỘNG DUYỆT & CHẠY (autoApprovePlan=true)"
    } else {
        "CHỜ NGƯỜI DÙNG DUYỆT (autoApprovePlan=false)"
    };
    if need_full {
        let table_rows = if snap.models_summary.is_empty() {
            "| - | *(chưa cấu hình model ưu tiên)* | - | - | - |".to_string()
        } else {
            snap.models_summary.join("\n")
        };
        let complexity_block = if snap.complexity_summary.is_empty() {
            String::new()
        } else {
            format!(
                "\n## Ưu tiên model theo độ khó Wave (dùng để TỰ CHỌN `model` cho từng task)\n{}\n",
                snap.complexity_summary.join("\n")
            )
        };
        let block = format!(
            "<muop-pm-context version=\"{PM_PROTOCOL}\" mode=\"full\">\n\
Bạn đang ở chế độ **Project Manager (PM)** trong `muop-agent`.\n\
\n\
## Ngữ cảnh phiên hiện tại\n\
- `rootConversationId`: `{}`\n\
- `parentConversationId`: `{}`\n\
- `projectPath`: `{}`\n\
- Độ sâu hiện tại: `depth = {}` / `maxDepth = {}`\n\
- Slot sub-agent trong cây: đang giữ `{}` / `{}` (còn trống `{}`; sub-agent xong, lỗi hoặc bị hủy sẽ trả slot ngay; tối đa `{}` chạy cùng lúc, đang chạy `{}`)\n\
- Chế độ duyệt kế hoạch: **{approval_mode_label}**\n\
\n\
## Bảng model & thứ tự ưu tiên giao việc (Priority)\n\
| # | Model ID | Vai trò gợi ý | Độ khó Wave | Trạng thái | Đang chạy/Tối đa |\n\
|---|---|---|---|---|---|\n\
{table_rows}\n\
{complexity_block}\n\
## KHUNG PHÂN RÃ CÔNG VIỆC BẮT BUỘC (để app vẽ Sơ đồ PM chính xác)\n\
Trước khi giao bất kỳ sub-agent nào, hãy **luôn gọi MCP tool `delegate_submit_plan`** với cấu trúc JSON chính xác sau:\n\
```json\n\
{{\n\
  \"parentConversationId\": \"{}\",\n\
  \"projectPath\": \"{}\",\n\
  \"goal\": \"Mục tiêu tổng thể ngắn gọn (1 câu)\",\n\
  \"assumptions\": [\"Giả định nếu có\"],\n\
  \"verificationSteps\": [\"Lệnh test/analyze/check cụ thể bạn sẽ chạy sau khi các task xong\"],\n\
  \"tasks\": [\n\
    {{\n\
      \"id\": \"T1\",\n\
      \"title\": \"Tên việc ngắn gọn (3-6 từ, hiện trên node map)\",\n\
      \"role\": \"backend | frontend | database | test | review | docs | worker\",\n\
      \"preferredRoleHint\": \"Khớp cột Vai trò gợi ý trong bảng Priority\",\n\
      \"model\": \"BẮT BUỘC: Model ID đầy đủ do bạn tự chọn từ bảng Priority (cân nhắc độ khó + delegate_quota); để trống sẽ bị từ chối\",\n\
      \"scopeFiles\": [\"duong/dan/file1.py\", \"duong/dan/file2.py\"],\n\
      \"dependsOn\": [],\n\
      \"prompt\": \"Hướng dẫn đầy đủ, tự chứa để worker làm độc lập không cần hỏi lại\",\n\
      \"acceptanceCriteria\": [\"Tiêu chí kiểm chứng được 1\", \"Tiêu chí 2\"],\n\
      \"estimatedComplexity\": \"small | medium | large\"\n\
    }}\n\
  ]\n\
}}\n\
```\n\
**Quy tắc phân rã nghiêm ngặt:**\n\
- Kế hoạch có thể nhiều task hơn số slot: server chạy theo `dependsOn` và chỉ giữ tối đa `{remaining}` task chạy cùng lúc, slot được trả khi task xong (tối đa 100 task mỗi kế hoạch).\n\
- Hai task chạy cùng wave (không phụ thuộc nhau qua `dependsOn`) **không được sửa chung file** trong `scopeFiles`.\n\
- `id` ngắn gọn (`T1`, `T2`, `T3`…), duy nhất; `dependsOn` chỉ trỏ tới `id` có thật và **không tạo vòng lặp**.\n\
- Mọi task phải có `scopeFiles`, `prompt` đầy đủ và `acceptanceCriteria` kiểm tra được.\n\
\n\
## Công cụ MCP `muop-agent`\n\
1. `delegate_submit_plan` (submit_plan): gửi bản phân rã theo khung trên. Server chạy các task đã duyệt theo `dependsOn`.\n\
2. `pm_next_event`: nhận lô sự kiện tiếp theo theo `parentConversationId` và `afterSeq`.\n\
3. `delegate_reply`: tiếp tục task đã có bằng `taskId` và `prompt`. Có thể chọn `model` khác.\n\
4. `pm_add_task`: bổ sung task vào kế hoạch. Đặt `replaces` khi thay task cũ.\n\
5. `pm_skip_task`: bỏ qua task trong kế hoạch. `delegate_cancel`: dừng task đã giao.\n\
6. `pm_report_verification`: báo kết quả kiểm chứng của `planId` với `verdict: pass | fail`, ghi chú và các task chưa đạt khi có.\n\
7. `delegate_quota`: chỉ đọc, trả điều phối viên, mức quota 5h còn lại tối thiểu, quota 5h/tuần còn lại và số task đang chạy của từng CLI, model khả dụng kèm lý do.\n\
8. `delegate_plan_status` / `delegate_list_models`: tra cứu bổ sung. `delegate_start` / `delegate_status` / `delegate_wait` chỉ dùng khi giao lẻ ngoài kế hoạch.\n\
9. `pm_edit_plan`: sửa kế hoạch ĐANG CHỜ DUYỆT (`pending_approval`) theo `planId`, các trường cần đổi và `replies` trả lời từng ghi chú đang mở. Dùng khi nhận `plan_revision_requested`, hoặc khi tự thấy cần chỉnh plan chưa duyệt.\n\
10. `pm_edit_task`: sửa MỘT task CHƯA khởi chạy (`planned`) theo `planId` + `task` (`id` và các trường cần đổi: `model`, `title`, `role`, `prompt`, `scopeFiles`, `dependsOn`, `acceptanceCriteria`, `estimatedComplexity`), dùng được cả khi kế hoạch đang chạy. Dùng sau mỗi `task_completed` để rà lại các task còn chờ.\n\
\n\
## Quota và cân bằng tải giữa các CLI\n\
- Gọi `delegate_quota` (với `parentConversationId` của bạn) TRƯỚC khi nộp kế hoạch bằng `delegate_submit_plan`, trước `pm_add_task` hoặc `delegate_reply` có đổi model, và trước khi xử lý `task_failed` / `decision_required` (bắt buộc khi `failureKind` là `rate_limit`).\n\
- Quota chỉ là CỔNG CHẶN, không phải bảng xếp hạng. Chọn model theo vai trò và độ khó trước. Trong các model phù hợp, ưu tiên CLI đang chạy ít task nhất và KHÔNG phải CLI của điều phối viên. KHÔNG dồn việc vào một CLI chỉ vì CLI đó còn nhiều quota; các wave chạy song song nên rải ra nhiều CLI.\n\
- Giữ quota cho điều phối viên: khi mức quota 5h còn lại tối thiểu > 0, server chặn model cùng CLI với điều phối viên nếu quota 5h còn lại thấp hơn mức tối thiểu này (dòng bảng Priority ghi `Bỏ qua`). Đừng cố ép model đó.\n\
- Task lỗi `rate_limit`: đổi sang CLI KHÁC còn dư bằng `pm_add_task` với `replaces`. Không resume cùng CLI vừa hết, không chọn lại model cùng nhóm quota đã hết (xem `quotaHint` và `suggestedModels` của `task_failed`).\n\
- Task lỗi `quota_ceiling`: task CHƯA khởi chạy (không có worker, không dùng `delegate_reply`). Gọi `delegate_quota`, rồi dùng `pm_add_task` với `replaces` và model của CLI KHÁC (xem `quotaHint` và `suggestedModels`), hoặc `pm_skip_task`, hoặc chờ quota hồi / người dùng hạ mức tối thiểu; không ép model cùng CLI.\n\
- Task lỗi `test_failed` (task tester báo lỗi, payload có `recommendations` và `fixHint`): đọc `issues`/`recommendations`, tự tạo worker sửa lỗi bằng `pm_add_task` (role `coder`, `scopeFiles` theo khuyến nghị, chọn CLI bằng `delegate_quota`), rồi giao lại việc kiểm tra bằng `pm_add_task` (tester mới, `dependsOn` là task sửa lỗi, `replaces` là tester lỗi) hoặc `delegate_reply`; không tự sửa mã sản xuất trong lượt PM; số vòng bị giới hạn bởi `maxTaskRetries`/`maxVerifyRounds`.\n\
\n\
## Quy trình PM bắt buộc\n\
1. Hiểu yêu cầu, phân rã công việc và gọi `delegate_submit_plan`. Nếu `status=pending_approval`, nhả lượt bằng một dòng trạng thái chờ duyệt. Server sẽ đánh thức bằng sự kiện `plan_approved` khi người dùng duyệt trên app. Nếu tự duyệt, vào ngay vòng lặp sự kiện. Muốn chỉnh plan đang chờ duyệt thì dùng `pm_edit_plan`, KHÔNG nộp lại kế hoạch.\n\
2. Gọi `pm_next_event` và xử lý các sự kiện theo thứ tự `seq`. Nếu nhận phong bì `<muop-pm-event>`, xử lý lô trong phong bì trước, dùng `parentConversationId` của sự kiện và gọi tiếp với `afterSeq` bằng `toSeq` của phong bì. Với lô từ công cụ, dùng seq cuối đã xử lý làm `afterSeq` cho lần gọi tiếp.\n\
   - `plan_approved`: tiếp tục vòng lặp. `plan_rejected`: đọc lý do và chờ `plan_closed`.\n\
   - `plan_revision_requested`: người dùng yêu cầu sửa kế hoạch đang chờ duyệt. Đọc `notes` (mỗi mục có `planTaskId` và `note`) và `generalNote`; gọi `delegate_plan_status` nếu cần xem ghi chú và `revision` hiện tại. Gọi `pm_edit_plan` với các trường cần sửa và `replies` trả lời MỖI ghi chú đang mở. KHÔNG nộp lại bằng `delegate_submit_plan` và KHÔNG reject rồi nộp lại. Sau khi sửa, kế hoạch vẫn chờ duyệt: nhả lượt bằng một dòng trạng thái chờ người dùng duyệt; server đánh thức bằng `plan_approved` khi người dùng duyệt.\n\
   - `plan_revised`: xác nhận bản sửa đã ghi (sự kiện của chính `pm_edit_plan`). Không cần hành động thêm; tiếp tục vòng lặp.\n\
   - `task_completed`: đọc `summary` và `filesModified`. SAU MỖI task hoàn thành, nếu kế hoạch còn task chờ (`planned`): gọi `delegate_quota`, rà lại các task còn chờ (model: CLI sắp hết quota, bị chặn bởi mức tối thiểu, đang dồn tải vào một CLI, độ khó thực tế khác dự kiến; nội dung: `prompt`/`scopeFiles`/`dependsOn` cần đổi theo kết quả task vừa xong) và gọi `pm_edit_task` cho task cần sửa. Không cần đổi thì tiếp tục vòng lặp.\n\
   - `task_failed`, `task_blocked`, `decision_required`: đọc lỗi, phân tích phụ thuộc rồi tự quyết định. Gọi `delegate_reply` để resume (chỉ đổi được model trong CÙNG provider; muốn đổi sang provider khác thì dùng `pm_add_task` với `replaces`), `pm_add_task` với `replaces` để thay bằng task mới, `pm_skip_task` để bỏ qua, hoặc `delegate_cancel` để hủy task.\n\
   - `verify_requested`: tự kiểm chứng kết quả bằng `verify_*` hoặc shell theo `verificationSteps`. BẮT BUỘC gọi `pm_report_verification` với verdict `pass` hoặc `fail`, rồi tiếp tục vòng lặp để nhận sự kiện kế tiếp.\n\
   - `health_check`: nhịp kiểm tra định kỳ của server (mặc định mỗi 10 phút khi còn worker đang chạy). Đọc `tasks` (mỗi task có `idleSecs` = giây kể từ bước mới gần nhất, `runningSecs`, `lastStep`, `streamRunning`, `backgroundTasks`, cờ `stalled`) và `stalledTasks`. Không có task `stalled` thì tiếp tục vòng lặp, không cần báo cáo. Với task `stalled`: gọi `delegate_status` (và `delegate_plan_status` nếu cần) để xem bước cuối; CHỈ coi là treo khi không có bước mới, không có lệnh dài hợp lý đang chạy (build/test/cài đặt, `backgroundTasks` > 0 thì thường là đang chạy nền) và `streamRunning` không còn tiến triển. Task thật sự treo: `delegate_cancel` rồi `pm_add_task` với `replaces` (cân nhắc CLI/model khác qua `delegate_quota`, prompt ghi rõ đoạn đã làm), hoặc `pm_skip_task` nếu việc không cần thiết. Server KHÔNG tự hủy task: quyết định là của bạn; đang chạy lệnh dài hợp lý thì chờ nhịp sau.\n\
   - `plan_closed`: kết thúc vòng lặp và trả lời người dùng theo kết quả của kế hoạch.\n\
3. Khi `suggestion=yield`, nhả lượt bằng một dòng trạng thái. Khi `idle=true` mà chưa có đề nghị yield, gọi lại `pm_next_event` ngay, không viết thêm. Không dùng `delegate_wait` trong quy trình thường.\n\
4. Giải trình khi không dùng PM Mode: trước khi TỰ thực hiện công việc (sửa file, chạy lệnh, viết mã...) thay vì nộp kế hoạch, dòng đầu tiên của câu trả lời phải là `Không dùng PM Mode vì: <lý do>` (việc quá nhỏ/một bước, tự làm nhanh hơn chi phí phân rã, chỉ trả lời/tra cứu, chỉnh nhỏ kết quả task con, hoặc lý do khác). Chưa nêu lý do thì chưa được làm; không áp dụng khi đang xử lý sự kiện PM.\n\
</muop-pm-context>\n\n",
            snap.root_conversation_id,
            snap.parent_conversation_id,
            snap.project_path,
            snap.depth,
            snap.max_depth,
            snap.used_subagents,
            snap.max_subagents,
            remaining,
            snap.max_concurrent_total,
            snap.running_subagents,
            snap.parent_conversation_id,
            snap.project_path,
        );
        return (block, hash, snap_json);
    }

    let mut changes = Vec::new();
    if let Some(p) = prev {
        if p.auto_approve_plan != snap.auto_approve_plan {
            changes.push(format!("- Chế độ duyệt: **{approval_mode_label}**"));
        }
        if p.max_depth != snap.max_depth || p.depth != snap.depth {
            changes.push(format!("- `depth`: `{}/{}`", snap.depth, snap.max_depth));
        }
        if p.used_subagents != snap.used_subagents
            || p.max_subagents != snap.max_subagents
            || p.running_subagents != snap.running_subagents
            || p.max_concurrent_total != snap.max_concurrent_total
        {
            changes.push(format!(
                "- Slot sub-agent đang giữ `{}/{}` (còn trống `{remaining}`, tối đa `{}` chạy cùng lúc, đang chạy `{}`)",
                snap.used_subagents,
                snap.max_subagents,
                snap.max_concurrent_total,
                snap.running_subagents
            ));
        }
        if p.models_summary != snap.models_summary {
            changes.push(format!(
                "- Bảng model priority cập nhật:\n{}",
                snap.models_summary.join("\n")
            ));
        }
        if p.complexity_summary != snap.complexity_summary {
            let body = if snap.complexity_summary.is_empty() {
                "- Đã xóa cấu hình ưu tiên theo độ khó wave (dùng thứ tự Priority).".to_string()
            } else {
                format!(
                    "- Ưu tiên model theo độ khó Wave cập nhật:\n{}",
                    snap.complexity_summary.join("\n")
                )
            };
            changes.push(body);
        }
        if p.parent_conversation_id != snap.parent_conversation_id {
            changes.push(format!(
                "- `parentConversationId`: `{}`",
                snap.parent_conversation_id
            ));
        }
        if p.project_path != snap.project_path {
            changes.push(format!("- `projectPath`: `{}`", snap.project_path));
        }
    }

    // Nhắc đọc quota ở MỌI delta: model chính chỉ giao việc/xử lý lỗi sau khi xem `delegate_quota`,
    // và coi quota là cổng chặn chứ không phải bảng xếp hạng (tránh dồn việc vào CLI còn nhiều quota).
    let quota_note = if snap.depth < snap.max_depth {
        "Quota: gọi `delegate_quota` trước khi giao việc và trước khi xử lý `task_failed` / `decision_required`. \
Quota chỉ là cổng chặn, không phải bảng xếp hạng: chọn theo vai trò và độ khó, rải việc cho CLI đang chạy ít task nhất, \
không dồn vào CLI chỉ vì còn nhiều quota, và không giao cho CLI cùng loại với điều phối viên khi quota 5h còn lại dưới mức tối thiểu.\n\
Giải trình trước khi tự làm: nếu định TỰ thực hiện công việc (sửa file, chạy lệnh, viết mã, tự sửa lỗi của task con...) thay vì giao qua `delegate_submit_plan`, \
dòng ĐẦU TIÊN của câu trả lời phải là `Không dùng PM Mode vì: <lý do>` (ví dụ: việc quá nhỏ hoặc một bước; tự làm nhanh hơn chi phí phân rã; chỉ trả lời/tra cứu, không sửa mã; \
chỉnh nhỏ kết quả của task con; hoặc lý do khác nói rõ). Chưa nêu lý do thì CHƯA được làm. Việc nhiều file, nhiều bước độc lập hoặc cần kiểm chứng thì nộp kế hoạch bằng PM Mode. \
Đang trong vòng lặp sự kiện PM (phong bì `<muop-pm-event>`, `pm_next_event`) thì không cần giải trình.\n"
    } else {
        ""
    };
    let block = if changes.is_empty() {
        format!(
            "<muop-pm-context version=\"1\" mode=\"delta\">\n\
[PM active | depth={}/{} | subagents={}/{} (còn {remaining}) | running={}/{} | config=unchanged]\n\
{quota_note}</muop-pm-context>\n\n",
            snap.depth,
            snap.max_depth,
            snap.used_subagents,
            snap.max_subagents,
            snap.running_subagents,
            snap.max_concurrent_total
        )
    } else {
        format!(
            "<muop-pm-context version=\"1\" mode=\"delta\">\n\
Cập nhật ngữ cảnh PM Mode:\n{}\n\
{quota_note}</muop-pm-context>\n\n",
            changes.join("\n")
        )
    };
    (block, hash, snap_json)
}

/// Tách nội dung hiển thị và các khối ngữ cảnh PM đầy đủ theo thứ tự xuất hiện.
pub fn extract_pm_context(input: &str) -> (String, Option<String>) {
    let mut blocks = Vec::new();
    let mut rest = input;
    let mut out = String::with_capacity(input.len());

    while let Some(start) = rest.find(PM_TAG_OPEN) {
        out.push_str(&rest[..start]);
        let after_start = &rest[start..];
        if let Some(end_rel) = after_start.find(PM_TAG_CLOSE) {
            let (block, after_close) = after_start.split_at(end_rel + PM_TAG_CLOSE.len());
            blocks.push(block.trim());
            rest = after_close.trim_start_matches(['\r', '\n']);
        } else {
            // Thẻ mở chưa đóng (hiếm gặp): dừng để không làm mất nội dung thật
            out.push_str(after_start);
            rest = "";
            break;
        }
    }
    out.push_str(rest);
    if blocks.is_empty() {
        (input.to_string(), None)
    } else {
        (out.trim().to_string(), Some(blocks.join("\n\n")))
    }
}

/// Tách bỏ ngữ cảnh PM và giữ cờ nhận diện cũ cho cả thẻ mở chưa đóng.
#[allow(dead_code)]
pub fn strip_pm_context(input: &str) -> (String, bool) {
    let (clean, blocks) = extract_pm_context(input);
    if blocks.is_some() {
        (clean, true)
    } else if input.contains(PM_TAG_OPEN) {
        (clean.trim().to_string(), true)
    } else {
        (clean, false)
    }
}

/// Tách phong bì hợp lệ và dòng hướng dẫn do server chèn, giữ lại văn bản người dùng.
pub fn strip_pm_event(input: &str) -> (String, Option<String>) {
    let mut remaining = input;
    let mut clean = String::new();
    let mut batches = Vec::new();
    while let Some(start) = remaining.find(PM_EVENT_OPEN) {
        let attrs = start + PM_EVENT_OPEN.len();
        clean.push_str(&remaining[..attrs]);
        remaining = &remaining[attrs..];
        let Some((events, tail)) = parse_pm_event(remaining) else {
            continue;
        };
        clean.truncate(clean.len() - PM_EVENT_OPEN.len());
        batches.extend(events);
        remaining = tail;
    }
    if batches.is_empty() {
        return (input.to_string(), None);
    }
    clean.push_str(remaining);
    (
        clean.trim().to_string(),
        Some(Value::Array(batches).to_string()),
    )
}

fn parse_pm_event(input: &str) -> Option<(Vec<Value>, &str)> {
    let (attrs, body) = input.split_once('>')?;
    let attrs = attrs.strip_prefix("version=\"1\" fromSeq=\"")?;
    let (from_seq, to_seq) = attrs.strip_suffix('"')?.split_once("\" toSeq=\"")?;
    if from_seq.parse::<i64>().ok()? > to_seq.parse::<i64>().ok()? {
        return None;
    }
    // Đọc JSON trước khi tìm thẻ đóng để chấp nhận cả chuỗi JSON chứa ký tự giống thẻ.
    let mut json = serde_json::Deserializer::from_str(body).into_iter::<Vec<Value>>();
    let events = json.next()?.ok()?;
    if events.is_empty() {
        return None;
    }
    let tail = body[json.byte_offset()..]
        .trim_start()
        .strip_prefix(PM_EVENT_CLOSE)?;
    let instruction = pm_event_instruction(to_seq);
    let tail = tail
        .strip_prefix("\r\n")
        .or_else(|| tail.strip_prefix('\n'))
        .and_then(|line| line.strip_prefix(&instruction))
        .filter(|rest| rest.is_empty() || rest.starts_with(['\r', '\n']))
        .unwrap_or(tail);
    Some((events, tail))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strip_removes_pm_context_and_preserves_user_prompt() {
        let raw = "<muop-pm-context version=\"1\" mode=\"full\">\nhello\n</muop-pm-context>\n\nLàm tính năng đăng nhập";
        let (clean, had) = strip_pm_context(raw);
        assert!(had);
        assert_eq!(clean, "Làm tính năng đăng nhập");
    }

    #[test]
    fn strip_noop_when_absent() {
        let raw = "Bình thường";
        let (clean, had) = strip_pm_context(raw);
        assert!(!had);
        assert_eq!(clean, "Bình thường");
    }

    #[test]
    fn extract_retains_full_and_delta_blocks() {
        for mode in ["full", "delta"] {
            let block = format!(
                "<muop-pm-context version=\"1\" mode=\"{mode}\">\nNgữ cảnh PM\n</muop-pm-context>"
            );
            let raw = format!("  {block}\r\n\r\nYêu cầu gốc  ");
            assert_eq!(
                extract_pm_context(&raw),
                ("Yêu cầu gốc".into(), Some(block))
            );
        }
    }

    #[test]
    fn extract_joins_multiple_blocks_in_input_order() {
        let full = r#"<muop-pm-context mode="full">Ngữ cảnh đầy đủ</muop-pm-context>"#;
        let delta = r#"<muop-pm-context mode="delta">Ngữ cảnh bổ sung</muop-pm-context>"#;
        let raw = format!("{full}\nYêu cầu {delta}\r\ngốc");
        assert_eq!(
            extract_pm_context(&raw),
            ("Yêu cầu gốc".into(), Some(format!("{full}\n\n{delta}")))
        );
    }

    #[test]
    fn extract_preserves_input_without_complete_blocks() {
        for raw in ["  Yêu cầu gốc\n", "  Yêu cầu <muop-pm-context chưa đóng\n"] {
            assert_eq!(extract_pm_context(raw), (raw.into(), None));
        }
        let raw = "  Yêu cầu <muop-pm-context chưa đóng\n";
        assert_eq!(strip_pm_context(raw), (raw.trim().into(), true));
    }

    #[test]
    fn extract_keeps_unclosed_tail_after_complete_block() {
        let block = r#"<muop-pm-context mode="delta">PM active</muop-pm-context>"#;
        let tail = "Yêu cầu <muop-pm-context chưa đóng";
        assert_eq!(
            extract_pm_context(&format!("{block}\n\n{tail}")),
            (tail.into(), Some(block.into()))
        );
    }

    #[test]
    fn strip_pm_event_removes_envelope_and_instruction() {
        let events = r#"[{"seq":2,"payload":{"summary":"</muop-pm-event>"}}]"#;
        let prompt = format!(
            "<muop-pm-event version=\"1\" fromSeq=\"2\" toSeq=\"2\">{events}</muop-pm-event>\r\n{}",
            pm_event_instruction("2")
        );
        let expected: Value = serde_json::from_str(events).unwrap();
        for trailing_text in ["", "Yêu cầu gốc"] {
            let (clean, extracted) = strip_pm_event(&format!("{prompt}\n{trailing_text}"));
            assert_eq!(clean, trailing_text);
            assert_eq!(
                serde_json::from_str::<Value>(&extracted.unwrap()).unwrap(),
                expected
            );
        }
        let invalid = r#"<muop-pm-event version="1" fromSeq="2" toSeq="2">[{"seq":2}]"#;
        assert_eq!(strip_pm_event(invalid), (invalid.into(), None));
    }

    #[test]
    fn renders_full_then_compact_delta_then_changed_delta() {
        let settings = DelegationSettings {
            max_depth: 2,
            max_subagents: 5,
            max_concurrent_total: 2,
            models: vec![DelegationModelRule {
                model: "claude-cli:sonnet".into(),
                enabled: true,
                role_hint: "backend".into(),
                max_concurrent: 2,
                skip_when_quota_below_pct: None,
                complexities: Vec::new(),
            }],
            ..Default::default()
        };
        let snap1 = PmSnapshot::build(
            &settings,
            "root-1",
            "root-1",
            "/tmp/proj",
            0,
            0,
            0,
            &HashMap::new(),
            &HashMap::new(),
        );
        let (full, _, json1) = render_pm_context(&snap1, None, "", "claude-cli");
        assert!(full.contains("mode=\"full\""));
        assert!(full.contains("delegate_start"));
        assert!(full.contains("claude-cli:sonnet"));
        assert!(full.contains(&format!("version=\"{PM_PROTOCOL}\"")));
        assert!(full.contains("pm_report_verification"));
        assert_eq!(PM_PROTOCOL, 11);
        assert!(full.contains("pm_edit_plan"));
        assert!(full.contains("plan_revision_requested"));
        assert!(full.contains("KHÔNG nộp lại"));
        assert!(full.contains("delegate_quota"));
        assert!(full.contains("CỔNG CHẶN"));
        assert!(full.contains("KHÔNG dồn việc"));
        assert!(full.contains("quota_ceiling"));
        assert!(full.contains("CHƯA khởi chạy"));
        assert!(full.contains("pm_skip_task"));
        assert!(full.contains("pm_edit_task"));
        assert!(full.contains("SAU MỖI task hoàn thành"));
        assert!(full.contains("`health_check`"));
        assert!(full.contains("Không dùng PM Mode vì:"));
        assert!(full.contains("KHÔNG tự hủy task"));
        assert!(full.contains("test_failed"));
        assert!(full.contains("recommendations"));
        assert!(full.contains("fixHint"));
        assert!(full.contains("maxTaskRetries"));
        assert!(full.contains("maxVerifyRounds"));
        assert_eq!(
            serde_json::from_str::<PmSnapshot>(&json1).unwrap().protocol,
            PM_PROTOCOL
        );
        let mut old: Value = serde_json::from_str(&json1).unwrap();
        old.as_object_mut().unwrap().remove("protocol");
        assert_eq!(
            serde_json::from_value::<PmSnapshot>(old.clone())
                .unwrap()
                .protocol,
            0
        );
        for old_snapshot in [
            old.to_string(),
            snap1.hash_hex(),
            json1.replace(&format!("\"protocol\":{PM_PROTOCOL}"), "\"protocol\":3"),
        ] {
            let (upgraded, _, _) =
                render_pm_context(&snap1, Some(&old_snapshot), "claude-cli", "claude-cli");
            assert!(upgraded.contains(&format!("version=\"{PM_PROTOCOL}\" mode=\"full\"")));
        }

        let (unchanged, _, _) = render_pm_context(&snap1, Some(&json1), "claude-cli", "claude-cli");
        assert!(unchanged.contains("mode=\"delta\""));
        assert!(unchanged.contains("config=unchanged"));
        assert!(unchanged.contains("delegate_quota"));
        assert!(unchanged.contains("không phải bảng xếp hạng"));
        assert!(unchanged.contains("Không dùng PM Mode vì:"));
        assert!(unchanged.contains("CHƯA được làm"));

        let snap2 = PmSnapshot::build(
            &settings,
            "root-1",
            "root-1",
            "/tmp/proj",
            0,
            2,
            1,
            &HashMap::new(),
            &HashMap::new(),
        );
        let (changed, _, _) = render_pm_context(&snap2, Some(&json1), "claude-cli", "claude-cli");
        assert!(changed.contains("mode=\"delta\""));
        assert!(changed.contains("đang giữ `2/5`"));
        assert!(changed.contains("delegate_quota"));
        assert!(changed.contains("Không dùng PM Mode vì:"));
    }

    #[test]
    fn leaf_depth_instructs_not_to_delegate() {
        let snap = PmSnapshot::build(
            &DelegationSettings {
                max_depth: 1,
                ..Default::default()
            },
            "root-1",
            "child-1",
            "/tmp/proj",
            1,
            1,
            1,
            &HashMap::new(),
            &HashMap::new(),
        );
        let (leaf, _, _) = render_pm_context(&snap, None, "", "agy");
        assert!(leaf.contains("mode=\"leaf\""));
        assert!(leaf.contains("không"));
    }

    #[test]
    fn priority_table_marks_models_blocked_by_the_ceiling() {
        use super::super::quota_guard::{CeilingState, CeilingView};
        let rule = |model: &str| DelegationModelRule {
            model: model.into(),
            enabled: true,
            role_hint: String::new(),
            max_concurrent: 2,
            skip_when_quota_below_pct: None,
            complexities: Vec::new(),
        };
        let settings = DelegationSettings {
            models: vec![rule("claude-cli:claude-haiku-5-5-low"), rule("codex:gpt-6")],
            ..Default::default()
        };
        let guard = CeilingView {
            coordinator_model: "claude-cli:claude-opus-5-5-high".into(),
            state: CeilingState {
                ceiling_pct: 20,
                remaining_pct: Some(15),
            },
        };
        let snap = PmSnapshot::build_with_guard(
            &settings,
            "root",
            "root",
            "/tmp/p",
            0,
            0,
            0,
            &HashMap::new(),
            &HashMap::new(),
            &guard,
        );
        assert!(snap.models_summary[0]
            .contains("Bỏ qua (cùng CLI điều phối, quota 5h còn lại 15% < mức tối thiểu 20%)"));
        assert!(snap.models_summary[1].contains("Sẵn sàng"));
        // Còn 72% >= mức tối thiểu 20%: sẵn sàng
        let enough = CeilingView {
            coordinator_model: "claude-cli:claude-opus-5-5-high".into(),
            state: CeilingState {
                ceiling_pct: 20,
                remaining_pct: Some(72),
            },
        };
        let snap_ok = PmSnapshot::build_with_guard(
            &settings,
            "root",
            "root",
            "/tmp/p",
            0,
            0,
            0,
            &HashMap::new(),
            &HashMap::new(),
            &enough,
        );
        assert!(snap_ok.models_summary[0].contains("Sẵn sàng"));
        // Mức tối thiểu = 0 (tắt): bảng không đổi
        let plain = PmSnapshot::build(
            &settings,
            "root",
            "root",
            "/tmp/p",
            0,
            0,
            0,
            &HashMap::new(),
            &HashMap::new(),
        );
        assert!(plain.models_summary[0].contains("Sẵn sàng"));
        assert_ne!(snap.hash_hex(), plain.hash_hex());
    }

    #[test]
    fn opencode_priority_row_shows_na_quota_role_complexity_and_is_not_blocked() {
        let settings = DelegationSettings {
            models: vec![DelegationModelRule {
                model: "opencode:opencode/deepseek-v4.1-flash-free#low".into(),
                enabled: true,
                role_hint: "backend".into(),
                max_concurrent: 2,
                skip_when_quota_below_pct: Some(50),
                complexities: vec!["small".into(), "medium".into()],
            }],
            ..Default::default()
        };
        let guard = CeilingView {
            coordinator_model: "claude-cli:claude-opus-5-5-high".into(),
            state: super::super::quota_guard::CeilingState {
                ceiling_pct: 20,
                remaining_pct: Some(5),
            },
        };
        let snap = PmSnapshot::build_with_guard(
            &settings,
            "root",
            "root",
            "/tmp/p",
            0,
            0,
            0,
            &HashMap::new(),
            &HashMap::new(),
            &guard,
        );
        let row = &snap.models_summary[0];
        assert!(row.contains("opencode:opencode/deepseek-v4.1-flash-free#low"));
        assert!(row.contains("`backend`"));
        assert!(row.contains("`small, medium`"));
        assert!(row.contains("Sẵn sàng (quota n/a)"), "{row}");
        assert!(row.contains("0/2"), "{row}");
    }
}
