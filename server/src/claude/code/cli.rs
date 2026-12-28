use super::*;

/// Đường dẫn binary `claude`. Ưu tiên biến môi trường `MUOP_CLAUDE_BIN` (dùng khi phát triển),
/// rồi dò bằng `which` hoặc đường dẫn người dùng đã chọn trong Khởi tạo.
pub fn claude_bin() -> Result<String, String> {
    if let Ok(p) = std::env::var("MUOP_CLAUDE_BIN") {
        if !p.trim().is_empty() {
            return Ok(p.trim().to_string());
        }
    }
    crate::infra::tools::require("claude")
}

/// Chuẩn hóa mã tài khoản Claude: `None`, chuỗi rỗng hoặc `"main"` đều là tài khoản chính (`None`).
pub(crate) fn normalize_account_id(account: Option<&str>) -> Option<&str> {
    account
        .map(str::trim)
        .filter(|a| !a.is_empty() && *a != "main")
}

/// Đường dẫn binary `claude` cho tài khoản chính (`None`) hoặc tài khoản sandbox (`Some(id)`).
///
/// - Tài khoản chính (`None` hoặc `"main"`): giữ nguyên [`claude_bin`].
/// - Tài khoản sandbox (`Some(id)`): kiểm tra hợp lệ `id` và bảo đảm trả về đường dẫn tuyệt đối
///   (nếu `MUOP_CLAUDE_BIN` là tên ngắn thì dò qua `infra::tools::resolve`) để `cli_sandbox::wrap`
///   gắn `--ro-bind` cả binary lẫn đích symlink vào trong `bwrap`.
pub fn claude_bin_for(account: Option<&str>) -> Result<String, String> {
    let Some(id) = normalize_account_id(account) else {
        return claude_bin();
    };
    crate::cli_sandbox::validate_id(id)?;
    let raw = claude_bin()?;
    let path = Path::new(&raw);
    if path.is_absolute() {
        return Ok(raw);
    }
    if let Some(resolved) = crate::infra::tools::resolve(&raw) {
        return Ok(resolved.to_string_lossy().into_owned());
    }
    Ok(raw)
}

/// Model mặc định của Claude Code CLI (ID đầy đủ có version)
pub const CLAUDE_DEFAULT_MODEL: &str = "claude-sonnet-5-5";

pub(super) const EFFORT_CACHE_TTL: Duration = Duration::from_secs(600);
pub(super) const EFFORT_RETRY_TTL: Duration = Duration::from_secs(60);

pub(super) static EFFORT_CACHE: Mutex<Option<(Instant, Vec<String>)>> = Mutex::new(None);

/// Đọc danh sách mức suy nghĩ (`--effort`) từ dòng trợ giúp của CLI `claude`, ví dụ
/// `(low, medium, high, xhigh, max)`. Không khai báo cứng: CLI thêm/bớt mức thì app tự theo.
/// Trả về rỗng nếu không chạy được CLI; khi đó model không có hậu tố mức.
pub fn effort_levels() -> Vec<String> {
    effort_levels_for(None)
}

/// Giống [`effort_levels`] nhưng cho phép đọc từ tài khoản sandbox (dùng chung cache toàn cục
/// vì mọi tài khoản chạy cùng binary `claude`). Khi `account` là `None`/`"main"`, chạy trực tiếp
/// như đường cũ của tài khoản chính.
pub fn effort_levels_for(account: Option<&str>) -> Vec<String> {
    if let Ok(guard) = EFFORT_CACHE.lock() {
        if let Some((at, levels)) = guard.as_ref() {
            let ttl = if levels.is_empty() {
                EFFORT_RETRY_TTL
            } else {
                EFFORT_CACHE_TTL
            };
            if at.elapsed() < ttl {
                return levels.clone();
            }
        }
    }
    let levels = fetch_effort_levels_for(account);
    if let Ok(mut guard) = EFFORT_CACHE.lock() {
        *guard = Some((Instant::now(), levels.clone()));
    }
    levels
}

fn fetch_effort_levels_for(account: Option<&str>) -> Vec<String> {
    let Ok(bin) = claude_bin_for(account) else {
        return Vec::new();
    };
    let mut cmd = match normalize_account_id(account) {
        Some(id) => {
            let Ok(profile) =
                crate::cli_sandbox::profile_for(crate::cli_sandbox::CliKind::Claude, id)
            else {
                return Vec::new();
            };
            let spec = crate::cli_sandbox::spec_for_short_query(
                crate::cli_sandbox::CliKind::Claude,
                &profile,
            );
            match crate::cli_sandbox::wrap_cli_command(
                crate::cli_sandbox::CliKind::Claude,
                id,
                &bin,
                ["--help"],
                &spec,
            ) {
                Ok(c) => c,
                Err(_) => return Vec::new(),
            }
        }
        None => {
            let mut c = Command::new(&bin);
            c.arg("--help");
            c
        }
    };
    cmd.output()
        .ok()
        .map(|out| parse_effort_levels(&String::from_utf8_lossy(&out.stdout)))
        .unwrap_or_default()
}

/// Tách danh sách mức từ nội dung `claude --help`
pub fn parse_effort_levels(help: &str) -> Vec<String> {
    let Some(pos) = help.find("--effort <level>") else {
        return Vec::new();
    };
    let tail = &help[pos..];
    let Some(open) = tail.find('(') else {
        return Vec::new();
    };
    // Dấu ngoặc phải nằm trong mô tả của đúng tuỳ chọn --effort
    if open > 300 {
        return Vec::new();
    }
    let Some(close) = tail[open..].find(')') else {
        return Vec::new();
    };
    tail[open + 1..open + close]
        .split(',')
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty() && s.chars().all(|c| c.is_ascii_lowercase()))
        .collect()
}

/// Khóa `app_settings` lưu danh sách model Claude (JSON, id đầy đủ `claude-cli:...`) lấy lúc đăng nhập.
const SAVED_MODELS_KEY: &str = "claude_model_ids";

/// Id model Claude phát cho UI: `claude-cli:<model>-<mức>` cho từng mức CLI hỗ trợ,
/// hoặc `claude-cli:<model>` nếu không đọc được mức nào.
fn build_model_ids(base: &[String], levels: &[String]) -> Vec<String> {
    let mut ids = Vec::new();
    for model in base {
        if levels.is_empty() {
            ids.push(format!("claude-cli:{model}"));
        } else {
            for level in levels {
                ids.push(format!("claude-cli:{model}-{level}"));
            }
        }
    }
    ids
}

/// Danh sách model Claude đã lưu trong DB (rỗng nếu chưa có)
fn saved_claude_model_ids() -> Vec<String> {
    crate::infra::store::get_app_setting(SAVED_MODELS_KEY)
        .and_then(|raw| serde_json::from_str::<Vec<String>>(&raw).ok())
        .unwrap_or_default()
}

/// Danh sách model Claude UI dùng: đọc từ DB. Chưa có trong DB (đăng nhập trước khi có tính năng này,
/// hoặc đăng nhập ngoài app) thì lấy từ API một lần rồi lưu.
pub fn claude_model_ids() -> Vec<String> {
    let saved = saved_claude_model_ids();
    if !saved.is_empty() {
        return saved;
    }
    save_claude_model_ids_from_api()
}

/// Lấy model từ API rồi lưu vào DB. Gọi khi đăng nhập xong; bỏ cache cũ để không dùng kết quả trước đăng nhập.
pub fn save_claude_model_ids_from_api() -> Vec<String> {
    if let Ok(mut guard) = CLAUDE_MODELS_CACHE.lock() {
        *guard = None;
    }
    let ids = build_model_ids(&claude_base_models(), &effort_levels());
    if !ids.is_empty() {
        if let Ok(raw) = serde_json::to_string(&ids) {
            crate::infra::store::set_app_setting(SAVED_MODELS_KEY, &raw);
        }
    }
    ids
}

/// Xóa danh sách model đã lưu (khi đăng xuất)
pub fn clear_saved_claude_model_ids() {
    crate::infra::store::set_app_setting(SAVED_MODELS_KEY, "");
}

#[cfg(test)]
mod saved_model_tests {
    use super::*;

    #[test]
    fn expands_each_base_model_per_effort_level() {
        let base = vec!["claude-sonnet-5-5".to_string()];
        let levels = vec!["low".to_string(), "high".to_string()];
        assert_eq!(
            build_model_ids(&base, &levels),
            vec![
                "claude-cli:claude-sonnet-5-5-low",
                "claude-cli:claude-sonnet-5-5-high"
            ]
        );
    }

    #[test]
    fn without_levels_uses_plain_model_id() {
        let base = vec!["claude-haiku-5-5".to_string()];
        assert_eq!(
            build_model_ids(&base, &[]),
            vec!["claude-cli:claude-haiku-5-5"]
        );
    }
}

/// Tách hậu tố mức suy nghĩ khỏi id model: `claude-sonnet-5-5-high` → (`claude-sonnet-5-5`, Some(`high`))
pub fn split_effort(model: &str) -> (String, Option<String>) {
    split_effort_with(model, &effort_levels())
}

/// Tách hậu tố mức khỏi id model theo danh sách mức đã biết (hàm thuần, không gọi CLI)
pub fn split_effort_with(model: &str, levels: &[String]) -> (String, Option<String>) {
    for level in levels {
        if let Some(base) = model.strip_suffix(&format!("-{level}")) {
            if !base.is_empty() {
                return (base.to_string(), Some(level.clone()));
            }
        }
    }
    (model.to_string(), None)
}

/// Chuẩn hoá tên model gửi xuống CLI.
/// Alias ngắn (`sonnet`/`opus`/`haiku`) được ánh xạ sang ID đầy đủ có version,
/// vì CLI tự phân giải alias sang bản model cũ (vd. `haiku` → claude-haiku-4-5).
/// Rỗng, `default` hoặc model cũ của Antigravity (gemini-*) → model mặc định.
pub fn normalize_model(raw: &str) -> String {
    let m = raw.trim();
    match m {
        "" | "default" => CLAUDE_DEFAULT_MODEL.to_string(),
        "sonnet" => "claude-sonnet-5-5".to_string(),
        "opus" => "claude-opus-5-5".to_string(),
        "haiku" => "claude-haiku-5-5".to_string(),
        _ if m.starts_with("gemini") => CLAUDE_DEFAULT_MODEL.to_string(),
        _ => m.to_string(),
    }
}

#[cfg(test)]
mod effort_tests {
    use super::*;

    #[test]
    fn parses_effort_levels_from_help() {
        let help = "  --effort <level>                      Effort level for the current session\n                                        (low, medium, high, xhigh, max)\n  --environment <environment_id>        Create a new cloud session";
        assert_eq!(
            parse_effort_levels(help),
            vec!["low", "medium", "high", "xhigh", "max"]
        );
    }

    #[test]
    fn missing_option_gives_no_levels() {
        assert!(parse_effort_levels("  --model <model>  Model").is_empty());
    }

    #[test]
    fn ignores_parenthesis_far_from_effort_option() {
        let help = format!(
            "  --effort <level>  Effort level\n{}\n(low, high)",
            "x".repeat(400)
        );
        assert!(parse_effort_levels(&help).is_empty());
    }

    #[test]
    fn claude_bin_for_validates_sandbox_account_id() {
        assert_eq!(normalize_account_id(None), None);
        assert_eq!(normalize_account_id(Some("")), None);
        assert_eq!(normalize_account_id(Some("  ")), None);
        assert_eq!(normalize_account_id(Some("main")), None);
        assert_eq!(normalize_account_id(Some(" sb-123 ")), Some("sb-123"));
        assert!(claude_bin_for(Some("../escape")).is_err());
        assert!(claude_bin_for(Some("BAD_UPPER")).is_err());
    }
}

// ---------------------------------------------------------------------------
// Danh sách model lấy từ `initialize` của CLI (không hardcode)
// ---------------------------------------------------------------------------

const CLAUDE_MODELS_TTL: Duration = Duration::from_secs(600);
const CLAUDE_MODELS_EMPTY_TTL: Duration = Duration::from_secs(60);

static CLAUDE_MODELS_CACHE: std::sync::Mutex<Option<(Instant, Vec<String>, Duration)>> =
    std::sync::Mutex::new(None);

/// Model gốc của Claude (ID đầy đủ có version, không kèm mức), lấy từ `GET /v1/models` bằng token OAuth của
/// Claude Code CLI. Chưa đăng nhập, không đọc được token hoặc API lỗi thì trả về rỗng (không có model Claude).
/// Kết quả được cache: 10 phút khi có dữ liệu, 1 phút khi rỗng.
pub fn claude_base_models() -> Vec<String> {
    if let Ok(guard) = CLAUDE_MODELS_CACHE.lock() {
        if let Some((at, ids, ttl)) = guard.as_ref() {
            if at.elapsed() < *ttl {
                return ids.clone();
            }
        }
    }
    let ids = fetch_claude_base_models().unwrap_or_default();
    let ttl = if ids.is_empty() {
        CLAUDE_MODELS_EMPTY_TTL
    } else {
        CLAUDE_MODELS_TTL
    };
    if let Ok(mut guard) = CLAUDE_MODELS_CACHE.lock() {
        *guard = Some((Instant::now(), ids.clone(), ttl));
    }
    ids
}

/// Model từ `initialize` của CLI (kênh điều khiển, xem `control.rs`). Không gọi API và không đọc token OAuth.
fn fetch_claude_base_models() -> Option<Vec<String>> {
    let replies = super::control::query(&[]).ok()?;
    Some(parse_init_model_ids(&replies.init))
}

/// Id model gốc từ phản hồi `initialize`: lấy `resolvedModel` (ID đầy đủ có version) của mỗi model, bỏ alias
/// (`default`, `opus`...). Cùng bộ lọc với `parse_claude_model_ids`.
pub(crate) fn parse_init_model_ids(init: &Value) -> Vec<String> {
    let data: Vec<Value> = init
        .get("models")
        .and_then(Value::as_array)
        .map(|models| {
            models
                .iter()
                .filter_map(|m| {
                    let id = m
                        .get("resolvedModel")
                        .or_else(|| m.get("value"))
                        .and_then(Value::as_str)?;
                    Some(serde_json::json!({ "id": id }))
                })
                .collect()
        })
        .unwrap_or_default();
    parse_claude_model_ids(&serde_json::json!({ "data": data }))
}

/// Lọc phản hồi `GET /v1/models`: chỉ id `claude-*`, bỏ bản ghi có hậu tố ngày (`-20251101`, trùng alias), giữ thứ tự, bỏ trùng
pub(crate) fn parse_claude_model_ids(body: &Value) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let Some(data) = body.get("data").and_then(Value::as_array) else {
        return out;
    };
    for item in data {
        let Some(id) = item.get("id").and_then(Value::as_str) else {
            continue;
        };
        if !id.starts_with("claude-") || is_dated_snapshot(id) {
            continue;
        }
        if !out.iter().any(|x| x == id) {
            out.push(id.to_string());
        }
    }
    // Từ cao xuống thấp: phiên bản mới nhất trước, cùng phiên bản thì tên giảm dần
    out.sort_by(|a, b| {
        claude_version_key(b)
            .cmp(&claude_version_key(a))
            .then_with(|| b.cmp(a))
    });
    out
}

/// Các số trong id model, ví dụ `claude-opus-4-8` → [4, 8]. Dùng để sắp xếp từ cao xuống thấp.
fn claude_version_key(id: &str) -> Vec<u64> {
    id.split('-')
        .filter(|p| !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit()))
        .filter_map(|p| p.parse::<u64>().ok())
        .collect()
}

/// Tên hiển thị của model gốc, suy ra từ id (không cần bảng cố định):
/// `claude-fable-5-2` → `Claude Fable 5.2`
pub fn claude_display_name(base: &str) -> String {
    let rest = base.strip_prefix("claude-").unwrap_or(base);
    let mut family = String::new();
    let mut version: Vec<&str> = Vec::new();
    for part in rest.split('-').filter(|p| !p.is_empty()) {
        if part.bytes().all(|b| b.is_ascii_digit()) {
            version.push(part);
        } else if family.is_empty() {
            let mut chars = part.chars();
            if let Some(first) = chars.next() {
                family = first.to_uppercase().chain(chars).collect();
            }
        }
    }
    let mut name = String::from("Claude");
    if !family.is_empty() {
        name.push(' ');
        name.push_str(&family);
    }
    if !version.is_empty() {
        name.push(' ');
        name.push_str(&version.join("."));
    }
    name
}

/// `claude-sonnet-4-5-20250929`: hậu tố 8 chữ số là bản ghi theo ngày
fn is_dated_snapshot(id: &str) -> bool {
    id.rsplit('-')
        .next()
        .is_some_and(|s| s.len() == 8 && s.bytes().all(|b| b.is_ascii_digit()))
}

#[cfg(test)]
mod claude_model_list_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn keeps_claude_ids_in_order_and_drops_dated_snapshots() {
        let body = json!({"data": [
            {"id": "claude-sonnet-5-5"},
            {"id": "claude-haiku-4-5-20251001"},
            {"id": "claude-opus-5-5"},
            {"id": "gpt-4o"},
            {"id": "claude-sonnet-5-5"},
            {"type": "model"},
        ]});
        assert_eq!(
            parse_claude_model_ids(&body),
            vec![
                "claude-sonnet-5-5".to_string(),
                "claude-opus-5-5".to_string()
            ]
        );
    }

    #[test]
    fn sorts_newest_version_first() {
        let body = json!({"data": [
            {"id": "claude-opus-4-8"},
            {"id": "claude-fable-5"},
            {"id": "claude-haiku-5-5"},
            {"id": "claude-fable-5-2"},
        ]});
        assert_eq!(
            parse_claude_model_ids(&body),
            vec![
                "claude-haiku-5-5".to_string(),
                "claude-fable-5-2".to_string(),
                "claude-fable-5".to_string(),
                "claude-opus-4-8".to_string(),
            ]
        );
    }

    #[test]
    fn display_name_from_id() {
        assert_eq!(claude_display_name("claude-fable-5-2"), "Claude Fable 5.2");
        assert_eq!(
            claude_display_name("claude-sonnet-5-5"),
            "Claude Sonnet 5.5"
        );
        assert_eq!(claude_display_name("claude-opus-5"), "Claude Opus 5");
    }

    /// Phản hồi `initialize` thật (rút gọn) của CLI 2.1.341: alias và ID đầy đủ có cùng `resolvedModel`
    #[test]
    fn init_models_keep_full_ids_and_drop_aliases_and_dated() {
        let init = serde_json::json!({"models": [
            {"value": "default", "resolvedModel": "claude-opus-5-5"},
            {"value": "opus", "resolvedModel": "claude-opus-5-5"},
            {"value": "sonnet", "resolvedModel": "claude-sonnet-5-5"},
            {"value": "haiku", "resolvedModel": "claude-haiku-5-5"},
            {"value": "claude-haiku-4-5-20251001", "resolvedModel": "claude-haiku-4-5-20251001"},
            {"value": "claude-opus-4-6", "resolvedModel": "claude-opus-4-6"},
        ]});
        let ids = parse_init_model_ids(&init);
        assert_eq!(
            ids,
            vec![
                "claude-sonnet-5-5",
                "claude-opus-5-5",
                "claude-haiku-5-5",
                "claude-opus-4-6"
            ]
        );
    }

    #[test]
    fn init_without_models_gives_no_models() {
        assert!(parse_init_model_ids(&serde_json::json!({"account": {}})).is_empty());
    }

    #[test]
    fn missing_data_gives_no_models() {
        assert!(parse_claude_model_ids(&json!({"error": "x"})).is_empty());
    }

    #[test]
    fn dated_suffix_detection() {
        assert!(is_dated_snapshot("claude-opus-4-5-20251101"));
        assert!(!is_dated_snapshot("claude-opus-4-5"));
        assert!(!is_dated_snapshot("claude-fable-5-2"));
    }

    /// Chạy Claude Code CLI thật (không gọi model). Chạy: `cargo test live_ -- --ignored`
    #[test]
    #[ignore = "chạy Claude Code CLI thật"]
    fn live_models_come_from_cli_initialize() {
        let ids = super::claude_base_models();
        eprintln!("live models: {ids:?}");
        assert!(ids.iter().any(|id| id.starts_with("claude-")));
        assert!(ids.iter().all(|id| id.starts_with("claude-")));
    }
}
