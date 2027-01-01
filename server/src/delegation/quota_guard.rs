//! Ngưỡng quota 5 giờ còn lại tối thiểu cho PM mode: để dành quota cho điều phối viên.
//!
//! Điều phối viên và worker cùng CLI dùng chung hạn mức tài khoản (đã gặp: model PM và worker cùng tài khoản
//! Claude cùng chạm giới hạn 5 giờ, sau đó PM không chạy tiếp được). Khi `coordinatorQuotaCeilingPct > 0`,
//! model dùng chung quota với điều phối viên bị chặn giao việc nếu quota 5h còn lại thấp hơn mức tối thiểu này
//! (`remaining_pct < ceiling_pct`; giữ tên trường `coordinatorQuotaCeilingPct` / `ceiling_pct` để không phá API).
//!
//! Phần quyết định là hàm thuần (`evaluate`, `five_hour_remaining_in`); chỉ `five_hour_remaining_pct` đọc quota đã lưu
//! (DB, không gọi CLI). Không có dữ liệu quota thì KHÔNG chặn; cửa sổ đã qua thời điểm reset tính còn 100%.

use super::selector::SelectionContext;
use crate::chat::retry::agy_family_keywords;
use crate::models::{DelegationSettings, ModelQuotaGroup, QuotaReport};
use chrono::{DateTime, Utc};

/// Đoạn văn bản có trong mọi lý do bị chặn bởi ngưỡng quota 5h còn lại tối thiểu;
/// `failure_kind` dùng để nhận ra `quota_ceiling`.
pub const CEILING_ERROR_MARK: &str = "quota 5h còn lại";

/// Trạng thái ngưỡng quota 5h còn lại tối thiểu của một lần chọn: `ceiling_pct == 0` là tắt.
/// `remaining_pct` là quota 5h còn lại (%) của điều phối viên. Mọi model dùng chung quota với điều phối viên có cùng
/// cửa sổ 5h (cùng tài khoản; với agy là cùng nhóm họ model), nên một số liệu dùng cho mọi ứng viên.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct CeilingState {
    pub ceiling_pct: u8,
    pub remaining_pct: Option<u8>,
}

/// Điều phối viên và ngưỡng quota 5h còn lại tối thiểu của một cây, dùng khi dựng bảng priority gửi cho model chính.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CeilingView {
    pub coordinator_model: String,
    pub state: CeilingState,
}

impl CeilingView {
    /// Model bị chặn do quota 5h còn lại dưới mức tối thiểu (`None` khi tắt hoặc không có dữ liệu).
    pub fn hit(&self, candidate: &str) -> Option<CeilingHit> {
        evaluate(&self.coordinator_model, &self.state, candidate)
    }
}

/// Model bị chặn: quota 5h còn lại `remaining` < mức tối thiểu `ceiling`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CeilingHit {
    pub remaining: u8,
    pub ceiling: u8,
}

impl CeilingHit {
    /// Lý do thống nhất khi bộ chọn bỏ qua model (`check_rule_available`) và trong `delegate_quota`.
    pub fn selection_reason(&self) -> String {
        format!(
            "cùng CLI điều phối, quota 5h còn lại {}% < mức tối thiểu {}%",
            self.remaining, self.ceiling
        )
    }

    /// Lý do trả cho người gọi khi tự chọn/gợi ý (nhất quán với `selection_reason`).
    #[cfg_attr(not(test), allow(dead_code))]
    pub fn reason(&self) -> String {
        self.selection_reason()
    }

    /// Dòng trạng thái trong bảng priority gửi cho model chính.
    pub fn table_status(&self) -> String {
        format!("Bỏ qua ({})", self.selection_reason())
    }

    /// Lỗi 409 khi caller chỉ định rõ một model bị chặn.
    pub fn explicit_error(&self, model: &str) -> String {
        format!(
            "Model {model} bị chặn: cùng CLI với điều phối viên và quota 5h còn lại {}% < mức tối thiểu {}%. \
Chọn model của CLI khác.",
            self.remaining, self.ceiling
        )
    }
}

fn provider_prefix(model: &str) -> Option<&'static str> {
    let m = model.trim();
    ["claude-cli:", "agy:", "codex:"]
        .into_iter()
        .find(|p| m.starts_with(p))
}

/// Hai model dùng chung hạn mức quota? Cùng provider (tiền tố `claude-cli:` / `agy:` / `codex:`); với agy chỉ
/// khác khi cả hai đều biết họ model (Gemini; Claude/GPT) và họ khác nhau. Model không rõ provider
/// thì coi là không dùng chung.
pub fn shares_quota_with_coordinator(coordinator_model: &str, candidate_model: &str) -> bool {
    let (Some(a), Some(b)) = (
        provider_prefix(coordinator_model),
        provider_prefix(candidate_model),
    ) else {
        return false;
    };
    if a != b {
        return false;
    }
    // Mỗi tài khoản (chính hoặc sandbox) của agy, Claude và Codex có hạn mức riêng: khác tài khoản thì
    // không dùng chung quota với điều phối viên.
    let (coordinator_model, coordinator_account) =
        crate::chat::provider::split_account(coordinator_model);
    let (candidate_model, candidate_account) =
        crate::chat::provider::split_account(candidate_model);
    if coordinator_account != candidate_account {
        return false;
    }
    if a == "agy:" {
        let fa = agy_family_keywords(&coordinator_model.to_lowercase());
        let fb = agy_family_keywords(&candidate_model.to_lowercase());
        if !fa.is_empty() && !fb.is_empty() {
            return fa == fb;
        }
    }
    true
}

/// Quyết định thuần: model `candidate` có bị chặn do quota 5h còn lại < mức tối thiểu không.
pub fn evaluate(
    coordinator_model: &str,
    state: &CeilingState,
    candidate: &str,
) -> Option<CeilingHit> {
    let ceiling = state.ceiling_pct.min(100);
    if ceiling == 0 || coordinator_model.trim().is_empty() {
        return None;
    }
    let remaining = state.remaining_pct?.min(100);
    if remaining >= ceiling || !shares_quota_with_coordinator(coordinator_model, candidate) {
        return None;
    }
    Some(CeilingHit { remaining, ceiling })
}

/// Phần trăm quota 5h còn lại (`100 - used_pct`) cho `model` từ các nhóm quota đã có (hàm thuần, kiểm thử được).
/// Claude/Codex: bucket `five_hour`. agy: bucket `window == "5h"` trong nhóm đúng họ model (không khớp thì mọi nhóm).
/// Nhiều bucket khớp thì lấy mức còn lại thấp nhất. Cửa sổ có `reset_time` đã qua tính còn 100%.
pub fn five_hour_remaining_in(
    groups: &[ModelQuotaGroup],
    model: &str,
    now: DateTime<Utc>,
) -> Option<u8> {
    let model = crate::chat::provider::split_account(model).0;
    let agy = model.trim().starts_with("agy:");
    let candidates: Vec<&ModelQuotaGroup> = if agy {
        let keywords = agy_family_keywords(&model.to_lowercase());
        let matched: Vec<_> = groups
            .iter()
            .filter(|g| {
                let name = g.display_name.to_lowercase();
                keywords.iter().any(|k| name.contains(k))
            })
            .collect();
        if matched.is_empty() {
            groups.iter().collect()
        } else {
            matched
        }
    } else {
        groups.iter().collect()
    };
    candidates
        .iter()
        .flat_map(|g| g.buckets.iter())
        .filter(|b| {
            if agy {
                b.window == "5h"
            } else {
                b.bucket_id == "five_hour"
            }
        })
        .map(|b| {
            let expired = DateTime::parse_from_rfc3339(b.reset_time.trim())
                .is_ok_and(|t| t.with_timezone(&Utc) <= now);
            let used = if expired {
                0
            } else {
                (100.0 - b.remaining_percent.clamp(0.0, 100.0)).round() as u8
            };
            100u8.saturating_sub(used)
        })
        .min()
}

fn report_of(model: &str) -> Option<QuotaReport> {
    let m = model.trim();
    // Model của tài khoản sandbox đọc quota của chính tài khoản đó
    let account = crate::chat::provider::split_account(m).1;
    if m.starts_with("claude-cli:") {
        Some(crate::scanner::claude_quota_report_for(account))
    } else if m.starts_with("codex:") {
        Some(crate::scanner::codex_quota_cached_for(account))
    } else if m.starts_with("agy:") {
        Some(crate::scanner::agy_quota_report_for_account(account, false))
    } else {
        None
    }
}

/// Quota 5h còn lại (%) của `model`, đọc từ báo cáo đã lưu. `None` khi không có dữ liệu.
pub fn five_hour_remaining_pct(model: &str) -> Option<u8> {
    #[cfg(test)]
    if super::recovery_tests::settings().is_some() {
        return None;
    }
    let report = report_of(model)?;
    five_hour_remaining_in(&report.groups, model, Utc::now())
}

/// Trạng thái ngưỡng quota 5h còn lại tối thiểu theo cài đặt + quota thật.
/// Ngưỡng 0 hoặc không rõ điều phối viên thì không đọc quota.
pub fn state_for(settings: &DelegationSettings, coordinator_model: &str) -> CeilingState {
    let ceiling_pct = settings.coordinator_quota_ceiling_pct.min(100);
    if ceiling_pct == 0 || coordinator_model.trim().is_empty() {
        return CeilingState::default();
    }
    CeilingState {
        ceiling_pct,
        remaining_pct: five_hour_remaining_pct(coordinator_model),
    }
}

/// Lý do (tiếng Việt) khi `candidate_model` bị chặn do quota 5h còn lại dưới mức tối thiểu;
/// `None` khi mức tối thiểu = 0, không dùng chung quota, còn đủ quota hoặc không có dữ liệu quota.
#[cfg_attr(not(test), allow(dead_code))]
pub fn ceiling_block(
    settings: &DelegationSettings,
    coordinator_model: &str,
    candidate_model: &str,
) -> Option<String> {
    let state = state_for(settings, coordinator_model);
    evaluate(coordinator_model, &state, candidate_model).map(|hit| hit.reason())
}

/// Model của điều phối viên của cây `root` (model hiện tại của conversation đang hoạt động).
pub fn coordinator_model_for_root(root: &str) -> String {
    if root.trim().is_empty() {
        return String::new();
    }
    super::coordinator::current_model(root)
}

/// Điền thông tin ngưỡng quota 5h còn lại tối thiểu vào ngữ cảnh chọn model của cây `root`.
/// Mức tối thiểu = 0 thì để nguyên (không kiểm tra).
pub fn apply_to_context(ctx: &mut SelectionContext, settings: &DelegationSettings, root: &str) {
    if settings.coordinator_quota_ceiling_pct == 0 {
        return;
    }
    let model = coordinator_model_for_root(root);
    ctx.ceiling = state_for(settings, &model);
    ctx.coordinator_model = model;
}

/// Ngưỡng quota 5h còn lại tối thiểu của cây `root` để hiển thị trong bảng priority.
/// Mức tối thiểu = 0 hoặc chưa có `root` thì rỗng (không đọc quota).
pub fn view_for_root(settings: &DelegationSettings, root: &str) -> CeilingView {
    if settings.coordinator_quota_ceiling_pct == 0 || root.trim().is_empty() {
        return CeilingView::default();
    }
    let coordinator_model = coordinator_model_for_root(root);
    let state = state_for(settings, &coordinator_model);
    CeilingView {
        coordinator_model,
        state,
    }
}

/// Lỗi từ chối khi caller CHỈ ĐỊNH RÕ một model bị chặn bởi ngưỡng quota 5h còn lại tối thiểu (`None` = được phép).
pub fn explicit_model_error(
    settings: &DelegationSettings,
    root: &str,
    model: &str,
) -> Option<String> {
    let model = model.trim();
    if model.is_empty() || settings.coordinator_quota_ceiling_pct == 0 {
        return None;
    }
    let coordinator = coordinator_model_for_root(root);
    let state = state_for(settings, &coordinator);
    evaluate(&coordinator, &state, model).map(|hit| hit.explicit_error(model))
}

// ---------------------------------------------------------------------------------------------
// Báo cáo quota cho model chính (`GET /api/delegation/quota`, tool MCP `delegate_quota`).
// Chỉ đọc quota đã lưu (DB), không gọi CLI.
// ---------------------------------------------------------------------------------------------

/// Quota theo từng nhóm (provider) đã có trong DB, đầu vào của `build_report`.
#[derive(Debug, Clone, Default)]
pub struct ProviderReports {
    pub claude: Option<QuotaReport>,
    pub agy: Option<QuotaReport>,
    pub codex: Option<QuotaReport>,
    /// Quota riêng của từng tài khoản agy sandbox có model trong bảng Priority hoặc đang điều phối.
    pub agy_sandbox: Vec<SandboxQuota>,
    /// Quota riêng của từng tài khoản Claude sandbox (cùng điều kiện liên quan như agy).
    pub claude_sandbox: Vec<SandboxQuota>,
    /// Quota riêng của từng tài khoản Codex sandbox (cùng điều kiện liên quan như agy).
    pub codex_sandbox: Vec<SandboxQuota>,
}

/// Quota của một tài khoản sandbox (agy, Claude hoặc Codex), kèm nhãn hiển thị (ví dụ `Dev`).
#[derive(Debug, Clone)]
pub struct SandboxQuota {
    pub account_id: String,
    pub label: String,
    pub report: QuotaReport,
}

/// Dữ liệu động của cây `root` dùng dựng báo cáo (tách khỏi I/O để kiểm thử).
#[derive(Debug, Clone, Default)]
pub struct ReportInputs {
    pub coordinator_model: String,
    /// Model của task đang chạy/chờ trong cây (`assigned_model`).
    pub running_task_models: Vec<String>,
    pub running_by_model: std::collections::HashMap<String, u32>,
    pub quota_pct_by_model: std::collections::HashMap<String, u8>,
    /// Model còn khả dụng theo bộ chọn (`selector::suggest_models`).
    pub available: std::collections::HashSet<String>,
}

struct ProviderEntry {
    id: String,
    label: String,
    /// Model đại diện để kiểm tra dùng chung quota với điều phối viên.
    probe: String,
    buckets: Vec<crate::models::ModelQuotaBucket>,
}

/// Các dòng quota agy theo họ model (Gemini; Claude/GPT) của một tài khoản. `account` là `None` với tài khoản
/// chính; `probe` mang hậu tố `@<tài khoản>` để so dùng chung quota đúng tài khoản.
fn agy_entries(
    out: &mut Vec<ProviderEntry>,
    report: Option<&QuotaReport>,
    account: Option<&str>,
    label: &str,
    has_rules: bool,
) {
    let suffix = account.map(|a| format!("@{a}")).unwrap_or_default();
    let id_prefix = account
        .map(|a| format!("agy@{a}"))
        .unwrap_or_else(|| "agy".into());
    let groups = report.map(|r| r.groups.as_slice()).unwrap_or(&[]);
    for g in groups {
        let name = g.display_name.to_lowercase();
        let (id, probe) = if name.contains("gemini") {
            (format!("{id_prefix}-gemini"), "agy:gemini-probe")
        } else if name.contains("claude") || name.contains("gpt") {
            (format!("{id_prefix}-claude-gpt"), "agy:claude-probe")
        } else {
            (id_prefix.clone(), "agy:probe")
        };
        out.push(ProviderEntry {
            id,
            label: format!("{label} · {}", g.display_name),
            probe: format!("{probe}{suffix}"),
            buckets: g.buckets.clone(),
        });
    }
    if groups.is_empty() && has_rules {
        out.push(ProviderEntry {
            id: id_prefix,
            label: label.to_string(),
            probe: format!("agy:probe{suffix}"),
            buckets: Vec::new(),
        });
    }
}

/// Dòng quota phẳng (mọi nhóm gộp một) của Claude hoặc Codex. `account` là `None` với tài khoản chính;
/// tài khoản sandbox có id `<id_base>@<tài khoản>` và `probe` mang hậu tố `@<tài khoản>`.
fn cli_entry(
    out: &mut Vec<ProviderEntry>,
    id_base: &str,
    probe_base: &str,
    report: Option<&QuotaReport>,
    account: Option<&str>,
    label: &str,
    has_rules: bool,
) {
    if !report.is_some_and(|r| !r.groups.is_empty()) && !has_rules {
        return;
    }
    let (id, probe) = match account {
        Some(a) => (format!("{id_base}@{a}"), format!("{probe_base}@{a}")),
        None => (id_base.to_string(), probe_base.to_string()),
    };
    out.push(ProviderEntry {
        id,
        label: label.to_string(),
        probe,
        buckets: report
            .map(|r| r.groups.iter().flat_map(|g| g.buckets.clone()).collect())
            .unwrap_or_default(),
    });
}

fn entries_of(reports: &ProviderReports, settings: &DelegationSettings) -> Vec<ProviderEntry> {
    use crate::chat::provider::{account_of, split_account, Provider};
    // Có model của provider này trong bảng Priority: `account` là `None` = tài khoản chính,
    // `Some(id)` = đúng tài khoản sandbox đó.
    let has_rules = |prefix: &str, provider: Provider, account: Option<&str>| {
        settings.models.iter().any(|r| match account {
            None => r.model.starts_with(prefix) && split_account(&r.model).1.is_none(),
            Some(id) => account_of(&r.model) == Some((provider, id.to_string())),
        })
    };
    let mut out = Vec::new();
    cli_entry(
        &mut out,
        "claude-cli",
        "claude-cli:probe",
        reports.claude.as_ref(),
        None,
        "Claude Code",
        has_rules("claude-cli:", Provider::ClaudeCli, None),
    );
    for sb in &reports.claude_sandbox {
        cli_entry(
            &mut out,
            "claude-cli",
            "claude-cli:probe",
            Some(&sb.report),
            Some(&sb.account_id),
            &format!("Claude · {}", sb.label),
            has_rules("claude-cli:", Provider::ClaudeCli, Some(&sb.account_id)),
        );
    }
    agy_entries(
        &mut out,
        reports.agy.as_ref(),
        None,
        "Antigravity",
        has_rules("agy:", Provider::Agy, None),
    );
    for sb in &reports.agy_sandbox {
        agy_entries(
            &mut out,
            Some(&sb.report),
            Some(&sb.account_id),
            &format!("Agy · {}", sb.label),
            has_rules("agy:", Provider::Agy, Some(&sb.account_id)),
        );
    }
    cli_entry(
        &mut out,
        "codex",
        "codex:probe",
        reports.codex.as_ref(),
        None,
        "Codex",
        has_rules("codex:", Provider::Codex, None),
    );
    for sb in &reports.codex_sandbox {
        cli_entry(
            &mut out,
            "codex",
            "codex:probe",
            Some(&sb.report),
            Some(&sb.account_id),
            &format!("Codex · {}", sb.label),
            has_rules("codex:", Provider::Codex, Some(&sb.account_id)),
        );
    }
    if settings
        .models
        .iter()
        .any(|r| r.model.trim().starts_with("opencode:"))
    {
        out.push(ProviderEntry {
            id: "opencode".to_string(),
            label: "OpenCode".to_string(),
            probe: "opencode:probe".to_string(),
            buckets: Vec::new(),
        });
    }
    out
}

/// Cửa sổ có mức dùng cao nhất trong các bucket thỏa `pred`; cửa sổ đã reset coi như 0% dùng.
fn window_json(
    buckets: &[crate::models::ModelQuotaBucket],
    pred: impl Fn(&crate::models::ModelQuotaBucket) -> bool,
    now: DateTime<Utc>,
) -> Option<serde_json::Value> {
    buckets
        .iter()
        .filter(|b| pred(b))
        .map(|b| {
            let expired = DateTime::parse_from_rfc3339(b.reset_time.trim())
                .is_ok_and(|t| t.with_timezone(&Utc) <= now);
            let used = if expired {
                0
            } else {
                (100.0 - b.remaining_percent.clamp(0.0, 100.0)).round() as u8
            };
            let resets = if expired || b.reset_time.trim().is_empty() {
                serde_json::Value::Null
            } else {
                serde_json::json!(b.reset_time.trim())
            };
            (used, resets)
        })
        .max_by_key(|(used, _)| *used)
        .map(|(used, resets)| {
            serde_json::json!({
                "usedPct": used,
                "remainingPct": 100 - used,
                "resetsAt": resets,
            })
        })
}

/// Lý do model không khả dụng, cùng thứ tự kiểm tra với bộ chọn (`selector::check_rule_available`).
fn unavailable_reason(
    rule: &crate::models::DelegationModelRule,
    inputs: &ReportInputs,
    view: &CeilingView,
) -> String {
    if !rule.enabled {
        return "đang tắt".into();
    }
    let running = inputs
        .running_by_model
        .get(&rule.model)
        .copied()
        .unwrap_or(0);
    let max_c = rule.max_concurrent.max(1);
    if running >= max_c {
        return format!("đang bận {running}/{max_c}");
    }
    if let Some(hit) = view.hit(&rule.model) {
        return hit.selection_reason();
    }
    if let (Some(min), Some(cur)) = (
        rule.skip_when_quota_below_pct,
        inputs.quota_pct_by_model.get(&rule.model).copied(),
    ) {
        if cur < min {
            return format!("quota {cur}% < {min}%");
        }
    }
    "không khả dụng".into()
}

fn model_remaining_pct(
    reports: &ProviderReports,
    inputs: &ReportInputs,
    model: &str,
    now: DateTime<Utc>,
) -> Option<u8> {
    let m = model.trim();
    let find = |list: &'_ [SandboxQuota], account: &str| {
        list.iter()
            .find(|sb| sb.account_id == account)
            .map(|sb| sb.report.clone())
    };
    let account = crate::chat::provider::split_account(m).1;
    let rep = if m.starts_with("claude-cli:") {
        match account {
            Some(a) => find(&reports.claude_sandbox, a),
            None => reports.claude.clone(),
        }
    } else if m.starts_with("agy:") {
        match account {
            Some(a) => find(&reports.agy_sandbox, a),
            None => reports.agy.clone(),
        }
    } else if m.starts_with("codex:") {
        match account {
            Some(a) => find(&reports.codex_sandbox, a),
            None => reports.codex.clone(),
        }
    } else {
        None
    };
    rep.and_then(|r| five_hour_remaining_in(&r.groups, m, now))
        .or_else(|| inputs.quota_pct_by_model.get(model).copied())
}

/// Dựng phản hồi `delegate_quota` (hàm thuần).
pub fn build_report(
    settings: &DelegationSettings,
    reports: &ProviderReports,
    inputs: &ReportInputs,
    now: DateTime<Utc>,
) -> serde_json::Value {
    use serde_json::json;
    let coordinator = inputs.coordinator_model.trim();
    let ceiling = settings.coordinator_quota_ceiling_pct.min(100);
    let entries = entries_of(reports, settings);

    let mut providers = Vec::new();
    let mut advice: Vec<String> = Vec::new();
    // (nhãn, số task chạy) của CLI không phải điều phối viên và còn quota 5h.
    let mut free_choices: Vec<(String, usize)> = Vec::new();
    for e in &entries {
        let five = window_json(
            &e.buckets,
            |b| b.window == "5h" || b.bucket_id == "five_hour",
            now,
        );
        let weekly = window_json(
            &e.buckets,
            |b| b.window == "weekly" || b.bucket_id == "seven_day",
            now,
        );
        let rem5 = five
            .as_ref()
            .and_then(|w| w["remainingPct"].as_u64())
            .map(|v| v as u8);
        let shared =
            !coordinator.is_empty() && shares_quota_with_coordinator(coordinator, &e.probe);
        let state = CeilingState {
            ceiling_pct: ceiling,
            remaining_pct: rem5,
        };
        let hit = evaluate(coordinator, &state, &e.probe);
        let running = if e.id == "opencode" {
            inputs
                .running_task_models
                .iter()
                .filter(|m| m.trim().starts_with("opencode:"))
                .count()
        } else {
            inputs
                .running_task_models
                .iter()
                .filter(|m| shares_quota_with_coordinator(&e.probe, m))
                .count()
        };
        if shared {
            match (&hit, rem5) {
                (Some(h), _) => advice.push(format!(
                    "{}: CLI của điều phối viên, quota 5h còn lại {}% < mức tối thiểu {}%: không giao thêm việc cho CLI này; chọn CLI khác.",
                    e.label, h.remaining, h.ceiling
                )),
                (None, Some(rem)) if ceiling > 0 => advice.push(format!(
                    "{}: CLI của điều phối viên, quota 5h còn lại {rem}% (mức tối thiểu {ceiling}%): còn dùng được, ưu tiên giữ quota cho điều phối viên.",
                    e.label
                )),
                _ => {}
            }
        } else if hit.is_none() && rem5.is_none_or(|r| r > 0) {
            free_choices.push((e.label.clone(), running));
        }
        if rem5 == Some(0) && !shared {
            advice.push(format!(
                "{}: quota 5h còn lại 0% (đã hết), tránh giao việc tới khi reset.",
                e.label
            ));
        }
        if five.is_none() {
            advice.push(format!(
                "{}: chưa có dữ liệu quota 5h, không bị chặn.",
                e.label
            ));
        }
        providers.push(json!({
            "provider": e.id,
            "label": e.label,
            "sharedWithCoordinator": shared,
            "runningTasks": running,
            "remainingPct": rem5,
            "fiveHour": five,
            "weekly": weekly,
            "blockedByCeiling": hit.is_some(),
            "reason": hit.map(|h| h.reason()).unwrap_or_default(),
        }));
    }
    free_choices.sort_by_key(|(_, n)| *n);
    if let Some((label, n)) = free_choices.first() {
        advice.push(format!(
            "CLI ít việc nhất và không phải của điều phối viên: {label} ({n} task đang chạy). Rải các wave song song ra nhiều CLI."
        ));
    }
    advice.push(
        "Quota chỉ là cổng chặn, không phải bảng xếp hạng: chọn model theo vai trò và độ khó trước; không dồn việc vào một CLI chỉ vì CLI đó còn nhiều quota.".into(),
    );

    let view = CeilingView {
        coordinator_model: coordinator.to_string(),
        state: CeilingState {
            ceiling_pct: ceiling,
            remaining_pct: if ceiling == 0 || coordinator.is_empty() {
                None
            } else {
                entries
                    .iter()
                    .find(|e| shares_quota_with_coordinator(coordinator, &e.probe))
                    .and_then(|e| {
                        window_json(
                            &e.buckets,
                            |b| b.window == "5h" || b.bucket_id == "five_hour",
                            now,
                        )
                    })
                    .and_then(|w| w["remainingPct"].as_u64())
                    .map(|v| v as u8)
            },
        },
    };
    let models: Vec<_> = settings
        .models
        .iter()
        .map(|rule| {
            let available = inputs.available.contains(&rule.model);
            let quota_pct = inputs.quota_pct_by_model.get(&rule.model).copied();
            let remaining_pct = model_remaining_pct(reports, inputs, &rule.model, now);
            json!({
                "model": rule.model,
                "available": available,
                "reason": if available { String::new() } else { unavailable_reason(rule, inputs, &view) },
                "running": inputs.running_by_model.get(&rule.model).copied().unwrap_or(0),
                "maxConcurrent": rule.max_concurrent.max(1),
                "quotaPct": quota_pct,
                "remainingPct": remaining_pct,
            })
        })
        .collect();

    json!({
        "ok": true,
        "coordinatorModel": coordinator,
        "ceilingPct": ceiling,
        "providers": providers,
        "models": models,
        "advice": advice,
    })
}

/// Quota của các tài khoản sandbox của `provider` liên quan: có model trong bảng Priority, là điều phối
/// viên hoặc đang chạy task. Chỉ đọc quota đã lưu.
fn sandbox_quotas(
    provider: crate::chat::provider::Provider,
    settings: &DelegationSettings,
    coordinator_model: &str,
    running_models: &[String],
) -> Vec<SandboxQuota> {
    use crate::chat::provider::{account_of, Provider};
    let mut ids: Vec<String> = Vec::new();
    for model in settings
        .models
        .iter()
        .map(|r| r.model.as_str())
        .chain(std::iter::once(coordinator_model))
        .chain(running_models.iter().map(String::as_str))
    {
        if let Some((p, account)) = account_of(model) {
            if p == provider && !ids.contains(&account) {
                ids.push(account);
            }
        }
    }
    let rows: Vec<(String, String)> = match provider {
        Provider::Agy => crate::infra::store::list_agy_sandbox_accounts()
            .unwrap_or_default()
            .into_iter()
            .map(|row| (row.id, row.label))
            .collect(),
        Provider::ClaudeCli => crate::infra::store::list_cli_sandbox_accounts("claude-cli")
            .unwrap_or_default()
            .into_iter()
            .map(|row| (row.id, row.label))
            .collect(),
        Provider::Codex => crate::infra::store::list_cli_sandbox_accounts("codex")
            .unwrap_or_default()
            .into_iter()
            .map(|row| (row.id, row.label))
            .collect(),
    };
    ids.into_iter()
        .map(|id| {
            let label = rows
                .iter()
                .find(|(row_id, _)| *row_id == id)
                .map(|(_, label)| label.clone())
                .filter(|label| !label.trim().is_empty())
                .unwrap_or_else(|| id.clone());
            let report = match provider {
                Provider::Agy => crate::scanner::agy_quota_report_for_account(Some(&id), false),
                Provider::ClaudeCli => crate::scanner::claude_quota_report_for(Some(&id)),
                Provider::Codex => crate::scanner::codex_quota_cached_for(Some(&id)),
            };
            SandboxQuota {
                report,
                account_id: id,
                label,
            }
        })
        .collect()
}

/// Phản hồi `delegate_quota` cho cây của `conversation_id` (đọc quota đã lưu, không gọi CLI).
pub fn report_for(conversation_id: &str) -> serde_json::Value {
    use crate::chat::provider::Provider;
    let settings = super::get_settings();
    let root = crate::infra::store::delegated_task_by_child(conversation_id)
        .map(|t| t.root_conversation_id)
        .unwrap_or_else(|| crate::chat::thread::root_of(conversation_id));
    let running_task_models = crate::infra::store::delegated_tasks_by_root(&root)
        .into_iter()
        .filter(|t| matches!(t.status.as_str(), "running" | "queued"))
        .map(|t| t.assigned_model)
        .collect::<Vec<String>>();
    let coordinator_model = coordinator_model_for_root(&root);
    let reports = ProviderReports {
        claude: Some(crate::scanner::claude_quota_report()),
        agy: Some(crate::scanner::agy_quota_report(false)),
        codex: Some(crate::scanner::codex_quota_cached()),
        agy_sandbox: sandbox_quotas(
            Provider::Agy,
            &settings,
            &coordinator_model,
            &running_task_models,
        ),
        claude_sandbox: sandbox_quotas(
            Provider::ClaudeCli,
            &settings,
            &coordinator_model,
            &running_task_models,
        ),
        codex_sandbox: sandbox_quotas(
            Provider::Codex,
            &settings,
            &coordinator_model,
            &running_task_models,
        ),
    };
    let inputs = ReportInputs {
        coordinator_model,
        running_task_models,
        running_by_model: super::running_by_model_map(&settings),
        quota_pct_by_model: super::current_quota_pct_map(),
        available: super::selector::suggest_models(&settings, &Default::default(), &root)
            .into_iter()
            .collect(),
    };
    build_report(&settings, &reports, &inputs, Utc::now())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::ModelQuotaBucket;

    const CLAUDE: &str = "claude-cli:claude-opus-5-5-high";
    const CLAUDE_WORKER: &str = "claude-cli:claude-haiku-5-5-low";

    fn bucket(id: &str, window: &str, remaining: f64, reset: &str) -> ModelQuotaBucket {
        ModelQuotaBucket {
            bucket_id: id.into(),
            display_name: String::new(),
            description: String::new(),
            window: window.into(),
            remaining_fraction: remaining / 100.0,
            remaining_percent: remaining,
            reset_time: reset.into(),
        }
    }

    fn group(name: &str, buckets: Vec<ModelQuotaBucket>) -> ModelQuotaGroup {
        ModelQuotaGroup {
            display_name: name.into(),
            description: String::new(),
            buckets,
        }
    }

    fn state(ceiling: u8, remaining: Option<u8>) -> CeilingState {
        CeilingState {
            ceiling_pct: ceiling,
            remaining_pct: remaining,
        }
    }

    #[test]
    fn ceiling_zero_never_blocks_even_when_depleted() {
        assert!(evaluate(CLAUDE, &state(0, Some(0)), CLAUDE_WORKER).is_none());
        assert!(evaluate(CLAUDE, &state(0, Some(15)), CLAUDE_WORKER).is_none());
    }

    #[test]
    fn same_cli_blocks_strictly_below_minimum_remaining_pct() {
        // Còn 72% với mức tối thiểu 20%: không chặn
        assert!(evaluate(CLAUDE, &state(20, Some(72)), CLAUDE_WORKER).is_none());
        // Còn đúng 20% với mức tối thiểu 20%: không chặn
        assert!(evaluate(CLAUDE, &state(20, Some(20)), CLAUDE_WORKER).is_none());
        // Còn 15% < mức tối thiểu 20%: chặn
        let hit = evaluate(CLAUDE, &state(20, Some(15)), CLAUDE_WORKER).unwrap();
        assert_eq!((hit.remaining, hit.ceiling), (15, 20));
    }

    #[test]
    fn other_cli_or_missing_data_never_blocks() {
        assert!(evaluate(CLAUDE, &state(20, Some(1)), "codex:gpt-6-sol-high").is_none());
        assert!(evaluate(CLAUDE, &state(20, Some(1)), "agy:gemini-4-neon-high").is_none());
        // Không có dữ liệu quota: không chặn
        assert!(evaluate(CLAUDE, &state(20, None), CLAUDE_WORKER).is_none());
        // Không rõ điều phối viên: không kiểm tra
        assert!(evaluate("", &state(20, Some(1)), CLAUDE_WORKER).is_none());
    }

    #[test]
    fn agy_shares_quota_only_within_the_same_family() {
        assert!(shares_quota_with_coordinator(
            "agy:gemini-4-neon-high",
            "agy:gemini-flash-low"
        ));
        assert!(!shares_quota_with_coordinator(
            "agy:gemini-4-neon-high",
            "agy:claude-sonnet-5-5"
        ));
        assert!(!shares_quota_with_coordinator(
            "agy:claude-sonnet-5-5",
            "agy:gemini-flash-low"
        ));
        // Họ không rõ: coi cùng provider là dùng chung
        assert!(shares_quota_with_coordinator(
            "agy:mystery",
            "agy:gemini-flash-low"
        ));
        assert!(!shares_quota_with_coordinator(
            CLAUDE,
            "agy:claude-sonnet-5-5"
        ));
    }

    #[test]
    fn agy_accounts_never_share_quota() {
        // Điều phối viên ở tài khoản chính, worker ở Dev (và ngược lại): hạn mức độc lập
        assert!(!shares_quota_with_coordinator(
            "agy:gemini-4-neon-high",
            "agy:gemini-4-neon-high@sb-dev"
        ));
        assert!(!shares_quota_with_coordinator(
            "agy:gemini-4-neon-high@sb-dev",
            "agy:gemini-4-neon-high"
        ));
        assert!(!shares_quota_with_coordinator(
            "agy:gemini-4-neon-high@sb-a",
            "agy:gemini-4-neon-high@sb-b"
        ));
        // Cùng tài khoản và cùng họ: dùng chung
        assert!(shares_quota_with_coordinator(
            "agy:gemini-4-neon-high@sb-dev",
            "agy:gemini-flash-low@sb-dev"
        ));
        // Ngưỡng chỉ chặn model cùng tài khoản với điều phối viên
        let low = CeilingState {
            ceiling_pct: 20,
            remaining_pct: Some(1),
        };
        assert!(evaluate(
            "agy:gemini-4-neon-high@sb-dev",
            &low,
            "agy:gemini-flash-low@sb-dev"
        )
        .is_some());
        assert!(evaluate(
            "agy:gemini-4-neon-high@sb-dev",
            &low,
            "agy:gemini-flash-low"
        )
        .is_none());
    }

    #[test]
    fn five_hour_window_ignores_the_account_suffix_of_the_model() {
        let groups = vec![group("Gemini Models", vec![bucket("g5", "5h", 40.0, "")])];
        assert_eq!(
            five_hour_remaining_in(&groups, "agy:gemini-4-neon-high@sb-dev", Utc::now()),
            Some(40)
        );
    }

    #[test]
    fn report_lists_sandbox_account_with_its_own_quota() {
        let mut settings = report_settings(20);
        settings.models.push(rule("agy:gemini-4-neon-high@sb-dev"));
        let mut reports = report_reports(80.0);
        reports.agy_sandbox = vec![SandboxQuota {
            account_id: "sb-dev".into(),
            label: "Dev".into(),
            report: report(
                "agy",
                vec![group("Gemini Models", vec![bucket("g5", "5h", 33.0, "")])],
            ),
        }];
        let inputs = report_inputs(&[
            CLAUDE_WORKER,
            "agy:gemini-4-neon-high",
            "agy:gemini-4-neon-high@sb-dev",
        ]);
        let v = build_report(&settings, &reports, &inputs, Utc::now());
        // Dòng riêng cho tài khoản Dev, quota độc lập với tài khoản chính (90%)
        let dev = provider(&v, "agy@sb-dev-gemini");
        assert_eq!(dev["label"], "Agy · Dev · Gemini Models");
        assert_eq!(dev["remainingPct"], 33);
        assert_eq!(provider(&v, "agy-gemini")["remainingPct"], 90);
        let models = v["models"].as_array().unwrap();
        let dev_model = models
            .iter()
            .find(|m| m["model"] == "agy:gemini-4-neon-high@sb-dev")
            .unwrap();
        assert_eq!(dev_model["remainingPct"], 33);
        assert_eq!(dev_model["available"], true);
    }

    #[test]
    fn claude_and_codex_accounts_never_share_quota() {
        for (main, sandbox, other) in [
            (
                "claude-cli:claude-opus-5-5-high",
                "claude-cli:claude-opus-5-5-high@sb-dev",
                "claude-cli:claude-haiku-5-5-low@sb-dev",
            ),
            (
                "codex:gpt-6-sol-high",
                "codex:gpt-6-sol-high@sb-dev",
                "codex:gpt-6-luna-low@sb-dev",
            ),
        ] {
            // Khác tài khoản (chính ↔ sandbox, sandbox ↔ sandbox khác): hạn mức độc lập
            assert!(!shares_quota_with_coordinator(main, sandbox));
            assert!(!shares_quota_with_coordinator(sandbox, main));
            assert!(!shares_quota_with_coordinator(
                sandbox,
                &sandbox.replace("sb-dev", "sb-other")
            ));
            // Cùng tài khoản: dùng chung, kể cả tài khoản chính
            assert!(shares_quota_with_coordinator(sandbox, other));
            assert!(shares_quota_with_coordinator(main, main));
            // Khác provider thì vẫn không dùng chung
            assert!(!shares_quota_with_coordinator(
                sandbox,
                "agy:gemini-4-neon-high@sb-dev"
            ));
            // Ngưỡng chỉ chặn model cùng tài khoản với điều phối viên
            let low = CeilingState {
                ceiling_pct: 20,
                remaining_pct: Some(1),
            };
            assert!(evaluate(sandbox, &low, other).is_some());
            assert!(evaluate(sandbox, &low, main).is_none());
            assert!(evaluate(main, &low, sandbox).is_none());
        }
    }

    #[test]
    fn five_hour_window_ignores_account_suffix_for_claude_and_codex() {
        let claude = vec![group(
            "Claude Code",
            vec![bucket("five_hour", "5h", 61.0, "")],
        )];
        assert_eq!(
            five_hour_remaining_in(
                &claude,
                "claude-cli:claude-opus-5-5-high@sb-dev",
                Utc::now()
            ),
            Some(61)
        );
        let codex = vec![group("Codex", vec![bucket("five_hour", "5h", 47.0, "")])];
        assert_eq!(
            five_hour_remaining_in(&codex, "codex:gpt-6-sol-high@sb-dev", Utc::now()),
            Some(47)
        );
    }

    #[test]
    fn report_lists_claude_and_codex_sandbox_accounts_with_their_own_quota() {
        let mut settings = report_settings(20);
        settings
            .models
            .push(rule("claude-cli:claude-haiku-5-5-low@sb-cl"));
        settings.models.push(rule("codex:gpt-6-sol-high@sb-cx"));
        let mut reports = report_reports(80.0);
        reports.claude_sandbox = vec![SandboxQuota {
            account_id: "sb-cl".into(),
            label: "Claude phụ".into(),
            report: report(
                "claude",
                vec![group(
                    "Claude Code",
                    vec![bucket("five_hour", "5h", 33.0, "")],
                )],
            ),
        }];
        reports.codex_sandbox = vec![SandboxQuota {
            account_id: "sb-cx".into(),
            label: "Codex phụ".into(),
            report: report(
                "codex",
                vec![group("Codex", vec![bucket("five_hour", "5h", 12.0, "")])],
            ),
        }];
        // Điều phối viên ở tài khoản chính (Claude, còn 80%)
        let inputs = report_inputs(&[
            CLAUDE_WORKER,
            "claude-cli:claude-haiku-5-5-low@sb-cl",
            "codex:gpt-6-sol-high@sb-cx",
        ]);
        let v = build_report(&settings, &reports, &inputs, Utc::now());

        let claude_sb = provider(&v, "claude-cli@sb-cl");
        assert_eq!(claude_sb["label"], "Claude · Claude phụ");
        assert_eq!(claude_sb["remainingPct"], 33);
        assert_eq!(claude_sb["sharedWithCoordinator"], false);
        assert_eq!(claude_sb["blockedByCeiling"], false);
        let codex_sb = provider(&v, "codex@sb-cx");
        assert_eq!(codex_sb["label"], "Codex · Codex phụ");
        assert_eq!(codex_sb["remainingPct"], 12);
        assert_eq!(codex_sb["sharedWithCoordinator"], false);
        // Dòng của tài khoản chính không bị lẫn số của sandbox
        let main = provider(&v, "claude-cli");
        assert_eq!(main["remainingPct"], 80);
        assert_eq!(main["sharedWithCoordinator"], true);
        assert_eq!(main["runningTasks"], 1);
        // Mỗi model đọc quota của đúng tài khoản
        let remaining = |model: &str| {
            v["models"]
                .as_array()
                .unwrap()
                .iter()
                .find(|m| m["model"] == model)
                .unwrap()["remainingPct"]
                .clone()
        };
        assert_eq!(remaining(CLAUDE_WORKER), 80);
        assert_eq!(remaining("claude-cli:claude-haiku-5-5-low@sb-cl"), 33);
        assert_eq!(remaining("codex:gpt-6-sol-high@sb-cx"), 12);
    }

    #[test]
    fn sandbox_coordinator_blocks_only_its_own_account_row() {
        let mut settings = report_settings(20);
        settings
            .models
            .push(rule("claude-cli:claude-haiku-5-5-low@sb-cl"));
        let mut reports = report_reports(80.0);
        reports.claude_sandbox = vec![SandboxQuota {
            account_id: "sb-cl".into(),
            label: "Claude phụ".into(),
            report: report(
                "claude",
                vec![group(
                    "Claude Code",
                    vec![bucket("five_hour", "5h", 5.0, "")],
                )],
            ),
        }];
        let mut inputs = report_inputs(&["claude-cli:claude-haiku-5-5-low@sb-cl"]);
        inputs.coordinator_model = "claude-cli:claude-opus-5-5-high@sb-cl".into();
        let v = build_report(&settings, &reports, &inputs, Utc::now());
        let sb = provider(&v, "claude-cli@sb-cl");
        assert_eq!(sb["sharedWithCoordinator"], true);
        assert_eq!(sb["blockedByCeiling"], true);
        // Tài khoản chính còn 80% và không chung quota với điều phối viên sandbox
        let main = provider(&v, "claude-cli");
        assert_eq!(main["sharedWithCoordinator"], false);
        assert_eq!(main["blockedByCeiling"], false);
    }

    #[test]
    fn five_hour_window_remaining_is_read_per_provider() {
        let now = Utc::now();
        let claude = vec![group(
            "Claude Code",
            vec![
                bucket("seven_day", "weekly", 10.0, ""),
                bucket("five_hour", "5h", 72.0, ""),
            ],
        )];
        assert_eq!(five_hour_remaining_in(&claude, CLAUDE, now), Some(72));

        let agy = vec![
            group(
                "Gemini Models",
                vec![
                    bucket("g5", "5h", 40.0, ""),
                    bucket("gw", "weekly", 5.0, ""),
                ],
            ),
            group("Claude and GPT models", vec![bucket("c5", "5h", 90.0, "")]),
        ];
        assert_eq!(
            five_hour_remaining_in(&agy, "agy:gemini-4-neon-high", now),
            Some(40)
        );
        assert_eq!(
            five_hour_remaining_in(&agy, "agy:claude-sonnet-5-5", now),
            Some(90)
        );
        assert_eq!(five_hour_remaining_in(&[], CLAUDE, now), None);
        let only_weekly = vec![group("x", vec![bucket("seven_day", "weekly", 1.0, "")])];
        assert_eq!(five_hour_remaining_in(&only_weekly, CLAUDE, now), None);
    }

    #[test]
    fn window_past_its_reset_counts_as_full_remaining() {
        let now = Utc::now();
        let past = (now - chrono::Duration::minutes(5)).to_rfc3339();
        let future = (now + chrono::Duration::minutes(5)).to_rfc3339();
        let groups =
            |reset: &str| vec![group("Gemini Models", vec![bucket("g5", "5h", 0.0, reset)])];
        assert_eq!(
            five_hour_remaining_in(&groups(&past), "agy:gemini-4-neon-high", now),
            Some(100)
        );
        assert_eq!(
            five_hour_remaining_in(&groups(&future), "agy:gemini-4-neon-high", now),
            Some(0)
        );
        let reset_state = state(
            20,
            five_hour_remaining_in(&groups(&past), "agy:gemini-4-neon-high", now),
        );
        assert!(evaluate(
            "agy:gemini-4-neon-high",
            &reset_state,
            "agy:gemini-flash-low"
        )
        .is_none());
        let active_state = state(
            20,
            five_hour_remaining_in(&groups(&future), "agy:gemini-4-neon-high", now),
        );
        assert_eq!(
            evaluate(
                "agy:gemini-4-neon-high",
                &active_state,
                "agy:gemini-flash-low"
            ),
            Some(CeilingHit {
                remaining: 0,
                ceiling: 20
            })
        );
    }

    #[test]
    fn messages_are_vietnamese_and_consistent_in_remaining_semantics() {
        let hit = CeilingHit {
            remaining: 15,
            ceiling: 20,
        };
        assert_eq!(
            hit.selection_reason(),
            "cùng CLI điều phối, quota 5h còn lại 15% < mức tối thiểu 20%"
        );
        assert_eq!(
            hit.reason(),
            "cùng CLI điều phối, quota 5h còn lại 15% < mức tối thiểu 20%"
        );
        assert_eq!(
            hit.table_status(),
            "Bỏ qua (cùng CLI điều phối, quota 5h còn lại 15% < mức tối thiểu 20%)"
        );
        let err = hit.explicit_error("claude-cli:x");
        assert_eq!(
            err,
            "Model claude-cli:x bị chặn: cùng CLI với điều phối viên và quota 5h còn lại 15% < mức tối thiểu 20%. \
Chọn model của CLI khác."
        );
        assert!(hit.selection_reason().contains(CEILING_ERROR_MARK));
        assert!(err.contains(CEILING_ERROR_MARK));
    }

    #[test]
    fn disabled_ceiling_skips_reading_quota() {
        let settings = DelegationSettings::default();
        assert_eq!(settings.coordinator_quota_ceiling_pct, 0);
        assert_eq!(state_for(&settings, CLAUDE), CeilingState::default());
        assert!(ceiling_block(&settings, CLAUDE, CLAUDE_WORKER).is_none());
        assert!(explicit_model_error(&settings, "root", CLAUDE_WORKER).is_none());
    }

    // ---- delegate_quota (build_report) ----

    fn rule(model: &str) -> crate::models::DelegationModelRule {
        crate::models::DelegationModelRule {
            model: model.into(),
            enabled: true,
            role_hint: String::new(),
            max_concurrent: 2,
            skip_when_quota_below_pct: None,
            complexities: Vec::new(),
        }
    }

    fn report(provider: &str, groups: Vec<ModelQuotaGroup>) -> QuotaReport {
        QuotaReport {
            provider: provider.into(),
            groups,
            error: String::new(),
            verification_url: String::new(),
        }
    }

    fn report_settings(ceiling: u8) -> DelegationSettings {
        DelegationSettings {
            coordinator_quota_ceiling_pct: ceiling,
            models: vec![rule(CLAUDE_WORKER), rule("agy:gemini-4-neon-high")],
            ..DelegationSettings::default()
        }
    }

    fn report_reports(claude_remaining: f64) -> ProviderReports {
        ProviderReports {
            claude: Some(report(
                "claude",
                vec![group(
                    "Claude Code",
                    vec![
                        bucket("five_hour", "5h", claude_remaining, ""),
                        bucket("seven_day", "weekly", 50.0, ""),
                    ],
                )],
            )),
            agy: Some(report(
                "agy",
                vec![group("Gemini Models", vec![bucket("g5", "5h", 90.0, "")])],
            )),
            codex: None,
            agy_sandbox: Vec::new(),
            claude_sandbox: Vec::new(),
            codex_sandbox: Vec::new(),
        }
    }

    fn report_inputs(available: &[&str]) -> ReportInputs {
        ReportInputs {
            coordinator_model: CLAUDE.into(),
            running_task_models: vec![CLAUDE_WORKER.into()],
            available: available.iter().map(|m| m.to_string()).collect(),
            ..ReportInputs::default()
        }
    }

    fn provider<'a>(v: &'a serde_json::Value, id: &str) -> &'a serde_json::Value {
        v["providers"]
            .as_array()
            .unwrap()
            .iter()
            .find(|p| p["provider"] == id)
            .unwrap()
    }

    #[test]
    fn report_with_ceiling_zero_blocks_nothing() {
        let v = build_report(
            &report_settings(0),
            &report_reports(2.0),
            &report_inputs(&[CLAUDE_WORKER, "agy:gemini-4-neon-high"]),
            Utc::now(),
        );
        assert_eq!(v["ceilingPct"], 0);
        assert_eq!(v["coordinatorModel"], CLAUDE);
        let claude = provider(&v, "claude-cli");
        assert_eq!(claude["blockedByCeiling"], false);
        assert_eq!(claude["remainingPct"], 2);
        assert_eq!(claude["fiveHour"]["remainingPct"], 2);
        assert_eq!(claude["fiveHour"]["usedPct"], 98);
        assert_eq!(claude["weekly"]["usedPct"], 50);
        assert_eq!(claude["sharedWithCoordinator"], true);
        assert_eq!(claude["runningTasks"], 1);
        assert_eq!(provider(&v, "agy-gemini")["runningTasks"], 0);
        assert_eq!(provider(&v, "agy-gemini")["remainingPct"], 90);
        assert_eq!(v["models"][0]["available"], true);
        assert_eq!(v["models"][0]["remainingPct"], 2);
    }

    #[test]
    fn report_with_ceiling_blocks_only_coordinator_cli_and_explains_models() {
        // Còn 15% < mức tối thiểu 20%: chặn CLI điều phối
        let v = build_report(
            &report_settings(20),
            &report_reports(15.0),
            &report_inputs(&["agy:gemini-4-neon-high"]),
            Utc::now(),
        );
        let claude = provider(&v, "claude-cli");
        assert_eq!(claude["blockedByCeiling"], true);
        assert_eq!(claude["remainingPct"], 15);
        assert_eq!(
            claude["reason"].as_str().unwrap(),
            "cùng CLI điều phối, quota 5h còn lại 15% < mức tối thiểu 20%"
        );
        assert!(claude["reason"]
            .as_str()
            .unwrap()
            .contains(CEILING_ERROR_MARK));
        let agy = provider(&v, "agy-gemini");
        assert_eq!(agy["blockedByCeiling"], false);
        assert_eq!(agy["sharedWithCoordinator"], false);
        assert_eq!(agy["remainingPct"], 90);
        assert_eq!(v["models"][0]["available"], false);
        assert_eq!(v["models"][0]["remainingPct"], 15);
        assert!(v["models"][0]["reason"]
            .as_str()
            .unwrap()
            .contains(CEILING_ERROR_MARK));
        assert_eq!(v["models"][1]["available"], true);
        assert_eq!(v["models"][1]["remainingPct"], 90);
        let advice = v["advice"].as_array().unwrap();
        assert!(advice.iter().any(|a| a
            .as_str()
            .unwrap()
            .contains("còn lại 15% < mức tối thiểu 20%")));
        assert!(advice
            .iter()
            .any(|a| a.as_str().unwrap().contains("cổng chặn")));

        // Còn 72% >= mức tối thiểu 20%: không chặn, advice báo còn dùng được
        let ok = build_report(
            &report_settings(20),
            &report_reports(72.0),
            &report_inputs(&[CLAUDE_WORKER, "agy:gemini-4-neon-high"]),
            Utc::now(),
        );
        let claude_ok = provider(&ok, "claude-cli");
        assert_eq!(claude_ok["blockedByCeiling"], false);
        assert_eq!(claude_ok["remainingPct"], 72);
        assert_eq!(ok["models"][0]["available"], true);
        assert_eq!(ok["models"][0]["remainingPct"], 72);
        assert!(ok["advice"].as_array().unwrap().iter().any(|a| {
            let s = a.as_str().unwrap();
            s.contains("còn lại 72% (mức tối thiểu 20%): còn dùng được")
        }));
    }

    #[test]
    fn report_without_quota_data_has_null_windows_and_never_blocks() {
        let v = build_report(
            &report_settings(20),
            &ProviderReports::default(),
            &report_inputs(&[CLAUDE_WORKER]),
            Utc::now(),
        );
        let claude = provider(&v, "claude-cli");
        assert!(claude["fiveHour"].is_null());
        assert!(claude["weekly"].is_null());
        assert!(claude["remainingPct"].is_null());
        assert_eq!(claude["blockedByCeiling"], false);
        assert!(v["models"][0]["quotaPct"].is_null());
        assert!(v["models"][0]["remainingPct"].is_null());
    }

    #[test]
    fn opencode_models_never_blocked_by_ceiling_and_appear_in_delegate_quota() {
        let oc = "opencode:opencode/deepseek-v4.1-flash-free#low";
        let mut settings = report_settings(20);
        settings.models.push(crate::models::DelegationModelRule {
            model: oc.to_string(),
            enabled: true,
            role_hint: "backend".to_string(),
            max_concurrent: 2,
            skip_when_quota_below_pct: Some(50),
            complexities: vec!["small".to_string()],
        });
        let mut inputs = report_inputs(&[oc, "agy:gemini-4-neon-high"]);
        inputs.running_task_models.push(oc.to_string());
        inputs.running_by_model.insert(oc.to_string(), 1);

        // Điều phối viên Claude chạm ngưỡng (còn 15% < 20%): model OpenCode vẫn khả dụng, không bị chặn
        let v = build_report(&settings, &report_reports(15.0), &inputs, Utc::now());
        let oc_provider = provider(&v, "opencode");
        assert_eq!(oc_provider["label"], "OpenCode");
        assert_eq!(oc_provider["sharedWithCoordinator"], false);
        assert_eq!(oc_provider["runningTasks"], 1);
        assert_eq!(oc_provider["blockedByCeiling"], false);
        assert!(oc_provider["fiveHour"].is_null());
        assert!(oc_provider["weekly"].is_null());

        let oc_model = v["models"]
            .as_array()
            .unwrap()
            .iter()
            .find(|m| m["model"] == oc)
            .unwrap();
        assert_eq!(oc_model["available"], true);
        assert!(oc_model["quotaPct"].is_null());
        assert!(oc_model["remainingPct"].is_null());
        assert_eq!(oc_model["running"], 1);
        assert_eq!(oc_model["maxConcurrent"], 2);
        assert!(evaluate(
            "claude-cli:claude-opus-5-5-high",
            &CeilingState {
                ceiling_pct: 20,
                remaining_pct: Some(5),
            },
            oc,
        )
        .is_none());
        assert!(evaluate(
            oc,
            &CeilingState {
                ceiling_pct: 20,
                remaining_pct: None,
            },
            oc,
        )
        .is_none());
    }
}
