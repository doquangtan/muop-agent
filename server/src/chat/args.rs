use super::*;

/// Thư mục dữ liệu của agy mà server dùng cho mọi lệnh: chat, hub, đăng nhập, `agy models`, đọc log.
/// Phải giống nhau ở tất cả các chỗ: token đăng nhập nằm ở đâu thì lệnh nào đọc đúng thư mục đó mới thấy.
/// Thư mục mặc định của CLI là `antigravity-cli`; trên Mac (phiên SSH lưu token ra file) hai thư mục này tách rời.
pub const AGY_APP_DATA_ARG: &str = "--app_data_dir=antigravity";

/// Nhãn source của session Claude Code, khớp với `ConversationSession.source` phía scanner
pub const CLAUDE_SOURCE: &str = "claude-cli";
/// Nhãn source của session Antigravity (agy)
pub const AGY_SOURCE: &str = "agy";
/// Nhãn source của session Codex (`codex app-server`). Phải khớp `source` mà scanner gắn cho session Codex,
/// nếu không bàn giao (`chat::handoff`) coi conversation là provider khác và chuyển sang conversation mới.
pub const CODEX_SOURCE: &str = crate::scanner::codex_rollout::SOURCE;

pub const OPENCODE_SOURCE: &str = "opencode";

pub(super) fn provider_source(provider: impl Into<TurnProvider>) -> &'static str {
    let TurnProvider::Cli(provider) = provider.into() else {
        return OPENCODE_SOURCE;
    };
    match provider {
        Provider::ClaudeCli => CLAUDE_SOURCE,
        Provider::Agy => AGY_SOURCE,
        Provider::Codex => CODEX_SOURCE,
    }
}

/// Tách lệnh `/plan` ở đầu prompt: trả về (có bật plan mode, nội dung còn lại)
pub(super) fn strip_plan_command(prompt: &str) -> (bool, &str) {
    match prompt.strip_prefix("/plan") {
        Some(rest) if rest.is_empty() || rest.starts_with(char::is_whitespace) => {
            (true, rest.trim())
        }
        _ => (false, prompt),
    }
}

/// Khóa cài đặt (bảng `app_settings`) lưu chế độ quyền của Claude: `ask` (hỏi từng tool, mặc định) hoặc `full`
pub const CLAUDE_PERMISSION_KEY: &str = "claude_permission_mode";

/// Khóa cấu hình thời gian chờ tối đa của lệnh Bash foreground (mili giây)
pub const BASH_TIMEOUT_KEY: &str = "bash_timeout_ms";
/// Mặc định 10 phút. CLI tự chuyển lệnh foreground sang nền sau 120 giây nếu không đặt, khiến model kết thúc
/// lượt trong khi lệnh (ví dụ build) còn chạy.
pub const DEFAULT_BASH_TIMEOUT_MS: u64 = 600_000;
const MIN_BASH_TIMEOUT_MS: u64 = 10_000;
const MAX_BASH_TIMEOUT_MS: u64 = 3_600_000;

/// Thời gian chờ lệnh Bash từ giá trị cấu hình (hàm thuần có test): không đọc được hoặc ngoài khoảng thì dùng mặc định
pub(crate) fn parse_bash_timeout_ms(raw: Option<&str>) -> u64 {
    raw.and_then(|v| v.trim().parse::<u64>().ok())
        .filter(|v| (MIN_BASH_TIMEOUT_MS..=MAX_BASH_TIMEOUT_MS).contains(v))
        .unwrap_or(DEFAULT_BASH_TIMEOUT_MS)
}

/// Thời gian chờ lệnh Bash truyền cho tiến trình Claude (`BASH_DEFAULT_TIMEOUT_MS`, `BASH_MAX_TIMEOUT_MS`)
pub(crate) fn claude_bash_timeout_ms() -> u64 {
    parse_bash_timeout_ms(crate::infra::store::get_app_setting(BASH_TIMEOUT_KEY).as_deref())
}
pub const CLAUDE_PERMISSION_ASK: &str = "ask";
pub const CLAUDE_PERMISSION_FULL: &str = "full";

/// Toàn quyền: Claude chạy mọi tool mà không hỏi từng lệnh. Mặc định là hỏi.
pub fn claude_full_access() -> bool {
    crate::infra::store::get_app_setting(CLAUDE_PERMISSION_KEY).as_deref()
        == Some(CLAUDE_PERMISSION_FULL)
}

/// Preset toàn cục của hub agy coi là "toàn quyền" (agy không hỏi lệnh nào)
pub fn agy_preset_is_full(preset: &str) -> bool {
    matches!(
        preset,
        "AGENT_PERMISSION_PRESET_TURBO"
            | "AGENT_PERMISSION_PRESET_AUTO"
            | "AGENT_PERMISSION_PRESET_NONE"
    )
}

/// Đọc preset toàn cục của hub agy và trả `true` nếu agy đang hỏi trước khi chạy lệnh.
/// Không gọi được hub thì coi là toàn quyền (hành vi cũ).
pub fn agy_permission_is_ask() -> bool {
    agy_permission_is_ask_for(&crate::agy_account::AccountKey::Main)
}

/// Như [`agy_permission_is_ask`] nhưng cho hub của một tài khoản cụ thể (mỗi tài khoản sandbox có preset riêng).
#[allow(dead_code)]
pub fn agy_permission_is_ask_for(account: &crate::agy_account::AccountKey) -> bool {
    let Some(client) = crate::agy_account::hub_client_for(account) else {
        return false;
    };
    client
        .call(
            "GetPermissionSettings",
            &serde_json::json!({}),
            std::time::Duration::from_secs(5),
        )
        .ok()
        .and_then(|v| {
            v.get("globalPreset")
                .and_then(|p| p.as_str())
                .map(agy_preset_is_full)
        })
        .map(|full| !full)
        .unwrap_or(false)
}

/// Đặt preset toàn cục của hub agy của một tài khoản: toàn quyền (TURBO) hoặc hỏi (DEFAULT). Áp dụng cho cả Antigravity IDE.
#[allow(dead_code)]
pub fn agy_set_preset_for(
    account: &crate::agy_account::AccountKey,
    full: bool,
) -> Result<(), String> {
    let client = pick_hub_client(account, crate::agy_account::hub_client_for)?
        .ok_or_else(|| "Chưa đăng nhập agy hoặc hub chưa chạy".to_string())?;
    let preset = if full {
        "AGENT_PERMISSION_PRESET_TURBO"
    } else {
        "AGENT_PERMISSION_PRESET_DEFAULT"
    };
    client
        .call(
            "UpdatePermissionSettings",
            &serde_json::json!({ "preset": preset }),
            std::time::Duration::from_secs(10),
        )
        .map(|_| ())
}

/// Lưu chế độ quyền của Claude. Trả `false` khi không ghi được DB.
pub fn set_claude_full_access(full: bool) -> bool {
    let mode = if full {
        CLAUDE_PERMISSION_FULL
    } else {
        CLAUDE_PERMISSION_ASK
    };
    crate::infra::store::set_app_setting(CLAUDE_PERMISSION_KEY, mode)
}

/// System prompt thêm vào mọi lượt Claude: đường dẫn project và cách theo dõi tác vụ nhiều bước.
fn claude_cwd_prompt(cwd: &str) -> String {
    format!(
        "Thư mục project đang làm việc là: {cwd}. Mọi thao tác đọc/ghi file và lệnh shell phải thực hiện trong thư mục này. Khi người dùng hỏi về thư mục hiện tại, hãy trả lời theo đường dẫn trên.\n\nKhi thực hiện tác vụ có từ 3 bước trở lên hoặc nhiều công đoạn, hãy chủ động dùng tool `TaskCreate` (tham số `subject`, `description`) để tạo từng bước và tool `TaskUpdate` (tham số `taskId`, `status`: `in_progress`, `completed`) để cập nhật trạng thái theo tiến trình thực tế, giúp người dùng theo dõi. Nếu chưa thấy schema của hai tool này thì gọi `ToolSearch` với query `select:TaskCreate,TaskUpdate` trước."
    )
}

/// Tham số để nạp lại một conversation Claude chỉ nhằm truy vấn điều khiển (ví dụ `get_context_usage`),
/// giống một lượt thật: cùng model, system prompt, thư mục làm việc. Không gửi lượt nào.
pub(crate) fn claude_context_args(model: &str, conv_id: &str, cwd: &str) -> Vec<String> {
    let (base_model, _) = crate::claude::code::split_effort(model);
    vec![
        "--model".to_string(),
        base_model,
        "--append-system-prompt".to_string(),
        claude_cwd_prompt(cwd),
        "--resume".to_string(),
        conv_id.to_string(),
        "--add-dir".to_string(),
        cwd.to_string(),
    ]
}

/// Tham số `claude`. Nội dung lượt (chữ + ảnh) luôn được gửi qua stdin dạng stream-json, nên không có
/// prompt trong argv. `--permission-prompt-tool stdio` để CLI hỏi người dùng qua control protocol
/// (tool `AskUserQuestion`): tiến trình chờ đáp án trên stdin trong cùng lượt.
pub(super) fn claude_args(
    model: &str,
    conv_id: Option<&str>,
    cwd: &str,
    plan_mode: bool,
    full_access: bool,
) -> Vec<String> {
    // Claude Code không tự nhận thư mục làm việc từ tiến trình cha một cách đáng tin cậy,
    // nên đưa đường dẫn project vào system prompt và cấp quyền truy cập thư mục đó tường minh.
    let cwd_prompt = claude_cwd_prompt(cwd);
    // Mức suy nghĩ nằm ở hậu tố của id model (ví dụ `...-high`): tách ra và truyền bằng --effort
    let (base_model, effort) = crate::claude::code::split_effort(model);
    let mut args: Vec<String> = vec!["--input-format".to_string(), "stream-json".to_string()];
    args.extend([
        "--output-format".to_string(),
        "stream-json".to_string(),
        "--verbose".to_string(),
        "--include-partial-messages".to_string(),
        "--model".to_string(),
        base_model,
    ]);
    if let Some(level) = effort {
        args.push("--effort".to_string());
        args.push(level);
    }
    args.push("--append-system-prompt".to_string());
    args.push(cwd_prompt);
    args.push("--permission-prompt-tool".to_string());
    args.push("stdio".to_string());
    // Chế độ quyền mặc định như extension Claude Code: tool cần quyền được hỏi người dùng qua
    // `can_use_tool` (xem `chat::claude_channel`). Plan mode thêm `--permission-mode plan` (không đi kèm bypass).
    // Toàn quyền (cài đặt của người dùng): không hỏi từng tool.
    if plan_mode {
        args.push("--permission-mode".to_string());
        args.push("plan".to_string());
    } else if full_access {
        args.push("--dangerously-skip-permissions".to_string());
    }
    if let Some(cid) = conv_id {
        args.push("--resume".to_string());
        args.push(cid.to_string());
    }
    // `--add-dir` nhận nhiều giá trị nên đặt cuối cùng
    args.push("--add-dir".to_string());
    args.push(cwd.to_string());
    args
}

// ---------------------------------------------------------------------------
// Tài khoản agy của conversation (Main hoặc sandbox bwrap)
// ---------------------------------------------------------------------------

/// Lỗi khi tài khoản sandbox chưa đăng nhập hoặc hub của nó không chạy. Không bao giờ rơi về Main.
pub(crate) fn sandbox_not_logged_in_error(label: &str) -> String {
    format!("Tài khoản sandbox {label} chưa đăng nhập")
}

/// Lỗi khi đổi tài khoản của conversation đã có lượt chạy (lịch sử nằm trong thư mục profile của tài khoản cũ).
pub(crate) const ACCOUNT_CHANGE_AFTER_TURN_ERR: &str = "Không đổi được tài khoản agy của cuộc hội thoại đã có lượt chạy: \
lịch sử gắn với dữ liệu của tài khoản hiện tại, đổi sẽ mất lịch sử. Hãy tạo cuộc hội thoại mới để dùng tài khoản khác.";

/// Nhãn hiển thị của tài khoản (nhãn người dùng đặt cho sandbox, hoặc mã nếu không đọc được).
pub(crate) fn account_label(account: &crate::agy_account::AccountKey) -> String {
    match account {
        crate::agy_account::AccountKey::Main => "chính".to_string(),
        crate::agy_account::AccountKey::Sandbox(id) => {
            match crate::infra::store::get_agy_sandbox_account(id) {
                Ok(Some(row)) if !row.label.trim().is_empty() => row.label,
                _ => id.clone(),
            }
        }
    }
}

/// Tài khoản agy của conversation: đọc từ store (rỗng hoặc chưa gắn = Main).
pub(crate) fn agy_account_of(
    conversation_id: &str,
) -> Result<crate::agy_account::AccountKey, String> {
    let linked = if conversation_id.is_empty() {
        None
    } else {
        crate::infra::store::get_conversation_agy_account(conversation_id)
    };
    crate::agy_account::AccountKey::from_account_id(linked.as_deref())
}

/// Chọn tài khoản cho lượt chat từ liên kết đã lưu và tài khoản client yêu cầu (`agyAccountId`).
/// Conversation đã có lượt (`is_resume`) không được đổi tài khoản; conversation mới lấy tài khoản được yêu cầu.
pub(crate) fn resolve_turn_account(
    linked: Option<&str>,
    requested: Option<&str>,
    is_resume: bool,
) -> Result<crate::agy_account::AccountKey, String> {
    use crate::agy_account::AccountKey;
    let current = AccountKey::from_account_id(linked)?;
    let Some(requested) = requested.map(str::trim) else {
        return Ok(current);
    };
    let wanted = AccountKey::from_account_id(Some(requested))?;
    if is_resume && wanted != current {
        return Err(ACCOUNT_CHANGE_AFTER_TURN_ERR.to_string());
    }
    Ok(wanted)
}

/// Chọn hub theo tài khoản bằng hàm tra cứu `lookup`.
/// - Main: trả đúng kết quả của `lookup` (`None` được phép, caller giữ hành vi cũ là dùng ACP).
/// - Sandbox: không có hub thì báo lỗi "chưa đăng nhập", không bao giờ rơi về hub của Main.
pub(crate) fn pick_hub_client<F>(
    account: &crate::agy_account::AccountKey,
    lookup: F,
) -> Result<Option<crate::agy_hub::HubClient>, String>
where
    F: FnOnce(&crate::agy_account::AccountKey) -> Option<crate::agy_hub::HubClient>,
{
    match account {
        crate::agy_account::AccountKey::Main => Ok(lookup(account)),
        crate::agy_account::AccountKey::Sandbox(_) => match lookup(account) {
            Some(client) => Ok(Some(client)),
            None => Err(sandbox_not_logged_in_error(&account_label(account))),
        },
    }
}

/// Hub lượt chat (Cascade) của tài khoản, mở hub nếu chưa chạy.
pub(crate) fn chat_hub_client_of(
    account: &crate::agy_account::AccountKey,
) -> Result<Option<crate::agy_hub::HubClient>, String> {
    pick_hub_client(account, crate::agy_account::chat_hub_client_for)
}

/// Ghi liên kết conversation → tài khoản sandbox (conversation mới). Main không cần liên kết.
pub(crate) fn link_conversation_account(account: &crate::agy_account::AccountKey, cid: &str) {
    let crate::agy_account::AccountKey::Sandbox(id) = account else {
        return;
    };
    if cid.is_empty() || cid == "new" {
        return;
    }
    if crate::infra::store::get_conversation_agy_account(cid).as_deref() == Some(id.as_str()) {
        return;
    }
    if let Err(e) = crate::infra::store::set_conversation_agy_account(cid, id) {
        eprintln!("[AGY_ACCOUNT] không gắn conversation {cid} với tài khoản sandbox {id}: {e}");
    }
}

// ---------------------------------------------------------------------------
// Tài khoản CLI sandbox dùng chung cho Claude Code và Codex (Main hoặc bwrap)
// ---------------------------------------------------------------------------

/// Ánh xạ [`Provider`] sang [`crate::cli_sandbox::CliKind`] (`None` với agy).
pub(crate) fn cli_kind_of(provider: Provider) -> Option<crate::cli_sandbox::CliKind> {
    match provider {
        Provider::ClaudeCli => Some(crate::cli_sandbox::CliKind::Claude),
        Provider::Codex => Some(crate::cli_sandbox::CliKind::Codex),
        Provider::Agy => None,
    }
}

/// Tên hiển thị tiếng Việt ngắn của CLI sandbox (`Claude` / `Codex`).
pub(crate) fn cli_provider_display_name(kind: crate::cli_sandbox::CliKind) -> &'static str {
    match kind {
        crate::cli_sandbox::CliKind::Claude => "Claude",
        crate::cli_sandbox::CliKind::Codex => "Codex",
    }
}

/// Lỗi khi cố đổi tài khoản Claude/Codex của conversation đã có lượt chạy.
pub(crate) fn cli_account_change_error(kind: crate::cli_sandbox::CliKind) -> String {
    format!(
        "Không đổi được tài khoản {} của cuộc hội thoại đã có lượt chạy: lịch sử gắn với dữ liệu của tài khoản hiện tại, đổi sẽ mất lịch sử. Hãy tạo cuộc hội thoại mới để dùng tài khoản khác.",
        cli_provider_display_name(kind)
    )
}

/// Lỗi khi tài khoản Claude/Codex sandbox không tồn tại trong DB. Không bao giờ rơi về Main.
pub(crate) fn cli_account_not_found_error(kind: crate::cli_sandbox::CliKind, id: &str) -> String {
    format!(
        "Không tìm thấy tài khoản {} sandbox '{id}'",
        cli_provider_display_name(kind)
    )
}

/// Lỗi khi tài khoản Claude/Codex sandbox chưa đăng nhập. Không bao giờ rơi về Main.
pub(crate) fn cli_account_not_logged_in_error(
    kind: crate::cli_sandbox::CliKind,
    label: &str,
) -> String {
    format!(
        "Tài khoản {} sandbox {label} chưa đăng nhập",
        cli_provider_display_name(kind)
    )
}

/// Nhãn hiển thị của tài khoản CLI sandbox (tên người dùng đặt, hoặc mã nếu chưa có/không đọc được).
pub(crate) fn cli_account_label(kind: crate::cli_sandbox::CliKind, id: &str) -> String {
    match crate::infra::store::get_cli_sandbox_account(kind.provider_key(), id) {
        Ok(Some(row)) if !row.label.trim().is_empty() => row.label,
        _ => id.to_string(),
    }
}

/// Chuẩn hóa mã tài khoản CLI (`None`, rỗng hoặc `"main"` = Main -> `Ok(None)`; sandbox phải qua `validate_id`).
pub(crate) fn normalize_cli_account(raw: Option<&str>) -> Result<Option<String>, String> {
    let Some(trimmed) = raw
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("main"))
    else {
        return Ok(None);
    };
    crate::cli_sandbox::validate_id(trimmed)?;
    Ok(Some(trimmed.to_string()))
}

/// Đọc mã tài khoản CLI sandbox đã gắn với `conversation_id` cho đúng `kind` (`None` = Main hoặc provider khác).
pub(crate) fn linked_cli_account_of(
    kind: crate::cli_sandbox::CliKind,
    conversation_id: &str,
) -> Option<String> {
    let cid = conversation_id.trim();
    if cid.is_empty() {
        return None;
    }
    crate::infra::store::get_conversation_cli_account(cid)
        .filter(|row| row.provider == kind.provider_key())
        .map(|row| row.account_id)
}

/// Chọn tài khoản cho lượt chat của cả ba provider (`Agy`, `ClaudeCli`, `Codex`) từ liên kết đã lưu
/// và tài khoản client yêu cầu (`agyAccountId` / `cliAccountId` / hậu tố `@id`).
///
/// - Trả `Ok(None)` = Main, `Ok(Some(id))` = tài khoản sandbox hợp lệ.
/// - Conversation cũ (`is_resume = true`) giữ tài khoản đã gắn; yêu cầu tài khoản khác bị từ chối.
/// - Conversation mới dùng tài khoản được yêu cầu (thiếu = Main).
pub(crate) fn resolve_turn_account_for(
    provider: Provider,
    linked: Option<&str>,
    requested: Option<&str>,
    is_resume: bool,
) -> Result<Option<String>, String> {
    match provider {
        Provider::Agy => match resolve_turn_account(linked, requested, is_resume)? {
            crate::agy_account::AccountKey::Main => Ok(None),
            crate::agy_account::AccountKey::Sandbox(id) => Ok(Some(id)),
        },
        Provider::ClaudeCli | Provider::Codex => {
            let kind = cli_kind_of(provider).expect("ClaudeCli/Codex luôn có CliKind");
            let current = normalize_cli_account(linked)?;
            let Some(req_raw) = requested.map(str::trim) else {
                return Ok(current);
            };
            let wanted = normalize_cli_account(Some(req_raw))?;
            if is_resume && wanted != current {
                return Err(cli_account_change_error(kind));
            }
            Ok(wanted)
        }
    }
}

/// Kiểm tra tài khoản CLI sandbox tồn tại và đã đăng nhập (hàm thuần có thể tiêm backend để test).
/// Main (`None`) trả `Ok(None)` ngay mà không chạm DB/CLI. Sandbox thiếu hoặc chưa đăng nhập trả lỗi
/// tiếng Việt rõ ràng, KHÔNG BAO GIỜ rơi về Main.
pub(crate) fn verify_cli_account_ready_with<F, G>(
    kind: crate::cli_sandbox::CliKind,
    account: Option<&str>,
    lookup_label: F,
    check_logged_in: G,
) -> Result<Option<String>, String>
where
    F: FnOnce(&str) -> Result<Option<String>, String>,
    G: FnOnce(&str) -> Result<bool, String>,
{
    let Some(id) = normalize_cli_account(account)? else {
        return Ok(None);
    };
    let Some(raw_label) = lookup_label(&id)? else {
        return Err(cli_account_not_found_error(kind, &id));
    };
    let label = if raw_label.trim().is_empty() {
        id.clone()
    } else {
        raw_label
    };
    if !check_logged_in(&id)? {
        return Err(cli_account_not_logged_in_error(kind, &label));
    }
    Ok(Some(id))
}

/// Ghi liên kết conversation → tài khoản CLI sandbox (Claude/Codex). Main không cần liên kết.
pub(crate) fn link_conversation_cli_account(
    kind: crate::cli_sandbox::CliKind,
    account: Option<&str>,
    cid: &str,
) {
    let Some(id) = account
        .map(str::trim)
        .filter(|a| !a.is_empty() && !a.eq_ignore_ascii_case("main"))
    else {
        return;
    };
    let cid = cid.trim();
    if cid.is_empty() || cid == "new" || cid.starts_with("sim-") {
        return;
    }
    if let Some(existing) = crate::infra::store::get_conversation_cli_account(cid) {
        if existing.provider == kind.provider_key() && existing.account_id == id {
            return;
        }
    }
    if let Err(e) = crate::infra::store::set_conversation_cli_account(cid, kind.provider_key(), id)
    {
        eprintln!(
            "[CLI_ACCOUNT] không gắn conversation {cid} với tài khoản {} sandbox {id}: {e}",
            kind.provider_key()
        );
    }
}

/// Quyết định đích làm mới quota khi một lượt bắt đầu hoặc kết thúc (hàm thuần để kiểm thử).
/// Đảm bảo lượt sandbox của Claude/Codex KHÔNG BAO GIỜ kích hoạt làm mới quota của tài khoản Main.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum QuotaRefreshTarget {
    Agy(crate::agy_account::AccountKey),
    ClaudeMain,
    CodexMain,
    /// Tài khoản sandbox Claude/Codex: làm mới đúng tài khoản đó, không chạm Main
    /// (`quota_refresh::request_for_cli_account`).
    CliSandbox,
    None,
}

pub(crate) fn quota_refresh_target(
    provider: Provider,
    agy_account: Option<&crate::agy_account::AccountKey>,
    cli_account: Option<&str>,
) -> QuotaRefreshTarget {
    match provider {
        Provider::Agy => match agy_account {
            Some(account) => QuotaRefreshTarget::Agy(account.clone()),
            None => QuotaRefreshTarget::None,
        },
        Provider::ClaudeCli => match normalize_cli_account(cli_account) {
            Ok(None) => QuotaRefreshTarget::ClaudeMain,
            Ok(Some(_)) => QuotaRefreshTarget::CliSandbox,
            Err(_) => QuotaRefreshTarget::None,
        },
        Provider::Codex => match normalize_cli_account(cli_account) {
            Ok(None) => QuotaRefreshTarget::CodexMain,
            Ok(Some(_)) => QuotaRefreshTarget::CliSandbox,
            Err(_) => QuotaRefreshTarget::None,
        },
    }
}

/// Làm mới quota cho đúng tài khoản chạy lượt (Main hoặc sandbox agy).
/// Lượt Claude/Codex sandbox KHÔNG gọi `quota_refresh::request` của Main.
pub(crate) fn request_turn_quota_refresh(
    state: &AppState,
    provider: Provider,
    agy_account: Option<&crate::agy_account::AccountKey>,
    cli_account: Option<&str>,
) {
    match quota_refresh_target(provider, agy_account, cli_account) {
        QuotaRefreshTarget::Agy(account) => crate::agy_account::request_refresh_for(&account),
        QuotaRefreshTarget::ClaudeMain => {
            crate::scanner::quota_refresh::request(state, Provider::ClaudeCli)
        }
        QuotaRefreshTarget::CodexMain => {
            crate::scanner::quota_refresh::request(state, Provider::Codex)
        }
        QuotaRefreshTarget::CliSandbox => {
            crate::scanner::quota_refresh::request_for_cli_account(state, provider, cli_account)
        }
        QuotaRefreshTarget::None => {}
    }
}

#[cfg(test)]
mod account_routing_tests {
    use super::*;
    use crate::agy_account::AccountKey;
    use crate::agy_hub::HubClient;
    use std::cell::RefCell;

    fn sandbox(id: &str) -> AccountKey {
        AccountKey::Sandbox(id.to_string())
    }

    #[test]
    fn main_conversation_keeps_main_hub_and_allows_missing_hub() {
        let seen = RefCell::new(Vec::new());
        let picked = pick_hub_client(&AccountKey::Main, |a| {
            seen.borrow_mut().push(a.clone());
            Some(HubClient::new(1111, "main"))
        })
        .unwrap();
        assert!(picked.is_some());
        assert_eq!(*seen.borrow(), vec![AccountKey::Main]);
        // Main không có hub: không lỗi, caller dùng ACP như cũ
        assert!(pick_hub_client(&AccountKey::Main, |_| None)
            .unwrap()
            .is_none());
    }

    #[test]
    fn sandbox_conversation_uses_its_own_hub_not_main() {
        let seen = RefCell::new(Vec::new());
        let picked = pick_hub_client(&sandbox("acc-1"), |a| {
            seen.borrow_mut().push(a.clone());
            Some(HubClient::new(2222, "sb"))
        })
        .unwrap();
        assert!(picked.is_some());
        assert_eq!(*seen.borrow(), vec![sandbox("acc-1")]);
    }

    #[test]
    fn sandbox_without_hub_reports_not_logged_in_instead_of_main() {
        let err = pick_hub_client(&sandbox("acc-9"), |_| None).unwrap_err();
        // Không có nhãn trong DB thì nhãn là mã tài khoản
        assert_eq!(err, "Tài khoản sandbox acc-9 chưa đăng nhập");
        assert_eq!(
            sandbox_not_logged_in_error("Công việc"),
            "Tài khoản sandbox Công việc chưa đăng nhập"
        );
    }

    #[test]
    fn new_conversation_takes_requested_account() {
        assert_eq!(
            resolve_turn_account(None, Some("acc-1"), false).unwrap(),
            sandbox("acc-1")
        );
        assert_eq!(
            resolve_turn_account(None, Some("main"), false).unwrap(),
            AccountKey::Main
        );
        assert_eq!(
            resolve_turn_account(None, Some(""), false).unwrap(),
            AccountKey::Main
        );
        assert_eq!(
            resolve_turn_account(None, None, false).unwrap(),
            AccountKey::Main
        );
    }

    #[test]
    fn existing_conversation_keeps_linked_account() {
        assert_eq!(
            resolve_turn_account(Some("acc-1"), None, true).unwrap(),
            sandbox("acc-1")
        );
        assert_eq!(
            resolve_turn_account(None, None, true).unwrap(),
            AccountKey::Main
        );
        // Yêu cầu trùng tài khoản hiện tại thì hợp lệ
        assert_eq!(
            resolve_turn_account(Some("acc-1"), Some("acc-1"), true).unwrap(),
            sandbox("acc-1")
        );
        assert_eq!(
            resolve_turn_account(None, Some("main"), true).unwrap(),
            AccountKey::Main
        );
    }

    #[test]
    fn changing_account_after_first_turn_is_rejected() {
        let err = resolve_turn_account(Some("acc-1"), Some("acc-2"), true).unwrap_err();
        assert_eq!(err, ACCOUNT_CHANGE_AFTER_TURN_ERR);
        assert!(resolve_turn_account(None, Some("acc-1"), true).is_err());
        assert!(resolve_turn_account(Some("acc-1"), Some("main"), true).is_err());
    }

    #[test]
    fn invalid_account_id_is_rejected() {
        assert!(resolve_turn_account(None, Some("../etc"), false).is_err());
    }

    #[test]
    fn resolve_turn_account_three_providers_new_and_resume() {
        for provider in [Provider::Agy, Provider::ClaudeCli, Provider::Codex] {
            // Conversation mới: thiếu / rỗng / main -> Main; sandbox hợp lệ -> Some(id)
            assert_eq!(
                resolve_turn_account_for(provider, None, None, false).unwrap(),
                None
            );
            assert_eq!(
                resolve_turn_account_for(provider, None, Some(""), false).unwrap(),
                None
            );
            assert_eq!(
                resolve_turn_account_for(provider, None, Some("main"), false).unwrap(),
                None
            );
            assert_eq!(
                resolve_turn_account_for(provider, None, Some("sb-0123456789ab"), false).unwrap(),
                Some("sb-0123456789ab".to_string())
            );
            // Conversation cũ: giữ tài khoản đã gắn khi không yêu cầu; trùng thì cho qua
            assert_eq!(
                resolve_turn_account_for(provider, Some("sb-0123456789ab"), None, true).unwrap(),
                Some("sb-0123456789ab".to_string())
            );
            assert_eq!(
                resolve_turn_account_for(
                    provider,
                    Some("sb-0123456789ab"),
                    Some("sb-0123456789ab"),
                    true
                )
                .unwrap(),
                Some("sb-0123456789ab".to_string())
            );
            assert_eq!(
                resolve_turn_account_for(provider, None, Some("main"), true).unwrap(),
                None
            );
            // Đổi tài khoản sau lượt đầu bị từ chối ở cả ba provider (Main↔sandbox và sandbox↔sandbox)
            assert!(
                resolve_turn_account_for(provider, None, Some("sb-0123456789ab"), true).is_err()
            );
            assert!(resolve_turn_account_for(
                provider,
                Some("sb-0123456789ab"),
                Some("main"),
                true
            )
            .is_err());
            assert!(resolve_turn_account_for(
                provider,
                Some("sb-0123456789ab"),
                Some("sb-fedcba987654"),
                true
            )
            .is_err());
            // Mã tài khoản không hợp lệ luôn bị từ chối, không rơi về Main
            assert!(resolve_turn_account_for(provider, None, Some("../escape"), false).is_err());
            assert!(resolve_turn_account_for(provider, None, Some("SB-UPPER"), false).is_err());
        }
    }

    #[test]
    fn verify_cli_account_ready_rejects_missing_or_logged_out_without_falling_back_to_main() {
        use crate::cli_sandbox::CliKind;
        for kind in [CliKind::Claude, CliKind::Codex] {
            // Main không cần tra DB/auth
            assert_eq!(
                verify_cli_account_ready_with(
                    kind,
                    None,
                    |_| unreachable!("Main không tra DB"),
                    |_| unreachable!("Main không kiểm đăng nhập"),
                )
                .unwrap(),
                None
            );
            assert_eq!(
                verify_cli_account_ready_with(
                    kind,
                    Some("main"),
                    |_| unreachable!("Main không tra DB"),
                    |_| unreachable!("Main không kiểm đăng nhập"),
                )
                .unwrap(),
                None
            );
            // Sandbox tồn tại và đã đăng nhập
            assert_eq!(
                verify_cli_account_ready_with(
                    kind,
                    Some("sb-0123456789ab"),
                    |_| Ok(Some("Công việc".to_string())),
                    |_| Ok(true),
                )
                .unwrap(),
                Some("sb-0123456789ab".to_string())
            );
            // Sandbox không tồn tại -> lỗi tiếng Việt, KHÔNG rơi về Main
            let err = verify_cli_account_ready_with(
                kind,
                Some("sb-000000000000"),
                |_| Ok(None),
                |_| unreachable!("không kiểm đăng nhập khi không tồn tại"),
            )
            .unwrap_err();
            assert!(err.contains("Không tìm thấy tài khoản"), "{err}");
            assert!(err.contains("sb-000000000000"), "{err}");

            // Sandbox chưa đăng nhập -> lỗi tiếng Việt kèm nhãn, KHÔNG rơi về Main
            let err = verify_cli_account_ready_with(
                kind,
                Some("sb-0123456789ab"),
                |_| Ok(Some("Công việc".to_string())),
                |_| Ok(false),
            )
            .unwrap_err();
            assert!(err.contains("Công việc"), "{err}");
            assert!(err.contains("chưa đăng nhập"), "{err}");

            // Mã sai định dạng -> lỗi trước khi tra DB
            assert!(verify_cli_account_ready_with(
                kind,
                Some("../bad"),
                |_| unreachable!(),
                |_| unreachable!(),
            )
            .is_err());
        }
    }

    #[test]
    fn quota_refresh_target_never_hits_main_for_cli_sandbox() {
        assert_eq!(
            quota_refresh_target(Provider::ClaudeCli, None, None),
            QuotaRefreshTarget::ClaudeMain
        );
        assert_eq!(
            quota_refresh_target(Provider::ClaudeCli, None, Some("main")),
            QuotaRefreshTarget::ClaudeMain
        );
        assert_eq!(
            quota_refresh_target(Provider::ClaudeCli, None, Some("sb-0123456789ab")),
            QuotaRefreshTarget::CliSandbox
        );
        assert_eq!(
            quota_refresh_target(Provider::Codex, None, None),
            QuotaRefreshTarget::CodexMain
        );
        assert_eq!(
            quota_refresh_target(Provider::Codex, None, Some("sb-0123456789ab")),
            QuotaRefreshTarget::CliSandbox
        );
        assert_eq!(
            quota_refresh_target(Provider::Agy, Some(&AccountKey::Main), None),
            QuotaRefreshTarget::Agy(AccountKey::Main)
        );
        assert_eq!(
            quota_refresh_target(Provider::Agy, Some(&sandbox("sb-0123456789ab")), None),
            QuotaRefreshTarget::Agy(sandbox("sb-0123456789ab"))
        );
    }
}

#[cfg(test)]
mod claude_effort_args_tests {
    use super::*;

    fn arg_after(args: &[String], flag: &str) -> Option<String> {
        args.iter()
            .position(|a| a == flag)
            .and_then(|i| args.get(i + 1).cloned())
    }

    #[test]
    fn agy_text_in_same_step_is_appended_as_is() {
        let mut committed = String::new();
        let mut step = None;
        append_agy_text(&mut committed, &mut step, Some(3), "Tôi sẽ ");
        append_agy_text(&mut committed, &mut step, Some(3), "đọc file.");
        assert_eq!(committed, "Tôi sẽ đọc file.");
    }

    #[test]
    fn agy_text_across_steps_gets_paragraph_break() {
        let mut committed = String::new();
        let mut step = None;
        append_agy_text(&mut committed, &mut step, Some(1), "Tôi sẽ đọc file.");
        append_agy_text(&mut committed, &mut step, Some(3), "Đã đọc xong.");
        assert_eq!(committed, "Tôi sẽ đọc file.\n\nĐã đọc xong.");
    }

    #[test]
    fn agy_no_extra_break_when_previous_text_ends_with_newline() {
        let mut committed = String::new();
        let mut step = None;
        append_agy_text(&mut committed, &mut step, Some(1), "Dòng một.\n");
        append_agy_text(&mut committed, &mut step, Some(3), "Dòng hai.");
        assert_eq!(committed, "Dòng một.\nDòng hai.");
    }

    #[test]
    fn effort_suffix_becomes_effort_flag() {
        // Hàm thuần với danh sách mức cho sẵn: không phụ thuộc việc tìm được CLI `claude` trên máy
        let levels: Vec<String> = ["low", "medium", "high", "xhigh", "max"]
            .iter()
            .map(|s| s.to_string())
            .collect();
        let (base, effort) =
            crate::claude::code::split_effort_with("claude-sonnet-5-5-high", &levels);
        assert_eq!(base, "claude-sonnet-5-5");
        assert_eq!(effort.as_deref(), Some("high"));
        let (base, effort) = crate::claude::code::split_effort_with("claude-sonnet-5-5", &levels);
        assert_eq!(base, "claude-sonnet-5-5");
        assert_eq!(effort, None);
    }

    #[test]
    fn model_without_suffix_has_no_effort_flag() {
        let args = claude_args("claude-opus-5-5", None, "/tmp", false, false);
        assert_eq!(
            arg_after(&args, "--model").as_deref(),
            Some("claude-opus-5-5")
        );
        assert!(!args.iter().any(|a| a == "--effort"));
    }

    #[test]
    fn claude_always_streams_input_and_asks_via_stdio() {
        let args = claude_args("claude-haiku-5-5", Some("cid-1"), "/tmp", false, false);
        assert!(!args.iter().any(|a| a == "-p"));
        assert_eq!(
            arg_after(&args, "--input-format").as_deref(),
            Some("stream-json")
        );
        assert_eq!(
            arg_after(&args, "--permission-prompt-tool").as_deref(),
            Some("stdio")
        );
        assert_eq!(arg_after(&args, "--resume").as_deref(), Some("cid-1"));
        // Không tự duyệt mọi tool: tool cần quyền được hỏi người dùng
        assert!(!args.iter().any(|a| a == "--dangerously-skip-permissions"));
    }

    #[test]
    fn plan_mode_has_no_bypass_flag() {
        let args = claude_args("claude-haiku-5-5", None, "/tmp", true, false);
        assert!(!args.iter().any(|a| a == "--dangerously-skip-permissions"));
        assert_eq!(
            arg_after(&args, "--permission-mode").as_deref(),
            Some("plan")
        );
    }

    #[test]
    fn full_access_adds_bypass_flag_only_outside_plan_mode() {
        let full = claude_args("claude-haiku-5-5", None, "/tmp", false, true);
        assert!(full.iter().any(|a| a == "--dangerously-skip-permissions"));
        // Plan mode không đi kèm bypass, kể cả khi bật toàn quyền
        let plan = claude_args("claude-haiku-5-5", None, "/tmp", true, true);
        assert!(!plan.iter().any(|a| a == "--dangerously-skip-permissions"));
        assert_eq!(
            arg_after(&plan, "--permission-mode").as_deref(),
            Some("plan")
        );
    }

    #[test]
    fn claude_prompt_enables_task_checklist() {
        let args = claude_args("claude-haiku-5-5", None, "/tmp", false, false);
        let prompt = arg_after(&args, "--append-system-prompt").unwrap_or_default();
        // CLI không có TodoWrite: checklist đi qua TaskCreate/TaskUpdate (bật bằng CLAUDE_CODE_ENABLE_TODO_TOOLS)
        assert!(prompt.contains("TaskCreate"));
        assert!(prompt.contains("TaskUpdate"));
        assert!(!prompt.contains("TodoWrite"));
    }

    #[test]
    fn bash_timeout_parses_with_default_and_bounds() {
        assert_eq!(parse_bash_timeout_ms(None), DEFAULT_BASH_TIMEOUT_MS);
        assert_eq!(parse_bash_timeout_ms(Some("abc")), DEFAULT_BASH_TIMEOUT_MS);
        assert_eq!(parse_bash_timeout_ms(Some("300000")), 300_000);
        assert_eq!(parse_bash_timeout_ms(Some(" 900000 ")), 900_000);
        // Ngoài khoảng cho phép thì dùng mặc định thay vì giá trị vô lý
        assert_eq!(parse_bash_timeout_ms(Some("5")), DEFAULT_BASH_TIMEOUT_MS);
        assert_eq!(
            parse_bash_timeout_ms(Some("99999999999")),
            DEFAULT_BASH_TIMEOUT_MS
        );
    }
}
