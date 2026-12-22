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
    if let Some(min_pct) = rule.skip_when_quota_below_pct {
        if let Some(cur_pct) = ctx.quota_pct_by_model.get(&rule.model).copied() {
            if cur_pct < min_pct {
                return Err(format!("quota {cur_pct}% < {min_pct}%"));
            }
        }
    }
    Ok(())
}

/// Chọn model tốt nhất theo thứ tự priority:
/// 1. Nếu caller truyền `requested_model` và chưa thử → ưu tiên dùng model đó.
/// 2. Nếu có `preferred_role_hint` → duyệt các model khớp hint theo priority.
/// 3. Sau đó duyệt toàn bộ model còn lại theo priority (nếu không tìm thấy model khớp hint).
pub fn select_next_model(
    settings: &DelegationSettings,
    ctx: &SelectionContext,
) -> Result<String, SelectionError> {
    if !settings.enabled {
        return Err(SelectionError::Disabled);
    }
    let req = ctx.requested_model.trim();
    if settings.models.is_empty() && req.is_empty() {
        return Err(SelectionError::NoModelsConfigured);
    }
    if !req.is_empty() && !ctx.attempted.contains(req) {
        if let Some(rule) = settings.models.iter().find(|r| r.model == req) {
            if check_rule_available(rule, ctx).is_ok() {
                return Ok(rule.model.clone());
            }
        } else {
            return Ok(req.to_string());
        }
    }

    let hint = ctx.preferred_role_hint.trim();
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
        }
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
}
