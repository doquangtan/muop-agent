use super::*;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Provider {
    /// Antigravity CLI (`agy`)
    Agy,
    /// Claude Code CLI (`claude`)
    ClaudeCli,
    /// Codex CLI (`codex app-server`), model dạng `codex:<id>[-<mức suy luận>]`
    Codex,
}

/// Mức suy luận của Codex nằm ở hậu tố `-<mức>` của id model (giống Claude)
const CODEX_EFFORTS: [&str; 6] = ["none", "minimal", "low", "medium", "high", "xhigh"];

/// Tách mức suy luận khỏi id model Codex: `gpt-6-sol-high` → (`gpt-6-sol`, Some("high")).
/// Không có hậu tố mức (hoặc phần còn lại rỗng) thì giữ nguyên id và không có mức.
pub(crate) fn split_codex_effort(model: &str) -> (String, Option<String>) {
    for level in CODEX_EFFORTS {
        if let Some(base) = model.strip_suffix(level).and_then(|b| b.strip_suffix('-')) {
            if !base.is_empty() {
                return (base.to_string(), Some(level.to_string()));
            }
        }
    }
    (model.to_string(), None)
}

/// Tách provider và tên model thực tế từ id model do UI gửi lên.
/// Id không có tiền tố được coi là id cũ: alias `sonnet/opus/haiku` → Claude, còn lại → agy.
pub fn resolve_model(raw: &str) -> (Provider, String) {
    let m = raw.trim();
    if let Some(rest) = m.strip_prefix(CODEX_PREFIX) {
        // Chuỗi rỗng = để Codex chọn model mặc định (không gửi trường `model`)
        return (Provider::Codex, rest.trim().to_string());
    }
    if let Some(rest) = m.strip_prefix(CLAUDE_PREFIX) {
        return (
            Provider::ClaudeCli,
            crate::claude::code::normalize_model(rest),
        );
    }
    if let Some(rest) = m.strip_prefix(AGY_PREFIX) {
        return (Provider::Agy, agy_model(rest));
    }
    if matches!(m, "sonnet" | "opus" | "haiku") {
        return (Provider::ClaudeCli, crate::claude::code::normalize_model(m));
    }
    (Provider::Agy, agy_model(m))
}

pub(super) fn agy_model(raw: &str) -> String {
    let m = raw.trim();
    if m.is_empty() || m == "default" {
        // Chưa chọn model: dùng model đầu tiên trong danh sách `agy models` (không còn danh sách cố định)
        crate::scanner::agy_model_ids()
            .into_iter()
            .next()
            .map(|id| id.trim_start_matches(AGY_PREFIX).to_string())
            .unwrap_or_default()
    } else {
        m.to_string()
    }
}

/// Lệnh `agy`: dò bằng `which` hoặc đường dẫn người dùng đã chọn trong Khởi tạo
pub(crate) fn agy_bin() -> Result<String, String> {
    crate::infra::tools::require("agy")
}

#[cfg(test)]
mod codex_model_tests {
    use super::*;

    #[test]
    fn split_codex_effort_takes_only_known_level_suffix() {
        assert_eq!(
            split_codex_effort("gpt-6-sol-high"),
            ("gpt-6-sol".to_string(), Some("high".to_string()))
        );
        assert_eq!(
            split_codex_effort("gpt-6-sol-xhigh"),
            ("gpt-6-sol".to_string(), Some("xhigh".to_string()))
        );
        assert_eq!(
            split_codex_effort("gpt-5.6-luna"),
            ("gpt-5.6-luna".to_string(), None)
        );
        // Chỉ là mức, không có id model phía trước: giữ nguyên
        assert_eq!(split_codex_effort("high"), ("high".to_string(), None));
        assert_eq!(split_codex_effort(""), (String::new(), None));
    }

    #[test]
    fn codex_prefix_routes_to_codex_provider() {
        assert_eq!(
            resolve_model("codex:gpt-6-sol-high"),
            (Provider::Codex, "gpt-6-sol-high".to_string())
        );
        // `codex:` rỗng: để Codex chọn model mặc định
        assert_eq!(resolve_model("codex:"), (Provider::Codex, String::new()));
    }
}
