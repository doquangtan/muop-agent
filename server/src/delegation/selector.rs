//! Chọn model theo thứ tự priority trong `DelegationSettings` (hàm thuần dễ unit test).

use crate::models::{DelegationModelRule, DelegationSettings};
use std::collections::{HashMap, HashSet};

/// Thông tin động tại thời điểm chọn model.
#[derive(Debug, Clone, Default)]
pub struct SelectionContext {
    /// Số task đang chạy theo `model` id.
    pub running_by_model: HashMap<String, u32>,
    /// Phần trăm quota còn lại (0..=100) theo `model` id (nếu có dữ liệu).
    pub quota_pct_by_model: HashMap<String, u8>,
    /// Các model đã thử và thất bại trong cùng `task_id`.
    pub attempted: HashSet<String>,
    /// Model caller chỉ định rõ (nếu có).
    pub requested_model: String,
    /// Lọc ưu tiên theo `role_hint` (nếu có).
    pub preferred_role_hint: String,
    /// Độ khó của task/wave (`"small"` | `"medium"` | `"large"` | rỗng).
    pub complexity: String,
    /// Model của điều phối viên (rỗng = không kiểm tra ngưỡng quota 5h còn lại tối thiểu).
    pub coordinator_model: String,
    /// Mức quota 5h còn lại tối thiểu và quota 5h còn lại hiện tại của điều phối viên (`ceiling_pct == 0` = tắt).
    pub ceiling: super::quota_guard::CeilingState,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SelectionError {
    Disabled,
    NoModelsConfigured,
    AllModelsUnavailable(String),
}

impl SelectionError {
    pub fn message(&self) -> String {
        match self {
            Self::Disabled => "Tính năng điều phối đa model đang tắt trong Cài đặt.".to_string(),
            Self::NoModelsConfigured => {
                "Chưa cấu hình danh sách model ưu tiên trong Cài đặt → Điều phối model.".to_string()
            }
            Self::AllModelsUnavailable(reason) => {
                format!("Không còn model khả dụng theo thứ tự priority ({reason}).")
            }
        }
    }
}

fn role_match_score(rule: &DelegationModelRule, hint: &str) -> u8 {
    let h = hint.trim().to_ascii_lowercase();
    if h.is_empty() {
        return 1;
    }
    let mut best = 0u8;
    for raw in rule.role_hint.split([',', ';', '|']) {
        let token = raw.trim().to_ascii_lowercase();
        if token.is_empty() {
            continue;
        }
        if token == h {
            return 3; // khớp chính xác toàn cụm (vd. "backend level 1")
        }
        if token == "general" || token == "all" {
            best = best.max(1);
            continue;
        }
        // Khớp từ đầu hoặc nguyên từ khi caller truyền vai trò ngắn (vd. "backend" khớp "backend level 1"),
        // KHÔNG tách token theo dấu cách để tránh "level" / "1" khớp chéo giữa frontend và backend.
        if token.starts_with(&format!("{h} ")) {
            best = best.max(2);
        }
    }
    best
}

/// Model bị chặn do quota 5h còn lại của điều phối viên thấp hơn mức tối thiểu (cùng CLI, còn lại < mức tối thiểu).
fn ceiling_hit(model: &str, ctx: &SelectionContext) -> Option<super::quota_guard::CeilingHit> {
    super::quota_guard::evaluate(&ctx.coordinator_model, &ctx.ceiling, model)
}

/// Lỗi từ chối khi caller chỉ định rõ `model` mà ngưỡng quota 5h còn lại tối thiểu đang chặn (`None` = được phép).
pub fn explicit_block(ctx: &SelectionContext, model: &str) -> Option<String> {
    let model = model.trim();
    if model.is_empty() {
        return None;
    }
    ceiling_hit(model, ctx).map(|hit| hit.explicit_error(model))
}

fn check_rule_available(rule: &DelegationModelRule, ctx: &SelectionContext) -> Result<(), String> {
    if !rule.enabled {
        return Err("đang tắt".to_string());
    }
    if ctx.attempted.contains(&rule.model) {
        return Err("đã thử trước đó".to_string());
    }
    let running = ctx.running_by_model.get(&rule.model).copied().unwrap_or(0);
    let max_c = rule.max_concurrent.max(1);
    if running >= max_c {
        return Err(format!("đang bận {running}/{max_c}"));
    }
    if let Some(hit) = ceiling_hit(&rule.model, ctx) {
        return Err(hit.selection_reason());
    }
    if let Some(min_pct) = rule.skip_when_quota_below_pct {
        if let Some(cur_pct) = ctx.quota_pct_by_model.get(&rule.model).copied() {
            if cur_pct < min_pct {
                return Err(format!("quota {cur_pct}% < {min_pct}%"));
            }
        }
    }
    Ok(())
}

fn complexity_matches(rule: &DelegationModelRule, complexity: &str) -> bool {
    let c = complexity.trim().to_ascii_lowercase();
    if c.is_empty() {
        return false;
    }
    rule.complexities
        .iter()
        .any(|item| item.trim().eq_ignore_ascii_case(&c))
}

/// Chọn model tốt nhất theo thứ tự priority:
/// 1. Nếu caller truyền `requested_model` và chưa thử → ưu tiên dùng model đó.
/// 2. Nếu có `complexity` → ưu tiên model trong bảng Priority được gán độ khó wave đó
///    (trong cùng độ khó ưu tiên thêm `role_hint`, rồi theo thứ tự Priority).
/// 3. Nếu có `preferred_role_hint` → duyệt các model khớp hint theo priority.
/// 4. Sau đó duyệt toàn bộ model còn lại theo priority (nếu không tìm thấy model khớp hint).
pub fn select_next_model(
    settings: &DelegationSettings,
    ctx: &SelectionContext,
) -> Result<String, SelectionError> {
    if !settings.enabled {
        return Err(SelectionError::Disabled);
    }
    let req = ctx.requested_model.trim();
    if settings.models.is_empty() && req.is_empty() && settings.complexity_models.is_empty() {
        return Err(SelectionError::NoModelsConfigured);
    }
    if !req.is_empty() && !ctx.attempted.contains(req) {
        if let Some(rule) = settings.models.iter().find(|r| r.model == req) {
            if check_rule_available(rule, ctx).is_ok() {
                return Ok(rule.model.clone());
            }
        } else if ceiling_hit(req, ctx).is_none() {
            return Ok(req.to_string());
        }
    }

    let comp = ctx.complexity.trim().to_ascii_lowercase();
    let hint = ctx.preferred_role_hint.trim();
    if !comp.is_empty() {
        // Ưu tiên các rule trong bảng Priority có tick đúng độ khó wave này
        // (khớp thêm role_hint nếu có: score 3 -> 2 -> 1 -> 0).
        let scores: &[u8] = if hint.is_empty() { &[0] } else { &[3, 2, 1, 0] };
        for &min_score in scores {
            for rule in &settings.models {
                if complexity_matches(rule, &comp)
                    && role_match_score(rule, hint) >= min_score
                    && check_rule_available(rule, ctx).is_ok()
                {
                    return Ok(rule.model.clone());
                }
            }
        }
        // Tương thích ngược nếu còn complexity_models cũ trong DB
        if let Some(mapped) = settings.complexity_models.get(&comp) {
            let mapped = mapped.trim();
            if !mapped.is_empty() && !ctx.attempted.contains(mapped) {
                if let Some(rule) = settings.models.iter().find(|r| r.model == mapped) {
                    if check_rule_available(rule, ctx).is_ok() {
                        return Ok(rule.model.clone());
                    }
                } else if ceiling_hit(mapped, ctx).is_none() {
                    return Ok(mapped.to_string());
                }
            }
        }
    }

    if !hint.is_empty() {
        // Ưu tiên khớp chính xác cụm (3) → khớp đầu cụm (2) → general/all (1),
        // trong cùng mức điểm thì lấy theo thứ tự Priority.
        for min_score in [3u8, 2u8, 1u8] {
            for rule in &settings.models {
                if role_match_score(rule, hint) >= min_score
                    && check_rule_available(rule, ctx).is_ok()
                {
                    return Ok(rule.model.clone());
                }
            }
        }
    }

    let mut reasons = Vec::new();
    for rule in &settings.models {
        match check_rule_available(rule, ctx) {
            Ok(()) => return Ok(rule.model.clone()),
            Err(r) => reasons.push(format!("{}: {r}", rule.model)),
        }
    }

    if reasons.is_empty() {
        Err(SelectionError::NoModelsConfigured)
    } else {
        Err(SelectionError::AllModelsUnavailable(reasons.join("; ")))
    }
}

/// Các model còn khả dụng, giữ nguyên thứ tự priority của cấu hình.
/// `root` là conversation gốc của cây: dùng để lọc model bị ngưỡng quota 5h còn lại tối thiểu của điều phối viên chặn.
pub fn suggest_models(
    settings: &DelegationSettings,
    excluded: &HashSet<String>,
    root: &str,
) -> Vec<String> {
    if !settings.enabled || settings.models.is_empty() {
        return Vec::new();
    }
    let mut ctx = SelectionContext {
        running_by_model: super::running_by_model_map(settings),
        quota_pct_by_model: super::current_quota_pct_map(),
        attempted: excluded.clone(),
        ..SelectionContext::default()
    };
    super::quota_guard::apply_to_context(&mut ctx, settings, root);
    available_models(settings, &ctx)
}

fn available_models(settings: &DelegationSettings, ctx: &SelectionContext) -> Vec<String> {
    if !settings.enabled {
        return Vec::new();
    }
    settings
        .models
        .iter()
        .filter(|rule| check_rule_available(rule, ctx).is_ok())
        .map(|rule| rule.model.clone())
        .collect()
}

/// Kiểm tra nhanh lỗi có nên tự fallback sang model ưu tiên tiếp theo không.
pub fn is_fallback_error(err: &str) -> bool {
    let lower = err.to_ascii_lowercase();
    crate::chat::retry::is_rate_limit_error(err)
        || lower.contains("resource_exhausted")
        || lower.contains("quota")
        || lower.contains("rate limit")
        || lower.contains("429")
        || lower.contains("overloaded")
        || lower.contains("capacity")
        || lower.contains("không thể khởi chạy")
        || lower.contains("không tìm thấy")
        || lower.contains("không khởi động được opencode")
        || lower.contains("không liên lạc được với opencode")
        || lower.contains("provider.no-route")
        || lower.contains("model unavailable")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rule(
        model: &str,
        enabled: bool,
        role_hint: &str,
        max_c: u32,
        min_q: Option<u8>,
    ) -> DelegationModelRule {
        DelegationModelRule {
            model: model.to_string(),
            enabled,
            role_hint: role_hint.to_string(),
            max_concurrent: max_c,
            skip_when_quota_below_pct: min_q,
            complexities: Vec::new(),
        }
    }

    #[test]
    fn suggestions_follow_priority_and_exclude_busy_low_quota_and_tried_models() {
        let settings = DelegationSettings {
            models: vec![
                rule("first", true, "general", 1, Some(25)),
                rule("busy", true, "general", 1, None),
                rule("low", true, "general", 2, Some(30)),
                rule("tried", true, "general", 2, None),
                rule("off", false, "general", 2, None),
                rule("last", true, "backend", 2, None),
            ],
            ..Default::default()
        };
        let ctx = SelectionContext {
            running_by_model: HashMap::from([("busy".to_string(), 1)]),
            quota_pct_by_model: HashMap::from([("first".to_string(), 25), ("low".to_string(), 29)]),
            attempted: HashSet::from(["tried".to_string()]),
            preferred_role_hint: "backend".to_string(),
            ..Default::default()
        };
        assert_eq!(available_models(&settings, &ctx), ["first", "last"]);
    }

    #[test]
    fn codex_models_follow_priority_like_other_providers() {
        let s = DelegationSettings {
            models: vec![
                rule("codex:gpt-6-sol-high", true, "", 1, None),
                rule("claude-cli:sonnet", true, "", 2, None),
            ],
            ..Default::default()
        };
        let mut ctx = SelectionContext::default();
        assert_eq!(select_next_model(&s, &ctx).unwrap(), "codex:gpt-6-sol-high");
        // Codex đang bận hết slot thì chuyển sang model kế tiếp theo priority
        ctx.running_by_model
            .insert("codex:gpt-6-sol-high".into(), 1);
        assert_eq!(select_next_model(&s, &ctx).unwrap(), "claude-cli:sonnet");
    }

    #[test]
    fn picks_first_enabled_model_by_priority() {
        let s = DelegationSettings {
            models: vec![
                rule("claude-cli:opus", false, "", 2, None),
                rule("claude-cli:sonnet", true, "backend", 2, None),
                rule("agy:gemini-2.5-pro", true, "frontend", 2, None),
            ],
            ..Default::default()
        };
        assert_eq!(
            select_next_model(&s, &SelectionContext::default()).unwrap(),
            "claude-cli:sonnet"
        );
    }

    #[test]
    fn skips_busy_and_low_quota_models() {
        let s = DelegationSettings {
            models: vec![
                rule("claude-cli:sonnet", true, "", 1, Some(20)),
                rule("agy:gemini-2.5-pro", true, "", 2, Some(30)),
                rule("claude-cli:haiku", true, "", 2, None),
            ],
            ..Default::default()
        };
        let mut ctx = SelectionContext::default();
        ctx.running_by_model.insert("claude-cli:sonnet".into(), 1);
        ctx.quota_pct_by_model
            .insert("agy:gemini-2.5-pro".into(), 15);
        assert_eq!(select_next_model(&s, &ctx).unwrap(), "claude-cli:haiku");
    }

    #[test]
    fn prefers_role_hint_then_falls_back_to_any() {
        let s = DelegationSettings {
            models: vec![
                rule("claude-cli:sonnet", true, "backend", 2, None),
                rule("agy:gemini-2.5-pro", true, "frontend, ui", 2, None),
            ],
            ..Default::default()
        };
        let ctx = SelectionContext {
            preferred_role_hint: "frontend".into(),
            ..Default::default()
        };
        assert_eq!(select_next_model(&s, &ctx).unwrap(), "agy:gemini-2.5-pro");

        let ctx_other = SelectionContext {
            preferred_role_hint: "devops".into(),
            ..Default::default()
        };
        assert_eq!(
            select_next_model(&s, &ctx_other).unwrap(),
            "claude-cli:sonnet"
        );
    }

    #[test]
    fn skips_attempted_model_during_fallback() {
        let s = DelegationSettings {
            models: vec![
                rule("claude-cli:sonnet", true, "", 2, None),
                rule("agy:gemini-2.5-pro", true, "", 2, None),
            ],
            ..Default::default()
        };
        let mut ctx = SelectionContext::default();
        ctx.attempted.insert("claude-cli:sonnet".into());
        assert_eq!(select_next_model(&s, &ctx).unwrap(), "agy:gemini-2.5-pro");
    }

    #[test]
    fn matches_multi_word_role_hints_without_cross_matching_level_tokens() {
        let s = DelegationSettings {
            models: vec![
                rule("agy:gemini-helium-high", true, "frontend level 1", 2, None),
                rule(
                    "claude-cli:claude-haiku-5-5-high",
                    true,
                    "backend level 1",
                    2,
                    None,
                ),
                rule("agy:gemini-4-neon-high", true, "frontend level 2", 2, None),
                rule(
                    "claude-cli:claude-sonnet-5-5-high",
                    true,
                    "backend level 2",
                    2,
                    None,
                ),
            ],
            ..Default::default()
        };
        let ctx_be1 = SelectionContext {
            preferred_role_hint: "backend level 1".into(),
            ..Default::default()
        };
        assert_eq!(
            select_next_model(&s, &ctx_be1).unwrap(),
            "claude-cli:claude-haiku-5-5-high"
        );
        let ctx_be = SelectionContext {
            preferred_role_hint: "backend".into(),
            ..Default::default()
        };
        assert_eq!(
            select_next_model(&s, &ctx_be).unwrap(),
            "claude-cli:claude-haiku-5-5-high"
        );
        let ctx_be2 = SelectionContext {
            preferred_role_hint: "backend level 2".into(),
            ..Default::default()
        };
        assert_eq!(
            select_next_model(&s, &ctx_be2).unwrap(),
            "claude-cli:claude-sonnet-5-5-high"
        );
        let ctx_fe2 = SelectionContext {
            preferred_role_hint: "frontend level 2".into(),
            ..Default::default()
        };
        assert_eq!(
            select_next_model(&s, &ctx_fe2).unwrap(),
            "agy:gemini-4-neon-high"
        );
    }

    #[test]
    fn picks_model_tagged_with_wave_complexity_in_priority_order() {
        let mut haiku_high = rule("claude-cli:claude-haiku-5-5-high", true, "backend", 1, None);
        haiku_high.complexities = vec!["large".to_string()];
        let mut sonnet_high = rule(
            "claude-cli:claude-sonnet-5-5-high",
            true,
            "frontend",
            2,
            None,
        );
        sonnet_high.complexities = vec!["large".to_string(), "medium".to_string()];
        let mut flash_low = rule("agy:gemini-flash-low", true, "", 2, None);
        flash_low.complexities = vec!["small".to_string()];

        let s = DelegationSettings {
            models: vec![flash_low, haiku_high, sonnet_high],
            ..Default::default()
        };

        // Wave large -> ưu tiên Haiku High (#2, khớp đầu tiên có large)
        let ctx_large = SelectionContext {
            complexity: "large".into(),
            ..Default::default()
        };
        assert_eq!(
            select_next_model(&s, &ctx_large).unwrap(),
            "claude-cli:claude-haiku-5-5-high"
        );

        // Wave large + role frontend -> ưu tiên Sonnet High (vừa khớp large vừa khớp role_hint)
        let ctx_large_fe = SelectionContext {
            complexity: "large".into(),
            preferred_role_hint: "frontend".into(),
            ..Default::default()
        };
        assert_eq!(
            select_next_model(&s, &ctx_large_fe).unwrap(),
            "claude-cli:claude-sonnet-5-5-high"
        );

        // Wave large khi Haiku High bận -> chuyển sang Sonnet High (cùng có large)
        let mut ctx_large_busy = ctx_large;
        ctx_large_busy
            .running_by_model
            .insert("claude-cli:claude-haiku-5-5-high".into(), 1);
        assert_eq!(
            select_next_model(&s, &ctx_large_busy).unwrap(),
            "claude-cli:claude-sonnet-5-5-high"
        );

        // Wave small -> Flash Low
        let ctx_small = SelectionContext {
            complexity: "small".into(),
            ..Default::default()
        };
        assert_eq!(
            select_next_model(&s, &ctx_small).unwrap(),
            "agy:gemini-flash-low"
        );
    }

    #[test]
    fn picks_configured_model_for_wave_complexity_and_falls_back_when_unavailable() {
        let mut complexity_models = std::collections::BTreeMap::new();
        complexity_models.insert("large".to_string(), "claude-cli:opus-high".to_string());
        complexity_models.insert("medium".to_string(), "codex:gpt-5.4-medium".to_string());
        complexity_models.insert("small".to_string(), "agy:gemini-flash-low".to_string());
        let s = DelegationSettings {
            models: vec![
                rule("agy:gemini-flash-low", true, "", 2, None),
                rule("codex:gpt-5.4-medium", true, "", 1, None),
                rule("claude-cli:opus-high", true, "", 2, None),
            ],
            complexity_models,
            ..Default::default()
        };

        let ctx_large = SelectionContext {
            complexity: "large".into(),
            ..Default::default()
        };
        assert_eq!(
            select_next_model(&s, &ctx_large).unwrap(),
            "claude-cli:opus-high"
        );

        let ctx_med = SelectionContext {
            complexity: "medium".into(),
            ..Default::default()
        };
        assert_eq!(
            select_next_model(&s, &ctx_med).unwrap(),
            "codex:gpt-5.4-medium"
        );

        // Khi model của wave vừa đang bận hết slot -> fallback sang model ưu tiên đầu tiên khả dụng
        let mut ctx_med_busy = ctx_med;
        ctx_med_busy
            .running_by_model
            .insert("codex:gpt-5.4-medium".into(), 1);
        assert_eq!(
            select_next_model(&s, &ctx_med_busy).unwrap(),
            "agy:gemini-flash-low"
        );

        // Explicit requested_model vẫn thắng complexity_models
        let ctx_override = SelectionContext {
            requested_model: "agy:gemini-flash-low".into(),
            complexity: "large".into(),
            ..Default::default()
        };
        assert_eq!(
            select_next_model(&s, &ctx_override).unwrap(),
            "agy:gemini-flash-low"
        );
    }

    fn ceiling_ctx(remaining: Option<u8>) -> SelectionContext {
        SelectionContext {
            coordinator_model: "claude-cli:claude-opus-5-5-high".into(),
            ceiling: super::super::quota_guard::CeilingState {
                ceiling_pct: 20,
                remaining_pct: remaining,
            },
            ..Default::default()
        }
    }

    #[test]
    fn ceiling_skips_same_cli_models_and_picks_the_next_cli() {
        let s = DelegationSettings {
            models: vec![
                rule("claude-cli:claude-haiku-5-5-low", true, "", 2, None),
                rule("codex:gpt-6-sol-low", true, "", 2, None),
            ],
            ..Default::default()
        };
        // Còn 15% < mức tối thiểu 20%: bỏ qua Claude, chọn Codex
        assert_eq!(
            select_next_model(&s, &ceiling_ctx(Some(15))).unwrap(),
            "codex:gpt-6-sol-low"
        );
        // Còn 72%, còn đúng 20% hoặc không có dữ liệu: giữ thứ tự priority
        for rem in [Some(72), Some(20), None] {
            assert_eq!(
                select_next_model(&s, &ceiling_ctx(rem)).unwrap(),
                "claude-cli:claude-haiku-5-5-low"
            );
        }
    }

    #[test]
    fn ceiling_applies_to_fallback_and_requested_models_outside_the_table() {
        let s = DelegationSettings {
            models: vec![rule("claude-cli:claude-haiku-5-5-low", true, "", 2, None)],
            ..Default::default()
        };
        let mut ctx = ceiling_ctx(Some(15));
        // Model chỉ định không có trong bảng cũng bị chặn, rồi không còn model nào khả dụng
        ctx.requested_model = "claude-cli:claude-sonnet-5-5".into();
        let err = select_next_model(&s, &ctx).unwrap_err();
        assert!(matches!(&err, SelectionError::AllModelsUnavailable(r)
            if r.contains("cùng CLI điều phối, quota 5h còn lại 15% < mức tối thiểu 20%")));
        // Cùng model nhưng điều phối viên ở CLI khác thì không bị chặn
        ctx.coordinator_model = "agy:gemini-4-neon-high".into();
        assert_eq!(
            select_next_model(&s, &ctx).unwrap(),
            "claude-cli:claude-sonnet-5-5"
        );
    }

    #[test]
    fn suggestions_exclude_models_blocked_by_the_ceiling() {
        let s = DelegationSettings {
            models: vec![
                rule("claude-cli:claude-haiku-5-5-low", true, "", 2, None),
                rule("agy:gemini-flash-low", true, "", 2, None),
            ],
            ..Default::default()
        };
        assert_eq!(
            available_models(&s, &ceiling_ctx(Some(15))),
            ["agy:gemini-flash-low"]
        );
        assert_eq!(available_models(&s, &ceiling_ctx(Some(72))).len(), 2);
        assert_eq!(available_models(&s, &ceiling_ctx(Some(20))).len(), 2);
    }

    #[test]
    fn explicit_blocked_model_is_rejected_with_a_vietnamese_error() {
        let ctx = ceiling_ctx(Some(15));
        let err = explicit_block(&ctx, "claude-cli:claude-haiku-5-5-low").unwrap();
        assert!(err.starts_with("Model claude-cli:claude-haiku-5-5-low bị chặn"));
        assert!(err.contains("quota 5h còn lại 15% < mức tối thiểu 20%"));
        assert!(
            explicit_block(&ceiling_ctx(Some(72)), "claude-cli:claude-haiku-5-5-low").is_none()
        );
        assert!(
            explicit_block(&ceiling_ctx(Some(20)), "claude-cli:claude-haiku-5-5-low").is_none()
        );
        assert!(explicit_block(&ctx, "codex:gpt-6-sol-low").is_none());
        assert!(explicit_block(&ctx, "").is_none());
        assert!(explicit_block(&ceiling_ctx(None), "claude-cli:x").is_none());
        assert!(explicit_block(&SelectionContext::default(), "claude-cli:x").is_none());
    }

    #[test]
    fn opencode_models_respect_concurrency_role_complexity_and_ignore_na_quota() {
        let mut fast = rule(
            "opencode:opencode/deepseek-v4.1-flash-free#low",
            true,
            "backend",
            1,
            Some(50),
        );
        fast.complexities = vec!["small".to_string(), "medium".to_string()];
        let mut big = rule(
            "opencode:muse/muse-glimmer-1.5",
            true,
            "frontend",
            2,
            Some(80),
        );
        big.complexities = vec!["large".to_string()];
        let s = DelegationSettings {
            models: vec![fast.clone(), big.clone()],
            ..Default::default()
        };

        // Quota n/a (không có trong quota_pct_by_model) không bao giờ chặn dù skip_when_quota_below_pct được bật
        let mut ctx = SelectionContext {
            preferred_role_hint: "backend".into(),
            complexity: "small".into(),
            ..Default::default()
        };
        assert_eq!(select_next_model(&s, &ctx).unwrap(), fast.model);

        // Độ khó large chọn model được gắn nhãn large
        let large_ctx = SelectionContext {
            complexity: "large".into(),
            ..Default::default()
        };
        assert_eq!(select_next_model(&s, &large_ctx).unwrap(), big.model);

        // Đạt giới hạn đồng thời (1/1) thì chuyển sang model kế tiếp
        ctx.running_by_model.insert(fast.model.clone(), 1);
        assert_eq!(select_next_model(&s, &ctx).unwrap(), big.model);

        // Không bị trần quota của điều phối viên Claude chặn
        assert!(explicit_block(&ceiling_ctx(Some(10)), &fast.model).is_none());
        assert!(is_fallback_error("Model unavailable: provider.no-route"));
        assert!(is_fallback_error("Không liên lạc được với OpenCode"));
    }
}
