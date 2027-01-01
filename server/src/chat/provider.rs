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

// Provider là tập CLI có tài khoản sandbox và quota trong delegation.
// Định tuyến chat tách riêng để OpenCode không dùng nhầm tài khoản CLI.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum TurnProvider {
    Cli(Provider),
    OpenCode,
}

impl From<Provider> for TurnProvider {
    fn from(value: Provider) -> Self {
        Self::Cli(value)
    }
}

pub const OPENCODE_PREFIX: &str = "opencode:";

pub(crate) fn opencode_model(raw: &str) -> Result<Value, String> {
    let invalid = "Model OpenCode phải có dạng opencode:provider/model[#variant]";
    let spec = raw.trim().strip_prefix(OPENCODE_PREFIX).ok_or(invalid)?;
    let (base, variant) = spec
        .split_once('#')
        .map_or((spec, None), |(b, v)| (b, Some(v)));
    let (provider, id) = base.split_once('/').ok_or(invalid)?;
    if provider.is_empty()
        || id.is_empty()
        || spec.contains(char::is_whitespace)
        || variant.is_some_and(|v| v.is_empty() || v.contains('#'))
    {
        return Err(invalid.into());
    }
    let mut model = json!({"providerID":provider,"id":id});
    if let Some(v) = variant {
        model["variant"] = json!(v);
    }
    Ok(model)
}

#[test]
fn opencode_model_ref() {
    assert_eq!(
        opencode_model("opencode:foo/a/b@rev#low").unwrap(),
        json!({"providerID":"foo","id":"a/b@rev","variant":"low"})
    );
    assert_eq!(
        split_account("opencode:foo/a/b@sb-1"),
        ("opencode:foo/a/b@sb-1", None)
    );
    assert_eq!(
        opencode_model("opencode:p/m").unwrap(),
        json!({"providerID":"p","id":"m"})
    );
    for bad in [
        "p/m",
        "opencode:/m",
        "opencode:p/",
        "opencode:p/m#",
        "opencode:p/m#x#y",
        "opencode:p#m/x",
    ] {
        assert!(opencode_model(bad).is_err());
    }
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

/// Ký tự ngăn cách tài khoản sandbox ở cuối id model: `<provider>:<model>@<accountId>`
/// (hỗ trợ `agy:`, `claude-cli:`, `codex:`).
/// Dạng này chỉ dùng nội bộ ở điều phối (bảng Priority, `assigned_model`, điều phối viên), quota và
/// bàn giao để một model của tài khoản sandbox khác model cùng tên của tài khoản chính; không bao giờ
/// đưa vào lệnh CLI.
const ACCOUNT_SEP: char = '@';

/// Xác định provider từ tiền tố bắt buộc của id model (`agy:`, `claude-cli:`, `codex:`).
fn provider_of_prefix(m: &str) -> Option<Provider> {
    if m.starts_with(AGY_PREFIX) {
        Some(Provider::Agy)
    } else if m.starts_with(CLAUDE_PREFIX) {
        Some(Provider::ClaudeCli)
    } else if m.starts_with(CODEX_PREFIX) {
        Some(Provider::Codex)
    } else {
        None
    }
}

/// Tách tài khoản sandbox khỏi id model có tiền tố (`agy:`, `claude-cli:`, `codex:`):
/// - `agy:x@sb-1` → (`agy:x`, Some(`sb-1`))
/// - `claude-cli:claude-sonnet-5-5-high@sb-1` → (`claude-cli:claude-sonnet-5-5-high`, Some(`sb-1`))
/// - `codex:gpt-6-sol-high@sb-1` → (`codex:gpt-6-sol-high`, Some(`sb-1`))
///
/// Id không có tiền tố provider, không có hậu tố, hoặc hậu tố không hợp lệ theo
/// [`crate::cli_sandbox::validate_id`] thì trả nguyên id (đã trim) và `None`.
/// Hậu tố rỗng hoặc `main` được bỏ (trả `base` và `None`) để giữ nguyên hành vi cũ của `agy`.
pub fn split_account(raw: &str) -> (&str, Option<&str>) {
    let m = raw.trim();
    if provider_of_prefix(m).is_none() {
        return (m, None);
    }
    match m.rsplit_once(ACCOUNT_SEP) {
        Some((base, account)) => {
            let acc = account.trim();
            if acc.is_empty() || acc == "main" {
                return (base, None);
            }
            if crate::cli_sandbox::validate_id(acc).is_ok() {
                (base, Some(acc))
            } else {
                (m, None)
            }
        }
        None => (m, None),
    }
}

/// Trả về `(provider, account_id)` nếu `model` mang hậu tố tài khoản sandbox hợp lệ.
/// Model không có tiền tố provider, không có hậu tố, `main`, rỗng hoặc id không hợp lệ → `None`.
pub fn account_of(model: &str) -> Option<(Provider, String)> {
    let (base, account) = split_account(model);
    let provider = provider_of_prefix(base)?;
    Some((provider, account?.to_string()))
}

/// Ghép tài khoản sandbox vào id model có tiền tố (`agy:`, `claude-cli:`, `codex:`).
/// `account` là `None`, rỗng, `"main"` hoặc không hợp lệ theo [`crate::cli_sandbox::validate_id`]
/// thì chỉ trả về model gốc (đã bỏ hậu tố cũ nếu có). Model không có tiền tố provider: giữ nguyên.
pub fn qualify_account(model: &str, account: Option<&str>) -> String {
    let (base, _) = split_account(model);
    match account
        .map(str::trim)
        .filter(|a| !a.is_empty() && *a != "main" && crate::cli_sandbox::validate_id(a).is_ok())
    {
        Some(acc) if provider_of_prefix(base).is_some() => format!("{base}{ACCOUNT_SEP}{acc}"),
        _ => base.to_string(),
    }
}

/// Đưa hậu tố tài khoản (`<provider>:x@sb-1`) của model sang `agy_account_id`, để phần còn lại của
/// chat chỉ thấy model sạch. `agy_account_id` đã có trong yêu cầu thì giữ nguyên (người dùng chọn
/// tường minh thắng).
///
/// Lưu ý: `ChatSendRequest` hiện chỉ có trường `agy_account_id` cho tới khi DTO được mở rộng.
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
/// Hậu tố tài khoản (`@<accountId>`) của model `agy:`/`claude-cli:`/`codex:` bị bỏ trước khi
/// chuẩn hóa tên model và tách effort: nó chỉ chọn tài khoản, không thuộc tên model.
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
        // Claude và Codex đều mang hậu tố tài khoản sandbox
        assert_eq!(
            split_account("claude-cli:claude-opus@sb-1"),
            ("claude-cli:claude-opus", Some("sb-1"))
        );
        assert_eq!(
            split_account("claude-cli:claude-sonnet-5-5-high@sb-0123456789ab"),
            ("claude-cli:claude-sonnet-5-5-high", Some("sb-0123456789ab"))
        );
        assert_eq!(
            split_account("claude-cli:claude-opus@main"),
            ("claude-cli:claude-opus", None)
        );
        assert_eq!(
            split_account("claude-cli:claude-opus@"),
            ("claude-cli:claude-opus", None)
        );
        assert_eq!(
            split_account("codex:gpt-6-sol-high@sb-1"),
            ("codex:gpt-6-sol-high", Some("sb-1"))
        );
        assert_eq!(
            split_account("codex:gpt-6-sol-high@main"),
            ("codex:gpt-6-sol-high", None)
        );
        assert_eq!(
            split_account("codex:gpt-6-sol-high@"),
            ("codex:gpt-6-sol-high", None)
        );
        assert_eq!(split_account("codex:@sb-1"), ("codex:", Some("sb-1")));
        // Model không có tiền tố provider không tách tài khoản
        assert_eq!(split_account("sonnet@sb-1"), ("sonnet@sb-1", None));
        assert_eq!(
            split_account("plain-model@sb-1"),
            ("plain-model@sb-1", None)
        );

        assert_eq!(qualify_account("agy:x", Some("sb-1")), "agy:x@sb-1");
        assert_eq!(qualify_account("agy:x@sb-1", Some("sb-2")), "agy:x@sb-2");
        assert_eq!(qualify_account("agy:x@sb-1", None), "agy:x");
        assert_eq!(qualify_account("agy:x", Some("main")), "agy:x");
        assert_eq!(
            qualify_account("claude-cli:claude-sonnet-5-5-high", Some("sb-1")),
            "claude-cli:claude-sonnet-5-5-high@sb-1"
        );
        assert_eq!(
            qualify_account("claude-cli:claude-sonnet-5-5-high@sb-1", Some("sb-2")),
            "claude-cli:claude-sonnet-5-5-high@sb-2"
        );
        assert_eq!(
            qualify_account("claude-cli:claude-sonnet-5-5-high@sb-1", None),
            "claude-cli:claude-sonnet-5-5-high"
        );
        assert_eq!(
            qualify_account("claude-cli:claude-sonnet-5-5-high", Some("main")),
            "claude-cli:claude-sonnet-5-5-high"
        );
        assert_eq!(qualify_account("codex:gpt", Some("sb-1")), "codex:gpt@sb-1");
        assert_eq!(
            qualify_account("codex:gpt-6-sol-high@sb-1", Some("sb-2")),
            "codex:gpt-6-sol-high@sb-2"
        );
        assert_eq!(
            qualify_account("codex:gpt-6-sol-high@sb-1", Some("main")),
            "codex:gpt-6-sol-high"
        );
        assert_eq!(
            qualify_account("codex:gpt-6-sol-high@sb-1", None),
            "codex:gpt-6-sol-high"
        );
        assert_eq!(qualify_account("sonnet", Some("sb-1")), "sonnet");
    }

    #[test]
    fn account_suffix_rejects_invalid_ids() {
        let too_long = "a".repeat(crate::cli_sandbox::MAX_ID_LEN + 1);
        for bad in [
            "SB-UPPER",
            "../escape",
            "a/b",
            "-leading",
            "trailing-",
            "has space",
            "has_underscore",
            "v1.0",
            too_long.as_str(),
        ] {
            for prefix in [
                "agy:gemini-4-neon-high",
                "claude-cli:claude-sonnet-5-5-high",
                "codex:gpt-6-sol-high",
            ] {
                let raw = format!("{prefix}@{bad}");
                assert_eq!(
                    split_account(&raw),
                    (raw.as_str(), None),
                    "id xấu phải bị từ chối: {raw}"
                );
                assert_eq!(account_of(&raw), None, "account_of phải trả None: {raw}");
                assert_eq!(
                    qualify_account(prefix, Some(bad)),
                    prefix,
                    "qualify_account không được ghép id xấu: {bad}"
                );
            }
        }
    }

    #[test]
    fn account_suffix_handles_multiple_at_signs() {
        // rsplit_once giữ nguyên hành vi cũ của agy: chỉ tách dấu `@` cuối cùng
        assert_eq!(split_account("agy:x@foo@sb-1"), ("agy:x@foo", Some("sb-1")));
        assert_eq!(
            split_account("claude-cli:claude-sonnet@20260101@sb-1"),
            ("claude-cli:claude-sonnet@20260101", Some("sb-1"))
        );
        assert_eq!(
            split_account("claude-cli:claude-opus@sb-1@sb-2"),
            ("claude-cli:claude-opus@sb-1", Some("sb-2"))
        );
        assert_eq!(
            split_account("claude-cli:claude-opus@sb-1@"),
            ("claude-cli:claude-opus@sb-1", None)
        );
        assert_eq!(
            split_account("claude-cli:claude-opus@sb-1@main"),
            ("claude-cli:claude-opus@sb-1", None)
        );
        assert_eq!(
            split_account("claude-cli:claude-opus@sb-1@INVALID"),
            ("claude-cli:claude-opus@sb-1@INVALID", None)
        );
        assert_eq!(
            split_account("codex:gpt-6-sol-high@@sb-1"),
            ("codex:gpt-6-sol-high@", Some("sb-1"))
        );
    }

    #[test]
    fn account_round_trip_and_account_of_cover_all_providers() {
        let cases = [
            ("agy:gemini-4-neon-high", Provider::Agy),
            ("claude-cli:claude-sonnet-5-5-high", Provider::ClaudeCli),
            ("codex:gpt-6-sol-xhigh", Provider::Codex),
        ];
        let acc = "sb-0123456789ab";
        for (base, expected_provider) in cases {
            assert_eq!(split_account(base), (base, None));
            assert_eq!(account_of(base), None);

            let qualified = qualify_account(base, Some(acc));
            assert_eq!(qualified, format!("{base}@{acc}"));
            assert_eq!(split_account(&qualified), (base, Some(acc)));
            assert_eq!(
                account_of(&qualified),
                Some((expected_provider, acc.to_string()))
            );
            assert_eq!(qualify_account(&qualified, Some("main")), base);
            assert_eq!(qualify_account(&qualified, None), base);
        }
        assert_eq!(account_of("sonnet@sb-1"), None);
        assert_eq!(account_of(""), None);
    }

    #[test]
    fn resolve_model_ignores_the_account_suffix() {
        assert_eq!(
            resolve_model("agy:gemini-4-neon-high@sb-dev"),
            (Provider::Agy, "gemini-4-neon-high".to_string())
        );
        assert_eq!(
            resolve_model("claude-cli:claude-sonnet-5-5-high@sb-dev"),
            (Provider::ClaudeCli, "claude-sonnet-5-5-high".to_string())
        );
        assert_eq!(
            resolve_model("claude-cli:sonnet@sb-dev"),
            (Provider::ClaudeCli, "claude-sonnet-5-5".to_string())
        );
        assert_eq!(
            resolve_model("codex:gpt-6-sol-xhigh@sb-dev"),
            (Provider::Codex, "gpt-6-sol-xhigh".to_string())
        );
        assert_eq!(
            resolve_model("codex:@sb-dev"),
            (Provider::Codex, String::new())
        );
    }

    #[test]
    fn effort_splitting_works_after_stripping_account_suffix() {
        let levels = vec![
            "low".to_string(),
            "medium".to_string(),
            "high".to_string(),
            "xhigh".to_string(),
        ];
        let (claude_provider, claude_model) =
            resolve_model("claude-cli:claude-sonnet-5-5-high@sb-dev");
        assert_eq!(claude_provider, Provider::ClaudeCli);
        assert_eq!(
            crate::claude::code::split_effort_with(&claude_model, &levels),
            ("claude-sonnet-5-5".to_string(), Some("high".to_string()))
        );
        // Với model Claude không mang effort nhưng có tài khoản
        let (_, plain_claude) = resolve_model("claude-cli:claude-opus-5-5@sb-dev");
        assert_eq!(
            crate::claude::code::split_effort_with(&plain_claude, &levels),
            ("claude-opus-5-5".to_string(), None)
        );
        // Codex effort sau khi bỏ hậu tố tài khoản
        let (codex_provider, codex_model) = resolve_model("codex:gpt-6-sol-xhigh@sb-dev");
        assert_eq!(codex_provider, Provider::Codex);
        assert_eq!(
            split_codex_effort(&codex_model),
            ("gpt-6-sol".to_string(), Some("xhigh".to_string()))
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

    #[test]
    fn normalize_handles_claude_and_codex_missing_or_explicit_account() {
        let mut claude = request("claude-cli:claude-sonnet-5-5-high@sb-1", None);
        normalize_account_model(&mut claude);
        assert_eq!(claude.model, "claude-cli:claude-sonnet-5-5-high");
        assert_eq!(claude.agy_account_id.as_deref(), Some("sb-1"));

        let mut claude_blank = request("claude-cli:claude-sonnet-5-5-high@sb-1", Some("   "));
        normalize_account_model(&mut claude_blank);
        assert_eq!(claude_blank.model, "claude-cli:claude-sonnet-5-5-high");
        assert_eq!(claude_blank.agy_account_id.as_deref(), Some("sb-1"));

        let mut claude_chosen = request("claude-cli:claude-sonnet-5-5-high@sb-1", Some("sb-9"));
        normalize_account_model(&mut claude_chosen);
        assert_eq!(claude_chosen.model, "claude-cli:claude-sonnet-5-5-high");
        assert_eq!(claude_chosen.agy_account_id.as_deref(), Some("sb-9"));

        let mut codex = request("codex:gpt-6-sol-high@sb-2", None);
        normalize_account_model(&mut codex);
        assert_eq!(codex.model, "codex:gpt-6-sol-high");
        assert_eq!(codex.agy_account_id.as_deref(), Some("sb-2"));

        let mut codex_main = request("codex:gpt-6-sol-high@main", None);
        normalize_account_model(&mut codex_main);
        assert_eq!(codex_main.model, "codex:gpt-6-sol-high");
        assert_eq!(codex_main.agy_account_id, None);

        let mut codex_bad = request("codex:gpt-6-sol-high@BAD_ID", None);
        normalize_account_model(&mut codex_bad);
        assert_eq!(codex_bad.model, "codex:gpt-6-sol-high@BAD_ID");
        assert_eq!(codex_bad.agy_account_id, None);
    }
}
