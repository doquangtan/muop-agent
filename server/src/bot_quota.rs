//! Dòng quota hiển thị dưới `@model` trong tin trả lời của bot chat (Telegram, Zalo).
//!
//! Quota được đọc lúc tin trả lời được gửi (không phải lúc bắt đầu lượt) theo provider của model:
//! Claude từ các cửa sổ limit (`five_hour` = 5h, `seven_day` = tuần), agy từ nhóm quota của họ model,
//! Codex từ hạn mức `account/rateLimits/read` (cùng tên cửa sổ `five_hour` / `seven_day`).
//! OpenCode (`opencode:*`) không có quota theo tài khoản nên bỏ qua gọn (`None` / rỗng).

use crate::chat::provider::split_account;
use crate::chat::retry::agy_family_keywords;
use crate::models::{ModelQuotaBucket, ModelQuotaGroup};
use chrono::{DateTime, Local};

/// Loại provider có quota trong tin trả lời của bot
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum QuotaKind {
    Claude,
    Codex,
    Agy,
}

/// Nguồn quota của một model: loại provider và tài khoản sandbox (`None` = Main).
/// Hậu tố `@<id>` chọn tài khoản; `@main` hoặc không hậu tố là Main. Model không hỗ trợ → `None`.
pub fn quota_target(model: &str) -> Option<(QuotaKind, Option<String>)> {
    let (plain, account) = split_account(model);
    if plain.starts_with(crate::chat::provider::OPENCODE_PREFIX) {
        return None;
    }
    let kind = if plain.starts_with("claude-cli:") {
        QuotaKind::Claude
    } else if plain.starts_with("codex:") {
        QuotaKind::Codex
    } else if plain.starts_with("agy:") {
        QuotaKind::Agy
    } else {
        return None;
    };
    Some((kind, account.map(str::to_string)))
}

/// Cửa sổ hiển thị theo thứ tự: khóa `window` của agy/Claude và nhãn hiển thị
const WINDOWS: [(&str, &str); 2] = [("weekly", "Tuần"), ("5h", "5 Giờ")];

/// Số ô của thanh quota
const BAR_CELLS: usize = 10;

/// Các dòng quota cho một model. Mỗi cửa sổ có hai dòng: thanh ô và phần trăm còn lại,
/// rồi dòng ngày giờ reset (nếu đọc được), ví dụ
/// `Tuần: ■■■■■■■□□□ 62%` rồi `↻ 20/12 08:00`.
/// Danh sách rỗng khi provider không hỗ trợ hoặc không lấy được quota.
pub fn quota_lines(model: &str) -> Vec<String> {
    let Some((kind, account)) = quota_target(model) else {
        return Vec::new();
    };
    let acc = account.as_deref();
    // Quota theo đúng tài khoản của model (sandbox hoặc Main); Codex dùng cùng quy ước cửa sổ như Claude
    let (agy, groups) = match kind {
        QuotaKind::Claude => (false, crate::scanner::claude_quota_report_for(acc).groups),
        QuotaKind::Codex => (false, crate::scanner::codex_quota_cached_for(acc).groups),
        QuotaKind::Agy => (
            true,
            crate::scanner::agy_quota_report_for_account(acc, false).groups,
        ),
    };
    format_lines(&groups, split_account(model).0, agy)
}

/// Dựng các dòng quota từ danh sách nhóm đã có (tách riêng để kiểm thử)
pub fn format_lines(groups: &[ModelQuotaGroup], model: &str, agy: bool) -> Vec<String> {
    let candidates = family_groups(groups, model, agy);
    WINDOWS
        .iter()
        .filter_map(|(window, label)| {
            let bucket = candidates
                .iter()
                .flat_map(|g| g.buckets.iter())
                .find(|b| is_window(b, window, agy))?;
            let mut lines = vec![format!(
                "{label}: {} {:.0}%",
                bar(bucket.remaining_percent),
                bucket.remaining_percent
            )];
            if let Some(reset) = reset_text(&bucket.reset_time) {
                lines.push(format!("↻ {reset}"));
            }
            Some(lines)
        })
        .flatten()
        .collect()
}

/// Thanh ô: số ô đầy tương ứng với phần trăm còn lại (■ đầy, □ trống)
fn bar(percent: f64) -> String {
    let filled = ((percent / 100.0) * BAR_CELLS as f64)
        .round()
        .clamp(0.0, BAR_CELLS as f64) as usize;
    format!("{}{}", "■".repeat(filled), "□".repeat(BAR_CELLS - filled))
}

/// Nhóm quota áp dụng cho model: với agy là nhóm đúng họ model (Gemini; Claude/GPT), không khớp thì mọi nhóm
fn family_groups<'a>(
    groups: &'a [ModelQuotaGroup],
    model: &str,
    agy: bool,
) -> Vec<&'a ModelQuotaGroup> {
    if !agy {
        return groups.iter().collect();
    }
    let keywords = agy_family_keywords(&model.to_lowercase());
    let matched: Vec<&ModelQuotaGroup> = groups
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
}

/// Cửa sổ `window` của một bucket. Claude dùng `bucket_id` (`five_hour`, `seven_day`); agy dùng trường `window`.
fn is_window(bucket: &ModelQuotaBucket, window: &str, agy: bool) -> bool {
    if agy {
        return bucket.window == window;
    }
    let id = match window {
        "5h" => "five_hour",
        "weekly" => "seven_day",
        _ => return false,
    };
    bucket.bucket_id == id
}

/// Thời điểm reset `dd/MM HH:mm` theo giờ máy chủ; `None` nếu không đọc được
fn reset_text(reset: &str) -> Option<String> {
    DateTime::parse_from_rfc3339(reset.trim())
        .ok()
        .map(|t| t.with_timezone(&Local).format("%d/%m %H:%M").to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bucket(id: &str, window: &str, pct: f64) -> ModelQuotaBucket {
        ModelQuotaBucket {
            bucket_id: id.into(),
            display_name: String::new(),
            description: String::new(),
            window: window.into(),
            remaining_fraction: pct / 100.0,
            remaining_percent: pct,
            reset_time: String::new(),
        }
    }

    fn group(name: &str, buckets: Vec<ModelQuotaBucket>) -> ModelQuotaGroup {
        ModelQuotaGroup {
            display_name: name.into(),
            description: String::new(),
            buckets,
        }
    }

    #[test]
    fn codex_rate_limits_show_weekly_and_five_hour_lines() {
        // Dữ liệu dạng `account/rateLimits/read` (không có reset): cùng định dạng dòng với Claude
        let report = crate::scanner::codex_report_from_rate_limits(&serde_json::json!({
            "rateLimits": {
                "planType": "plus",
                "primary": {"usedPercent": 31, "windowDurationMins": 300, "resetsAt": null},
                "secondary": {"usedPercent": 11, "windowDurationMins": 10080, "resetsAt": null}
            }
        }));
        let lines = format_lines(&report.groups, "codex:gpt-6-sol-high", false);
        assert_eq!(lines.len(), 2);
        assert_eq!(lines[0], "Tuần: ■■■■■■■■■□ 89%");
        assert_eq!(lines[1], "5 Giờ: ■■■■■■■□□□ 69%");
    }

    #[test]
    fn claude_shows_weekly_then_five_hour() {
        let groups = vec![group(
            "Claude",
            vec![
                bucket("five_hour", "5h", 88.0),
                bucket("seven_day", "weekly", 62.0),
            ],
        )];
        let lines = format_lines(&groups, "claude-cli:claude-haiku-5-5-high", false);
        // Không có thời điểm reset trong dữ liệu test: mỗi cửa sổ chỉ có dòng thanh
        assert_eq!(lines.len(), 2);
        assert_eq!(lines[0], "Tuần: ■■■■■■□□□□ 62%");
        assert_eq!(lines[1], "5 Giờ: ■■■■■■■■■□ 88%");
    }

    #[test]
    fn agy_uses_matching_family_and_windows() {
        let groups = vec![
            group(
                "Gemini Models (Pro)",
                vec![
                    bucket("gemini-weekly", "weekly", 40.0),
                    bucket("gemini-5h", "5h", 70.0),
                ],
            ),
            group("Claude and GPT models", vec![bucket("c1", "weekly", 10.0)]),
        ];
        let lines = format_lines(&groups, "agy:gemini-4-hydrogen-high", true);
        assert_eq!(lines.len(), 2);
        assert_eq!(lines[0], "Tuần: ■■■■□□□□□□ 40%");
        assert_eq!(lines[1], "5 Giờ: ■■■■■■■□□□ 70%");
    }

    #[test]
    fn reset_time_adds_a_line_under_each_bar() {
        let mut b = bucket("seven_day", "weekly", 50.0);
        b.reset_time = "2026-12-25T13:00:00+07:00".into();
        let groups = vec![group("Claude", vec![b])];
        let lines = format_lines(&groups, "claude-cli:claude-haiku-5-5", false);
        assert_eq!(lines.len(), 2);
        assert_eq!(lines[0], "Tuần: ■■■■■□□□□□ 50%");
        assert!(lines[1].starts_with("↻ "), "{}", lines[1]);
        assert!(
            lines[1].contains('/') && lines[1].contains(':'),
            "{}",
            lines[1]
        );
    }

    #[test]
    fn quota_target_picks_the_account_of_the_model() {
        assert_eq!(
            quota_target("claude-cli:claude-opus-high@sb-1"),
            Some((QuotaKind::Claude, Some("sb-1".to_string())))
        );
        assert_eq!(
            quota_target("codex:gpt-6-sol-high@sb-1"),
            Some((QuotaKind::Codex, Some("sb-1".to_string())))
        );
        // Không hậu tố hoặc `@main`: tài khoản Main
        assert_eq!(
            quota_target("codex:gpt-6-sol-high"),
            Some((QuotaKind::Codex, None))
        );
        assert_eq!(
            quota_target("agy:gemini-4-hydrogen-high@main"),
            Some((QuotaKind::Agy, None))
        );
        assert_eq!(quota_target("ollama:llama@sb-1"), None);
    }

    #[test]
    fn missing_quota_gives_empty_line() {
        assert!(format_lines(&[], "claude-cli:claude-haiku-5-5", false).is_empty());
        assert!(quota_lines("ollama:llama").is_empty());
    }

    #[test]
    fn opencode_has_no_quota_target_or_lines() {
        let model = "opencode:opencode/deepseek-v4.1-flash-free#low";
        assert_eq!(quota_target(model), None);
        assert!(quota_lines(model).is_empty());
        assert_eq!(quota_target("opencode:muse/muse-glimmer-1.5@rev"), None);
    }
}
