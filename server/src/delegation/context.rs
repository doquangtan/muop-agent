//! Sinh ngữ cảnh delta PM Mode (`<muop-pm-context>...</muop-pm-context>`) để model
//! hiểu vai trò Project Manager, bảng model theo priority, hạn mức `maxDepth` / `maxSubagents`
//! và các MCP tool `delegate_*` (gọi qua API của `muop-agent`).
//! Đồng thời cung cấp hàm `strip_pm_context` để ẩn khối này khỏi bong bóng chat người dùng.

use crate::models::{DelegationModelRule, DelegationSettings};
use serde::{Deserialize, Serialize};
use std::collections::hash_map::DefaultHasher;
use std::collections::HashMap;
use std::hash::{Hash, Hasher};

pub const PM_TAG_OPEN: &str = "<muop-pm-context";
pub const PM_TAG_CLOSE: &str = "</muop-pm-context>";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PmSnapshot {
    pub depth: u8,
    pub max_depth: u8,
    pub used_subagents: u32,
    pub max_subagents: u32,
    pub running_subagents: u32,
    pub max_concurrent_total: u32,
    #[serde(default)]
    pub auto_approve_plan: bool,
    pub models_summary: Vec<String>,
    pub project_path: String,
    pub root_conversation_id: String,
    pub parent_conversation_id: String,
}

impl PmSnapshot {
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
        let models_summary = settings
            .models
            .iter()
            .enumerate()
            .filter(|(_, r)| r.enabled)
            .map(|(i, r)| format_model_line(i + 1, r, running_by_model, quota_pct_by_model))
            .collect();
        Self {
            depth,
            max_depth: settings.max_depth,
            used_subagents,
            max_subagents: settings.max_subagents,
            running_subagents,
            max_concurrent_total: settings.max_concurrent_total,
            auto_approve_plan: settings.auto_approve_plan,
            models_summary,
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
    let status = if running >= r.max_concurrent.max(1) {
        format!("Bận ({running}/{})", r.max_concurrent.max(1))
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
        "| {rank} | `{}` | `{hint}` | {status} | {}/{} |",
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
    let need_full = previous_json.map(str::trim).unwrap_or("").is_empty()
        || !previous_json.unwrap_or("").contains("auto_approve_plan")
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
        let block = format!(
            "<muop-pm-context version=\"2\" mode=\"full\">\n\
Bạn đang ở chế độ **Project Manager (PM)** trong `muop-agent`.\n\
\n\
## Ngữ cảnh phiên hiện tại\n\
- `rootConversationId`: `{}`\n\
- `parentConversationId`: `{}`\n\
- `projectPath`: `{}`\n\
- Độ sâu hiện tại: `depth = {}` / `maxDepth = {}`\n\
- Hạn mức sub-agent toàn cây: đã tạo `{}` / `{}` (còn lại `{}`, đang chạy `{}/{}`)\n\
- Chế độ duyệt kế hoạch: **{approval_mode_label}**\n\
\n\
## Bảng model & thứ tự ưu tiên giao việc (Priority)\n\
| # | Model ID | Vai trò gợi ý | Trạng thái | Đang chạy/Tối đa |\n\
|---|---|---|---|---|\n\
{table_rows}\n\
\n\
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
      \"model\": \"Để trống để server tự chọn theo Priority (hoặc ghi rõ nếu bắt buộc)\",\n\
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
- Số phần tử `tasks` KHÔNG vượt quá số sub-agent còn lại (`{remaining}`).\n\
- Hai task chạy cùng wave (không phụ thuộc nhau qua `dependsOn`) **không được sửa chung file** trong `scopeFiles`.\n\
- `id` ngắn gọn (`T1`, `T2`, `T3`…), duy nhất; `dependsOn` chỉ trỏ tới `id` có thật và **không tạo vòng lặp**.\n\
- Mọi task phải có `scopeFiles`, `prompt` đầy đủ và `acceptanceCriteria` kiểm tra được.\n\
\n\
## Công cụ MCP `muop-agent` (hỗ trợ cả Claude & agy)\n\
1. `delegate_submit_plan`: gửi bản phân rã công việc chuẩn theo khung trên (app sẽ vẽ Sơ đồ phân rã kèm model dự kiến cho từng việc).\n\
2. `delegate_plan_status`: kiểm tra trạng thái duyệt / tiến độ thực thi của kế hoạch.\n\
3. `delegate_list_models`: xem lại bảng model priority & trạng thái bận/quota.\n\
4. `delegate_reply`: gửi yêu cầu sửa tiếp vào cùng sub-agent (`taskId`, `prompt`) khi kiểm chứng chưa đạt.\n\
5. `delegate_cancel`: dừng sub-agent đang chạy (`taskId`).\n\
6. `delegate_start` / `delegate_wait` / `delegate_status`: chỉ dùng thủ công nếu muốn giao lẻ ngoài kế hoạch đã lập.\n\
\n\
## Quy trình PM bắt buộc\n\
1. Hiểu yêu cầu → phân rã thành các task độc lập → **gọi `delegate_submit_plan`**.\n\
2. Nếu chế độ duyệt là **CHỜ NGƯỜI DÙNG DUYỆT** (`status: \"pending_approval\"`): **DỪNG LẠI** sau khi gửi kế hoạch, tóm tắt ngắn gọn các task + model dự kiến để người dùng duyệt trên **Sơ đồ phân rã PM** trong app. **KHÔNG** tự gọi `delegate_start` khi người dùng chưa duyệt.\n\
3. Nếu chế độ duyệt là **TỰ ĐỘNG DUYỆT** (`status: \"approved\"`): server sẽ **tự chạy các task theo từng wave** (`dependsOn`) và tự gửi lượt nhắc kiểm chứng lại khi tất cả hoàn tất. Bạn chỉ cần tóm tắt ngắn kế hoạch đã gửi.\n\
4. Khi nhận lượt kiểm chứng sau khi các task xong: **bắt buộc tự kiểm tra `git diff` / chạy test/verify**. Chưa đạt → gọi `delegate_reply` sửa tiếp; đạt rồi mới báo cáo kết quả cho người dùng.\n\
</muop-pm-context>\n\n",
            snap.root_conversation_id,
            snap.parent_conversation_id,
            snap.project_path,
            snap.depth,
            snap.max_depth,
            snap.used_subagents,
            snap.max_subagents,
            remaining,
            snap.running_subagents,
            snap.max_concurrent_total,
            snap.parent_conversation_id,
            snap.project_path,
        );
        return (block, hash, snap_json);
    }

    let prev: Option<PmSnapshot> = previous_json.and_then(|raw| serde_json::from_str(raw).ok());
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
                "- Sub-agents toàn cây: đã tạo `{}/{}` (còn `{remaining}`, đang chạy `{}/{}`)",
                snap.used_subagents,
                snap.max_subagents,
                snap.running_subagents,
                snap.max_concurrent_total
            ));
        }
        if p.models_summary != snap.models_summary {
            changes.push(format!(
                "- Bảng model priority cập nhật:\n{}",
                snap.models_summary.join("\n")
            ));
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

    let block = if changes.is_empty() {
        format!(
            "<muop-pm-context version=\"1\" mode=\"delta\">\n\
[PM active | depth={}/{} | subagents={}/{} (còn {remaining}) | running={}/{} | config=unchanged]\n\
</muop-pm-context>\n\n",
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
</muop-pm-context>\n\n",
            changes.join("\n")
        )
    };
    (block, hash, snap_json)
}

/// Tách bỏ `<muop-pm-context ...>...</muop-pm-context>` khỏi nội dung bước người dùng khi hiển thị.
/// Trả về `(clean_text, had_pm_context)`.
pub fn strip_pm_context(input: &str) -> (String, bool) {
    let mut found = false;
    let mut rest = input;
    let mut out = String::with_capacity(input.len());

    while let Some(start) = rest.find(PM_TAG_OPEN) {
        found = true;
        out.push_str(&rest[..start]);
        let after_start = &rest[start..];
        if let Some(end_rel) = after_start.find(PM_TAG_CLOSE) {
            let after_close = &after_start[end_rel + PM_TAG_CLOSE.len()..];
            rest = after_close.trim_start_matches(['\r', '\n']);
        } else {
            // Thẻ mở chưa đóng (hiếm gặp): dừng để không làm mất nội dung thật
            out.push_str(after_start);
            rest = "";
            break;
        }
    }
    out.push_str(rest);
    if found {
        (out.trim().to_string(), true)
    } else {
        (input.to_string(), false)
    }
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

        let (unchanged, _, _) = render_pm_context(&snap1, Some(&json1), "claude-cli", "claude-cli");
        assert!(unchanged.contains("mode=\"delta\""));
        assert!(unchanged.contains("config=unchanged"));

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
        assert!(changed.contains("đã tạo `2/5`"));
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
}
