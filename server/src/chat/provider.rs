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

/// Ký tự ngăn cách tài khoản agy sandbox ở cuối id model: `agy:<model>@<accountId>`.
/// Dạng này chỉ dùng nội bộ ở điều phối (bảng Priority, `assigned_model`, điều phối viên) để một model
/// của tài khoản Dev khác model cùng tên của tài khoản chính; không bao giờ đưa vào lệnh `agy`.
const ACCOUNT_SEP: char = '@';

/// Tách tài khoản sandbox khỏi id model agy: `agy:x@sb-1` → (`agy:x`, Some(`sb-1`)).
/// Id không phải agy, không có hậu tố, hoặc hậu tố rỗng/`main` thì trả nguyên id và `None`.
pub fn split_account(raw: &str) -> (&str, Option<&str>) {
    let m = raw.trim();
    if !m.starts_with(AGY_PREFIX) {
        return (m, None);
    }
    match m.rsplit_once(ACCOUNT_SEP) {
        Some((base, account)) if !account.trim().is_empty() && account.trim() != "main" => {
            (base, Some(account.trim()))
        }
        Some((base, _)) => (base, None),
        None => (m, None),
    }
}

/// Ghép tài khoản sandbox vào id model agy (`None`/rỗng/`main` hoặc model không phải agy: giữ nguyên).
pub fn qualify_account(model: &str, account: Option<&str>) -> String {
    let (base, _) = split_account(model);
    match account
        .map(str::trim)
        .filter(|a| !a.is_empty() && *a != "main")
    {
        Some(acc) if base.starts_with(AGY_PREFIX) => format!("{base}{ACCOUNT_SEP}{acc}"),
        _ => base.to_string(),
    }
}

/// Đưa hậu tố tài khoản (`agy:x@sb-1`) của model sang `agy_account_id`, để phần còn lại của chat chỉ thấy
/// model sạch. `agy_account_id` đã có trong yêu cầu thì giữ nguyên (người dùng chọn tường minh thắng).
pub(crate) fn normalize_account_model(req: &mut ChatSendRequest) {
    let (base, account) = split_account(&req.model);
    let (base, account) = (base.to_string(), account.map(str::to_string));
    if base != req.model.trim() {
        req.model = base;
    }
    let has_account = req
        .agy_account_id
        .as_deref()
        .map(str::trim)
        .is_some_and(|a| !a.is_empty());
    if let (Some(account), false) = (account, has_account) {
        req.agy_account_id = Some(account);
    }
}

/// Tách provider và tên model thực tế từ id model do UI gửi lên.
/// Id không có tiền tố được coi là id cũ: alias `sonnet/opus/haiku` → Claude, còn lại → agy.
/// Hậu tố tài khoản (`@<accountId>`) của model agy bị bỏ: nó chỉ chọn tài khoản, không thuộc tên model.
pub fn resolve_model(raw: &str) -> (Provider, String) {
    let m = split_account(raw).0;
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

    #[test]
    fn account_suffix_is_split_and_qualified() {
        assert_eq!(
            split_account("agy:gemini-4-neon-high@sb-dev"),
            ("agy:gemini-4-neon-high", Some("sb-dev"))
        );
        assert_eq!(
            split_account("agy:gemini-4-neon-high"),
            ("agy:gemini-4-neon-high", None)
        );
        // `main` hoặc hậu tố rỗng là tài khoản chính; hậu tố bị bỏ
        assert_eq!(split_account("agy:x@main"), ("agy:x", None));
        assert_eq!(split_account("agy:x@"), ("agy:x", None));
        // Chỉ model agy mới mang tài khoản
        assert_eq!(
            split_account("claude-cli:claude-opus@sb-1"),
            ("claude-cli:claude-opus@sb-1", None)
        );
        assert_eq!(qualify_account("agy:x", Some("sb-1")), "agy:x@sb-1");
        assert_eq!(qualify_account("agy:x@sb-1", Some("sb-2")), "agy:x@sb-2");
        assert_eq!(qualify_account("agy:x@sb-1", None), "agy:x");
        assert_eq!(qualify_account("agy:x", Some("main")), "agy:x");
        assert_eq!(qualify_account("codex:gpt", Some("sb-1")), "codex:gpt");
    }

    #[test]
    fn resolve_model_ignores_the_account_suffix() {
        assert_eq!(
            resolve_model("agy:gemini-4-neon-high@sb-dev"),
            (Provider::Agy, "gemini-4-neon-high".to_string())
        );
    }

    fn request(model: &str, account: Option<&str>) -> ChatSendRequest {
        serde_json::from_value(serde_json::json!({
            "prompt": "p",
            "model": model,
            "agyAccountId": account,
        }))
        .unwrap()
    }

    #[test]
    fn normalize_moves_account_suffix_into_agy_account_id() {
        let mut req = request("agy:gemini-4-neon-high@sb-dev", None);
        normalize_account_model(&mut req);
        assert_eq!(req.model, "agy:gemini-4-neon-high");
        assert_eq!(req.agy_account_id.as_deref(), Some("sb-dev"));
        // Người dùng đã chọn tài khoản tường minh thì giữ nguyên lựa chọn đó
        let mut chosen = request("agy:x@sb-dev", Some("sb-other"));
        normalize_account_model(&mut chosen);
        assert_eq!(chosen.model, "agy:x");
        assert_eq!(chosen.agy_account_id.as_deref(), Some("sb-other"));
        // Model thường: không đụng gì
        let mut plain = request("agy:x", None);
        normalize_account_model(&mut plain);
        assert_eq!(plain.model, "agy:x");
        assert_eq!(plain.agy_account_id, None);
    }
}
