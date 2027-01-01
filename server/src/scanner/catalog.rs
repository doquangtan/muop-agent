use super::*;

/// Danh sách model gửi xuống UI. Id có tiền tố provider để chọn đúng backend:
/// - `agy:<model>` → Antigravity CLI (`agy`)
/// - `claude-cli:<model-id>` → Claude Code CLI (`claude --model <model-id>`, ID đầy đủ có version)
pub fn default_models() -> Vec<String> {
    // Model Claude chỉ hiện khi Claude Code CLI đã đăng nhập: chưa đăng nhập thì chọn sẽ không chạy được
    let mut models = if claude_cli_logged_in() {
        crate::claude::code::claude_model_ids()
    } else {
        Vec::new()
    };
    models.extend(agy_model_ids());
    models.extend(codex_model_ids());
    models.extend(opencode_catalog().into_keys());
    models
}

/// TTL cache danh sách model Codex; sau mốc này lần đọc kế tiếp làm mới nền
const CODEX_MODELS_TTL: Duration = Duration::from_secs(600);
/// Thời gian chờ tối đa cho lần lấy đầu tiên (đồng bộ) và cho một lần làm mới
const CODEX_FETCH_TIMEOUT: Duration = Duration::from_secs(15);
/// Sau khi lấy lỗi, chỉ thử lại sau mốc này
const CODEX_RETRY: Duration = Duration::from_secs(60);

/// Một model Codex: id đầy đủ `codex:<model>-<mức suy luận>`, slug gốc, nhãn hiển thị và giới hạn context
#[derive(Debug, Clone, PartialEq)]
pub(super) struct CodexModel {
    pub(super) id: String,
    pub(super) slug: String,
    pub(super) label: String,
    pub(super) context_window: u64,
}

#[derive(Default)]
struct CodexModelsCache {
    fetched_at: Option<Instant>,
    retry_at: Option<Instant>,
    models: Vec<CodexModel>,
    refreshing: bool,
}

static CODEX_MODELS: OnceLock<Mutex<CodexModelsCache>> = OnceLock::new();

fn codex_cache() -> &'static Mutex<CodexModelsCache> {
    CODEX_MODELS.get_or_init(|| Mutex::new(CodexModelsCache::default()))
}

fn codex_model_context_window(m: &serde_json::Value) -> u64 {
    for key in [
        "contextWindow",
        "context_window",
        "maxContextTokens",
        "max_context_tokens",
        "modelContextWindow",
    ] {
        if let Some(n) = m.get(key).and_then(serde_json::Value::as_u64) {
            if n > 0 {
                return n;
            }
        }
    }
    0
}

fn codex_context_limits(models: &[CodexModel]) -> Vec<(String, u64)> {
    let mut seen: std::collections::HashSet<String> = std::collections::HashSet::new();
    let mut out = Vec::new();
    for m in models {
        if m.context_window == 0 || m.slug.is_empty() {
            continue;
        }
        let key = format!("codex:{}", m.slug);
        if seen.insert(key.clone()) {
            out.push((key, m.context_window));
        }
    }
    out
}

/// Đổi `model/list` thành danh sách id `codex:<model>-<mức>`. Model ẩn bỏ qua; model không có mức suy luận
/// thì id không có hậu tố. Một model có nhiều mức thì mỗi mức là một id (giống Claude).
pub(super) fn parse_codex_models(v: &serde_json::Value) -> Vec<CodexModel> {
    let mut out = Vec::new();
    for m in v["data"].as_array().into_iter().flatten() {
        if m["hidden"].as_bool().unwrap_or(false) {
            continue;
        }
        let slug = m["model"]
            .as_str()
            .or_else(|| m["id"].as_str())
            .unwrap_or_default()
            .trim();
        if slug.is_empty() {
            continue;
        }
        let label = codex_display_name(slug, m["displayName"].as_str().unwrap_or_default());
        let context_window = codex_model_context_window(m);
        let efforts: Vec<&str> = m["supportedReasoningEfforts"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|e| e["reasoningEffort"].as_str())
            .collect();
        if efforts.is_empty() {
            out.push(CodexModel {
                id: format!("codex:{slug}"),
                slug: slug.to_string(),
                label,
                context_window,
            });
        } else {
            for effort in efforts {
                out.push(CodexModel {
                    id: format!("codex:{slug}-{effort}"),
                    slug: slug.to_string(),
                    label: label.clone(),
                    context_window,
                });
            }
        }
    }
    out
}

pub(crate) fn codex_display_name(slug: &str, display_name: &str) -> String {
    if slug.is_empty() {
        return "Codex".into();
    }
    let advertised = display_name.trim();
    if !slug.starts_with("gpt-") && !advertised.is_empty() && advertised != slug {
        return advertised.to_string();
    }
    slug.split(['-', '_'])
        .filter(|part| !part.is_empty())
        .map(|part| match part {
            "gpt" => "GPT".to_string(),
            "oss" => "OSS".to_string(),
            _ => {
                let mut chars = part.chars();
                chars
                    .next()
                    .into_iter()
                    .flat_map(char::to_uppercase)
                    .chain(chars)
                    .collect()
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

/// Lấy model từ app-server. Chưa đăng nhập thì danh sách rỗng (không có model Codex để chọn).
async fn fetch_codex_models() -> Result<Vec<CodexModel>, String> {
    fetch_codex_models_for(None).await
}

/// Lấy model từ app-server của đúng tài khoản (`None` = Main, `Some(id)` = sandbox).
/// Spike S2 §6.1: `model/list` vẫn trả model khi chưa đăng nhập, nên luôn kiểm tra `account/read` trước.
async fn fetch_codex_models_for(account: Option<&str>) -> Result<Vec<CodexModel>, String> {
    let account_info = crate::codex_auth::read_account_for(account).await?;
    if !account_info.logged_in {
        return Ok(Vec::new());
    }
    let v = crate::codex::client_for(account).model_list().await?;
    let models = parse_codex_models(&v);
    #[cfg(not(test))]
    for (model_id, limit) in codex_context_limits(&models) {
        crate::infra::store::upsert_context_limit(&model_id, limit, "codex_model_list");
    }
    Ok(models)
}

/// Lấy model ngay (chặn luồng gọi, có giới hạn thời gian) và ghi cache. Lỗi thì giữ danh sách cũ.
fn refresh_codex_models_now() {
    {
        let Ok(mut cache) = codex_cache().lock() else {
            return;
        };
        if cache.refreshing {
            return;
        }
        cache.refreshing = true;
    }
    let fetched = crate::codex_auth::run_sync(async {
        tokio::time::timeout(CODEX_FETCH_TIMEOUT, fetch_codex_models())
            .await
            .unwrap_or_else(|_| Err("hết thời gian chờ model Codex".to_string()))
    })
    .and_then(|r| r);
    if let Ok(mut cache) = codex_cache().lock() {
        match fetched {
            Ok(models) => {
                cache.models = models;
                cache.fetched_at = Some(Instant::now());
                cache.retry_at = None;
            }
            Err(e) => {
                eprintln!("[CODEX] không lấy được danh sách model: {e}");
                cache.retry_at = Some(Instant::now() + CODEX_RETRY);
            }
        }
        cache.refreshing = false;
    }
}

/// Danh sách model Codex đã cache. Lần đầu lấy ngay (tối đa 15 giây) để `meta` gửi xuống đủ model;
/// sau đó trả cache và làm mới nền khi cũ hơn 10 phút.
pub(super) fn codex_models() -> Vec<CodexModel> {
    let (first, stale) = match codex_cache().lock() {
        Ok(cache) => {
            let now = Instant::now();
            let retry_ok = cache.retry_at.is_none_or(|t| now >= t);
            let first = cache.fetched_at.is_none() && retry_ok && !cache.refreshing;
            let stale = cache
                .fetched_at
                .is_some_and(|t| now.duration_since(t) >= CODEX_MODELS_TTL)
                && retry_ok
                && !cache.refreshing;
            (first, stale)
        }
        Err(_) => return Vec::new(),
    };
    if first {
        refresh_codex_models_now();
    } else if stale {
        let _ = crate::infra::jobs::submit("codex-models", refresh_codex_models_now);
    }
    codex_cache()
        .lock()
        .map(|cache| cache.models.clone())
        .unwrap_or_default()
}

/// Id model Codex hiện có (`codex:<model>-<mức>`); rỗng khi chưa đăng nhập
pub fn codex_model_ids() -> Vec<String> {
    codex_models().into_iter().map(|m| m.id).collect()
}

/// Lấy lại danh sách model Codex ở nền (sau khi đăng nhập xong)
pub fn reload_codex_models() {
    let _ = crate::infra::jobs::submit("codex-models", refresh_codex_models_now);
}

/// Xóa danh sách model Codex đã lưu (khi đăng xuất)
pub fn clear_codex_models() {
    if let Ok(mut cache) = codex_cache().lock() {
        cache.models.clear();
        cache.fetched_at = None;
        cache.retry_at = None;
    }
}

/// Trạng thái đăng nhập Claude Code CLI, cache ngắn để không gọi `claude auth status` ở mỗi snapshot
static CLAUDE_LOGIN_CACHE: std::sync::Mutex<Option<(std::time::Instant, bool)>> =
    std::sync::Mutex::new(None);
const CLAUDE_LOGIN_TTL: Duration = Duration::from_secs(30);

fn claude_cli_logged_in() -> bool {
    if let Ok(guard) = CLAUDE_LOGIN_CACHE.lock() {
        if let Some((at, logged_in)) = guard.as_ref() {
            if at.elapsed() < CLAUDE_LOGIN_TTL {
                return *logged_in;
            }
        }
    }
    // Không đọc được CLI (chưa cài, lỗi) thì coi như chưa đăng nhập
    let logged_in = crate::claude_auth::status()
        .map(|view| view.logged_in)
        .unwrap_or(false);
    if let Ok(mut guard) = CLAUDE_LOGIN_CACHE.lock() {
        *guard = Some((std::time::Instant::now(), logged_in));
    }
    logged_in
}

pub(super) const AGY_MODELS_TTL: Duration = Duration::from_secs(600);

/// Một model Antigravity lấy từ ACP (`agy acp`): id đầy đủ (`agy:<id>`) và nhãn hiển thị
#[derive(Debug, Clone)]
pub(super) struct AgyModel {
    pub(super) id: String,
    pub(super) label: String,
}

pub(super) struct AgyModelsCache {
    pub(super) fetched_at: Option<Instant>,
    /// Sau khi lấy model lỗi, chỉ thử lại sau mốc này
    pub(super) retry_at: Option<Instant>,
    pub(super) models: Vec<AgyModel>,
    pub(super) refreshing: bool,
}

pub(super) static AGY_MODELS: OnceLock<Mutex<AgyModelsCache>> = OnceLock::new();

pub(super) fn agy_models_cache() -> &'static Mutex<AgyModelsCache> {
    AGY_MODELS.get_or_init(|| {
        Mutex::new(AgyModelsCache {
            fetched_at: None,
            retry_at: None,
            models: Vec::new(),
            refreshing: false,
        })
    })
}

/// Danh sách model của tài khoản hiện tại, hỏi qua ACP (`session/new`, xem `agy_auth::acp::list_models`).
/// Chưa đăng nhập hoặc lỗi thì trả `None`.
pub(super) fn run_agy_models() -> Option<Vec<AgyModel>> {
    let models: Vec<AgyModel> = crate::agy_auth::acp::list_models()
        .ok()?
        .into_iter()
        .map(|(id, label)| AgyModel {
            id: format!("agy:{id}"),
            label,
        })
        .collect();
    (!models.is_empty()).then_some(models)
}

/// Cập nhật cache danh sách model (lấy từ ACP). Danh sách rỗng thì giữ danh sách cũ. Trả về true nếu đã cập nhật.
pub(super) fn set_agy_models(models: Vec<AgyModel>) -> bool {
    if models.is_empty() {
        return false;
    }
    match agy_models_cache().lock() {
        Ok(mut cache) => {
            cache.models = models;
            cache.fetched_at = Some(Instant::now());
            cache.retry_at = None;
            true
        }
        Err(_) => false,
    }
}

/// Lấy lại danh sách model ngay, bỏ qua TTL. Dùng sau khi đổi tài khoản agy: tài khoản khác có thể có model khác.
/// Lỗi thì giữ danh sách cũ.
pub fn reload_agy_models() {
    if let Some(models) = run_agy_models() {
        set_agy_models(models);
    }
}

/// Chờ lần lấy đầu tiên, hoặc tự lấy ngay nếu chưa có ai lấy. Nếu không có cái này, `meta` gửi ngay sau khi
/// server khởi động sẽ thiếu model agy (cache còn rỗng, lần lấy chỉ chạy nền): app nhận danh sách thiếu và
/// không hỏi lại. Giới hạn 15 giây chờ; lỗi thì đợi `retry_at` (1 phút) như đường nền.
fn wait_or_fetch_first() {
    let started = Instant::now();
    loop {
        let claimed = match agy_models_cache().lock() {
            Ok(mut cache) => {
                if cache.fetched_at.is_some() || cache.retry_at.is_some_and(|t| Instant::now() < t)
                {
                    return;
                }
                if cache.refreshing {
                    false
                } else {
                    cache.refreshing = true;
                    true
                }
            }
            Err(_) => return,
        };
        if claimed {
            let fetched = run_agy_models();
            if let Ok(mut cache) = agy_models_cache().lock() {
                match fetched {
                    Some(models) => {
                        cache.models = models;
                        cache.fetched_at = Some(Instant::now());
                        cache.retry_at = None;
                    }
                    None => cache.retry_at = Some(Instant::now() + Duration::from_secs(60)),
                }
                cache.refreshing = false;
            }
            return;
        }
        if started.elapsed() >= Duration::from_secs(15) {
            return;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

/// Danh sách model Antigravity lấy từ `agy models`. Trả về ngay bản đã cache (rỗng nếu chưa lấy được),
/// và làm mới nền khi cache quá 10 phút, để không chặn snapshot khi CLI chậm.
pub(super) fn agy_models() -> Vec<AgyModel> {
    wait_or_fetch_first();
    let Ok(mut cache) = agy_models_cache().lock() else {
        return Vec::new();
    };
    let now = Instant::now();
    let stale = cache
        .fetched_at
        .map(|t| now.duration_since(t) >= AGY_MODELS_TTL)
        .unwrap_or(true);
    let retry_ok = cache.retry_at.map(|t| now >= t).unwrap_or(true);
    if stale && retry_ok && !cache.refreshing {
        cache.refreshing = true;
        crate::infra::jobs::submit("agy-models", || {
            let fetched = run_agy_models();
            if let Ok(mut cache) = agy_models_cache().lock() {
                match fetched {
                    Some(models) => {
                        cache.models = models;
                        cache.fetched_at = Some(Instant::now());
                        cache.retry_at = None;
                    }
                    // Lỗi: giữ danh sách cũ và chỉ thử lại sau 1 phút
                    None => cache.retry_at = Some(Instant::now() + Duration::from_secs(60)),
                }
                cache.refreshing = false;
            }
        });
    }
    cache.models.clone()
}

/// Id model Antigravity hiện có (`agy:<id>`), dùng cho lượt chat khi chưa chọn model
pub fn agy_model_ids() -> Vec<String> {
    agy_models().into_iter().map(|m| m.id).collect()
}

/// Context đang dùng của một conversation agy (kèm model đã tạo ra lượt gần nhất)
pub(super) fn agy_context_for(
    conversation_id: &str,
    conversation_updated_at: &str,
) -> crate::chat::context_window::AgyContextUsage {
    let label_to_id: HashMap<String, String> =
        agy_models().into_iter().map(|m| (m.label, m.id)).collect();
    crate::chat::context_window::agy_context_usage(
        conversation_id,
        &label_to_id,
        conversation_updated_at,
    )
    .unwrap_or_default()
}

/// Nhãn hiển thị của mọi model, key là id đầy đủ (ví dụ `agy:gemini-4-argon-medium`)
/// Id model của mọi tài khoản agy sandbox, kèm hậu tố tài khoản (`agy:<model>@<accountId>`): dạng định danh
/// dùng trong điều phối (bảng Priority, điều phối viên) để phân biệt với model cùng tên của tài khoản chính.
pub fn agy_sandbox_qualified_model_ids() -> Vec<String> {
    agy_sandbox_models()
        .into_iter()
        .flat_map(|set| {
            let account = set.account_id;
            set.models
                .into_iter()
                .map(move |m| crate::chat::provider::qualify_account(&m.id, Some(&account)))
        })
        .collect()
}

pub fn model_labels() -> HashMap<String, String> {
    let mut labels: HashMap<String, String> =
        agy_models().into_iter().map(|m| (m.id, m.label)).collect();
    for sb in agy_sandbox_models() {
        labels.extend(sb.models.into_iter().map(|m| (m.id, m.label)));
    }
    for sb in claude_sandbox_models() {
        labels.extend(sb.models.into_iter().map(|m| (m.id, m.label)));
    }
    for sb in codex_sandbox_models() {
        labels.extend(sb.models.into_iter().map(|m| (m.id, m.label)));
    }
    // Nhãn model Claude suy ra từ id (không bảng cố định); khóa là id đầy đủ có mức suy luận
    for id in crate::claude::code::claude_model_ids() {
        let model = id.strip_prefix("claude-cli:").unwrap_or(&id);
        let (base, _) = crate::claude::code::split_effort(model);
        labels.insert(id.clone(), crate::claude::code::claude_display_name(&base));
    }
    // Model Codex: nhãn lấy từ `displayName` của `model/list`
    for m in codex_models() {
        labels.insert(m.id, m.label);
    }
    labels.extend(opencode_catalog());
    labels
}

pub fn default_agents() -> Vec<String> {
    vec!["Coordinator".to_string()]
}

#[cfg(test)]
mod refresh_tests {
    use super::*;

    #[test]
    fn set_models_replaces_cache_and_ignores_empty_list() {
        assert!(!set_agy_models(Vec::new()));
        assert!(set_agy_models(vec![AgyModel {
            id: "agy:gemini-test-x".to_string(),
            label: "Gemini Test X".to_string(),
        }]));
        let ids: Vec<String> = agy_models().into_iter().map(|m| m.id).collect();
        assert_eq!(ids, vec!["agy:gemini-test-x".to_string()]);
    }
}

#[cfg(test)]
mod codex_models_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn one_id_per_reasoning_effort_and_hidden_models_skipped() {
        let v = json!({"data": [
            {"id": "gpt-6-sol", "model": "gpt-6-sol", "displayName": "GPT-6 Sol", "hidden": false,
             "supportedReasoningEfforts": [
                {"reasoningEffort": "low", "description": ""},
                {"reasoningEffort": "high", "description": ""}
             ]},
            {"id": "old", "model": "old-model", "displayName": "Old", "hidden": true,
             "supportedReasoningEfforts": []},
            {"id": "plain", "model": "plain-model", "displayName": "", "hidden": false,
             "supportedReasoningEfforts": []}
        ]});
        let models = parse_codex_models(&v);
        let ids: Vec<&str> = models.iter().map(|m| m.id.as_str()).collect();
        assert_eq!(
            ids,
            vec![
                "codex:gpt-6-sol-low",
                "codex:gpt-6-sol-high",
                "codex:plain-model"
            ]
        );
        assert_eq!(models[0].label, "GPT 6 Sol");
        assert_eq!(models[2].label, "Plain Model");
        assert_eq!(
            codex_display_name("gpt-6.2-sol", "gpt-6.2-sol"),
            "GPT 6.2 Sol"
        );
    }

    #[test]
    fn malformed_response_gives_no_models() {
        assert!(parse_codex_models(&json!({})).is_empty());
        assert!(parse_codex_models(&json!({"data": "không phải mảng"})).is_empty());
    }

    #[test]
    fn extracts_context_window_variants_and_deduplicates_limits() {
        let v = json!({"data": [
            {"id": "m1", "model": "gpt-6.2-sol", "contextWindow": 475000,
             "supportedReasoningEfforts": [
                {"reasoningEffort": "low"},
                {"reasoningEffort": "high"}
             ]},
            {"id": "m2", "model": "m-snake", "context_window": 256000},
            {"id": "m3", "model": "m-max-camel", "maxContextTokens": 300000},
            {"id": "m4", "model": "m-max-snake", "max_context_tokens": 128000},
            {"id": "m5", "model": "m-model-win", "modelContextWindow": 512000},
            {"id": "m6", "model": "m-zero", "contextWindow": 0},
            {"id": "m7", "model": "m-none"}
        ]});
        let models = parse_codex_models(&v);
        let limits = codex_context_limits(&models);
        assert_eq!(
            limits,
            vec![
                ("codex:gpt-6.2-sol".to_string(), 475000),
                ("codex:m-snake".to_string(), 256000),
                ("codex:m-max-camel".to_string(), 300000),
                ("codex:m-max-snake".to_string(), 128000),
                ("codex:m-model-win".to_string(), 512000),
            ]
        );
    }
}

// ---------------------------------------------------------------------------------------------
// Model của từng tài khoản agy sandbox (hỏi qua hub của đúng tài khoản đó, cache theo id tài khoản)
// ---------------------------------------------------------------------------------------------

/// Thời gian chờ trước khi thử lại một tài khoản sandbox vừa lấy model lỗi
const SANDBOX_MODELS_RETRY: Duration = Duration::from_secs(60);

static SANDBOX_AGY_MODELS: OnceLock<Mutex<HashMap<String, AgyModelsCache>>> = OnceLock::new();

fn sandbox_models_cache() -> &'static Mutex<HashMap<String, AgyModelsCache>> {
    SANDBOX_AGY_MODELS.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Model của một tài khoản sandbox đã đăng nhập và đang bật
#[derive(Debug, Clone)]
pub struct SandboxAgyModels {
    pub account_id: String,
    pub label: String,
    pub models: Vec<AgyModel>,
}

/// Danh sách model của tài khoản sandbox `id` qua hub của tài khoản đó. Lỗi (chưa đăng nhập, hub không chạy)
/// trả `None`; [`reload_sandbox_agy_models`] sẽ xóa model cũ để không hiện model của tài khoản đã đăng xuất.
pub fn fetch_sandbox_agy_models(id: &str) -> Result<Vec<AgyModel>, String> {
    let key = crate::agy_auth::sandbox_key(id)?;
    let models: Vec<AgyModel> = crate::agy_auth::acp::list_models_via_acp_for(&key)?
        .into_iter()
        .map(|(model_id, label)| AgyModel {
            id: format!("agy:{model_id}"),
            label,
        })
        .collect();
    if models.is_empty() {
        return Err("hub trả danh sách model rỗng".into());
    }
    Ok(models)
}

/// Lấy lại model của một tài khoản sandbox và ghi vào cache (chặn luồng; gọi trong job nền).
pub fn reload_sandbox_agy_models(id: &str) {
    let now = Instant::now();
    match fetch_sandbox_agy_models(id) {
        Ok(models) => {
            save_persisted_sandbox_models(id, &models);
            if let Ok(mut map) = sandbox_models_cache().lock() {
                let entry = sandbox_entry(&mut map, id);
                entry.refreshing = false;
                entry.fetched_at = Some(now);
                entry.retry_at = None;
                entry.models = models;
            }
        }
        Err(e) => {
            // Lỗi tạm thời (hub, ACP) thì giữ model đã biết; đăng xuất/xóa tài khoản mới bỏ hẳn (xem forget).
            eprintln!("[AGY_MODELS] lấy model của tài khoản sandbox {id} lỗi: {e}");
            if let Ok(mut map) = sandbox_models_cache().lock() {
                let entry = sandbox_entry(&mut map, id);
                entry.refreshing = false;
                entry.fetched_at = Some(now);
                entry.retry_at = Some(now + SANDBOX_MODELS_RETRY);
            }
        }
    }
}

/// Entry cache của một tài khoản; lần đầu nạp model đã lưu (DB) để snapshot đầu tiên đã có model sau restart.
fn sandbox_entry<'a>(
    map: &'a mut HashMap<String, AgyModelsCache>,
    id: &str,
) -> &'a mut AgyModelsCache {
    map.entry(id.to_string()).or_insert_with(|| AgyModelsCache {
        fetched_at: None,
        retry_at: None,
        models: load_persisted_sandbox_models(id),
        refreshing: false,
    })
}

fn persisted_sandbox_models_key(id: &str) -> String {
    format!("agy_sandbox_models:{id}")
}

fn load_persisted_sandbox_models(id: &str) -> Vec<AgyModel> {
    crate::infra::store::get_app_setting(&persisted_sandbox_models_key(id))
        .and_then(|raw| serde_json::from_str::<Vec<(String, String)>>(&raw).ok())
        .unwrap_or_default()
        .into_iter()
        .map(|(id, label)| AgyModel { id, label })
        .collect()
}

fn save_persisted_sandbox_models(id: &str, models: &[AgyModel]) {
    let pairs: Vec<(&str, &str)> = models
        .iter()
        .map(|m| (m.id.as_str(), m.label.as_str()))
        .collect();
    let raw = serde_json::to_string(&pairs).unwrap_or_else(|_| "[]".into());
    crate::infra::store::set_app_setting(&persisted_sandbox_models_key(id), &raw);
}

/// Bỏ model của một tài khoản sandbox (khi đăng xuất hoặc xóa tài khoản): cache trong RAM và bản lưu
pub fn forget_sandbox_agy_models(id: &str) {
    if let Ok(mut map) = sandbox_models_cache().lock() {
        map.remove(id);
    }
    save_persisted_sandbox_models(id, &[]);
}

/// Model của mọi tài khoản sandbox đang bật. Chỉ đọc cache (không chặn snapshot); tài khoản chưa có cache
/// hoặc cache đã cũ thì submit job nền để lấy lại rồi đẩy `meta:update`.
pub fn agy_sandbox_models() -> Vec<SandboxAgyModels> {
    let Ok(rows) = crate::infra::store::list_agy_sandbox_accounts() else {
        return Vec::new();
    };
    let mut out = Vec::new();
    let mut to_refresh: Vec<String> = Vec::new();
    {
        let Ok(mut map) = sandbox_models_cache().lock() else {
            return Vec::new();
        };
        let now = Instant::now();
        for row in rows.iter().filter(|r| r.enabled) {
            let entry = sandbox_entry(&mut map, &row.id);
            let stale = entry
                .fetched_at
                .map(|t| now.duration_since(t) >= AGY_MODELS_TTL)
                .unwrap_or(true);
            let retry_ok = entry.retry_at.map(|t| now >= t).unwrap_or(true);
            if stale && retry_ok && !entry.refreshing {
                entry.refreshing = true;
                to_refresh.push(row.id.clone());
            }
            if !entry.models.is_empty() {
                out.push(SandboxAgyModels {
                    account_id: row.id.clone(),
                    label: row.label.clone(),
                    models: entry.models.clone(),
                });
            }
        }
    }
    for id in to_refresh {
        let job_key = format!("agy-sandbox-models-{id}");
        crate::infra::jobs::submit(&job_key, move || {
            reload_sandbox_agy_models(&id);
            crate::agy_auth::push_meta_update();
        });
    }
    out
}

// ---------------------------------------------------------------------------------------------
// Model của từng tài khoản Claude Code và Codex sandbox (cache 10 phút, thử lại 60s khi lỗi)
// ---------------------------------------------------------------------------------------------

const CLI_SANDBOX_MODELS_TTL: Duration = Duration::from_secs(600);
const CLI_SANDBOX_MODELS_RETRY: Duration = Duration::from_secs(60);

/// Một model của tài khoản Claude/Codex sandbox: id đầy đủ (`claude-cli:...` hoặc `codex:...`) và nhãn hiển thị.
#[derive(Debug, Clone, PartialEq)]
pub struct SandboxCliModel {
    pub id: String,
    pub label: String,
}

/// Nhóm model của một tài khoản Claude/Codex sandbox đã đăng nhập.
#[derive(Debug, Clone)]
pub struct SandboxCliModels {
    pub account_id: String,
    pub label: String,
    pub models: Vec<SandboxCliModel>,
}

struct CliModelsCacheEntry {
    fetched_at: Option<Instant>,
    retry_at: Option<Instant>,
    models: Vec<SandboxCliModel>,
    refreshing: bool,
}

static SANDBOX_CLAUDE_MODELS: OnceLock<Mutex<HashMap<String, CliModelsCacheEntry>>> =
    OnceLock::new();
static SANDBOX_CODEX_MODELS: OnceLock<Mutex<HashMap<String, CliModelsCacheEntry>>> =
    OnceLock::new();

fn sandbox_claude_models_cache() -> &'static Mutex<HashMap<String, CliModelsCacheEntry>> {
    SANDBOX_CLAUDE_MODELS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn sandbox_codex_models_cache() -> &'static Mutex<HashMap<String, CliModelsCacheEntry>> {
    SANDBOX_CODEX_MODELS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn persisted_cli_sandbox_models_key(kind: crate::cli_sandbox::CliKind, id: &str) -> String {
    match kind {
        crate::cli_sandbox::CliKind::Claude => format!("claude_sandbox_models:{id}"),
        crate::cli_sandbox::CliKind::Codex => format!("codex_sandbox_models:{id}"),
    }
}

fn load_persisted_cli_sandbox_models(
    kind: crate::cli_sandbox::CliKind,
    id: &str,
) -> Vec<SandboxCliModel> {
    crate::infra::store::get_app_setting(&persisted_cli_sandbox_models_key(kind, id))
        .and_then(|raw| serde_json::from_str::<Vec<(String, String)>>(&raw).ok())
        .unwrap_or_default()
        .into_iter()
        .map(|(id, label)| SandboxCliModel { id, label })
        .collect()
}

fn save_persisted_cli_sandbox_models(
    kind: crate::cli_sandbox::CliKind,
    id: &str,
    models: &[SandboxCliModel],
) {
    let pairs: Vec<(&str, &str)> = models
        .iter()
        .map(|m| (m.id.as_str(), m.label.as_str()))
        .collect();
    let raw = serde_json::to_string(&pairs).unwrap_or_else(|_| "[]".into());
    crate::infra::store::set_app_setting(&persisted_cli_sandbox_models_key(kind, id), &raw);
}

fn cli_sandbox_entry<'a>(
    map: &'a mut HashMap<String, CliModelsCacheEntry>,
    kind: crate::cli_sandbox::CliKind,
    id: &str,
) -> &'a mut CliModelsCacheEntry {
    map.entry(id.to_string())
        .or_insert_with(|| CliModelsCacheEntry {
            fetched_at: None,
            retry_at: None,
            models: load_persisted_cli_sandbox_models(kind, id),
            refreshing: false,
        })
}

fn needs_cli_model_refresh(entry: &CliModelsCacheEntry, now: Instant) -> bool {
    if entry.refreshing {
        return false;
    }
    if let Some(retry_at) = entry.retry_at {
        return now >= retry_at;
    }
    entry
        .fetched_at
        .map(|t| now.duration_since(t) >= CLI_SANDBOX_MODELS_TTL)
        .unwrap_or(true)
}

fn apply_cli_model_fetch_result(
    map: &mut HashMap<String, CliModelsCacheEntry>,
    kind: crate::cli_sandbox::CliKind,
    id: &str,
    result: Result<Vec<SandboxCliModel>, String>,
    now: Instant,
) -> Option<Vec<SandboxCliModel>> {
    let entry = cli_sandbox_entry(map, kind, id);
    entry.refreshing = false;
    match result {
        // `Ok(vec![])` nghĩa là tài khoản đã xác nhận CHƯA đăng nhập -> xóa model cũ
        Ok(models) => {
            entry.fetched_at = Some(now);
            entry.retry_at = if models.is_empty() {
                Some(now + CLI_SANDBOX_MODELS_RETRY)
            } else {
                None
            };
            entry.models = models.clone();
            Some(models)
        }
        // Lỗi tạm thời (CLI/RPC timeout) -> giữ model cũ và thử lại sau 60s
        Err(_) => {
            entry.retry_at = Some(now + CLI_SANDBOX_MODELS_RETRY);
            None
        }
    }
}

/// Lấy danh sách model của tài khoản Claude sandbox `id` qua `control::query_for` (`initialize`).
/// Chưa đăng nhập trả `Ok(Vec::new())` để không hiện model.
pub fn fetch_sandbox_claude_models(id: &str) -> Result<Vec<SandboxCliModel>, String> {
    crate::cli_sandbox::validate_id(id)?;
    if !crate::claude::code::claude_account_for(Some(id)).0 {
        return Ok(Vec::new());
    }
    let ids = crate::claude::code::fetch_claude_models_for(Some(id))?;
    let levels = crate::claude::code::effort_levels_for(Some(id));
    let models: Vec<SandboxCliModel> = ids
        .into_iter()
        .map(|full_id| {
            let model = full_id.strip_prefix("claude-cli:").unwrap_or(&full_id);
            let (base, _) = crate::claude::code::split_effort_with(model, &levels);
            SandboxCliModel {
                id: full_id,
                label: crate::claude::code::claude_display_name(&base),
            }
        })
        .collect();
    Ok(models)
}

/// Lấy danh sách model của tài khoản Codex sandbox `id` qua `model/list` của client tài khoản đó.
/// Chưa đăng nhập trả `Ok(Vec::new())` để không hiện model.
pub fn fetch_sandbox_codex_models(id: &str) -> Result<Vec<SandboxCliModel>, String> {
    crate::cli_sandbox::validate_id(id)?;
    let fetched = crate::codex_auth::run_sync(async {
        tokio::time::timeout(CODEX_FETCH_TIMEOUT, fetch_codex_models_for(Some(id)))
            .await
            .unwrap_or_else(|_| Err("hết thời gian chờ model Codex".to_string()))
    })
    .and_then(|r| r)?;
    Ok(fetched
        .into_iter()
        .map(|m| SandboxCliModel {
            id: m.id,
            label: m.label,
        })
        .collect())
}

/// Lấy lại model của tài khoản Claude sandbox và ghi cache/DB (chặn luồng; gọi trong job nền).
pub fn reload_sandbox_claude_models(id: &str) {
    let result = fetch_sandbox_claude_models(id);
    if let Err(ref e) = result {
        eprintln!("[CLAUDE_MODELS] lấy model của tài khoản sandbox {id} lỗi: {e}");
    }
    let to_save = sandbox_claude_models_cache()
        .lock()
        .ok()
        .and_then(|mut map| {
            apply_cli_model_fetch_result(
                &mut map,
                crate::cli_sandbox::CliKind::Claude,
                id,
                result,
                Instant::now(),
            )
        });
    if let Some(models) = to_save {
        save_persisted_cli_sandbox_models(crate::cli_sandbox::CliKind::Claude, id, &models);
    }
}

/// Lấy lại model của tài khoản Codex sandbox và ghi cache/DB (chặn luồng; gọi trong job nền).
pub fn reload_sandbox_codex_models(id: &str) {
    let result = fetch_sandbox_codex_models(id);
    if let Err(ref e) = result {
        eprintln!("[CODEX_MODELS] lấy model của tài khoản sandbox {id} lỗi: {e}");
    }
    let to_save = sandbox_codex_models_cache()
        .lock()
        .ok()
        .and_then(|mut map| {
            apply_cli_model_fetch_result(
                &mut map,
                crate::cli_sandbox::CliKind::Codex,
                id,
                result,
                Instant::now(),
            )
        });
    if let Some(models) = to_save {
        save_persisted_cli_sandbox_models(crate::cli_sandbox::CliKind::Codex, id, &models);
    }
}

/// Bỏ model của một tài khoản Claude sandbox (khi đăng xuất hoặc xóa tài khoản).
#[allow(dead_code)]
pub fn forget_sandbox_claude_models(id: &str) {
    if let Ok(mut map) = sandbox_claude_models_cache().lock() {
        map.remove(id);
    }
    save_persisted_cli_sandbox_models(crate::cli_sandbox::CliKind::Claude, id, &[]);
}

/// Bỏ model của một tài khoản Codex sandbox (khi đăng xuất hoặc xóa tài khoản).
#[allow(dead_code)]
pub fn forget_sandbox_codex_models(id: &str) {
    if let Ok(mut map) = sandbox_codex_models_cache().lock() {
        map.remove(id);
    }
    save_persisted_cli_sandbox_models(crate::cli_sandbox::CliKind::Codex, id, &[]);
}

fn read_cli_sandbox_models(
    kind: crate::cli_sandbox::CliKind,
    cache: &'static Mutex<HashMap<String, CliModelsCacheEntry>>,
    reload: fn(&str),
) -> Vec<SandboxCliModels> {
    let Ok(rows) = crate::infra::store::list_cli_sandbox_accounts(kind.provider_key()) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    let mut to_refresh: Vec<String> = Vec::new();
    let isolated = crate::infra::isolation::is_isolated();
    {
        let Ok(mut map) = cache.lock() else {
            return Vec::new();
        };
        let now = Instant::now();
        for row in rows {
            let entry = cli_sandbox_entry(&mut map, kind, &row.id);
            if !isolated && needs_cli_model_refresh(entry, now) {
                entry.refreshing = true;
                to_refresh.push(row.id.clone());
            }
            if !entry.models.is_empty() {
                out.push(SandboxCliModels {
                    account_id: row.id,
                    label: row.label,
                    models: entry.models.clone(),
                });
            }
        }
    }
    for id in to_refresh {
        let job_key = format!("{}-sandbox-models-{id}", kind.provider_key());
        crate::infra::jobs::submit(&job_key, move || {
            reload(&id);
            crate::agy_auth::push_meta_update();
        });
    }
    out
}

/// Model của mọi tài khoản Claude sandbox đang đăng nhập. Chỉ đọc cache (không chặn `/api/meta`);
/// tài khoản chưa có cache hoặc đã cũ hơn 10 phút sẽ được làm mới nền rồi đẩy `meta:update`.
pub fn claude_sandbox_models() -> Vec<SandboxCliModels> {
    read_cli_sandbox_models(
        crate::cli_sandbox::CliKind::Claude,
        sandbox_claude_models_cache(),
        reload_sandbox_claude_models,
    )
}

/// Model của mọi tài khoản Codex sandbox đang đăng nhập. Chỉ đọc cache (không chặn `/api/meta`);
/// tài khoản chưa có cache hoặc đã cũ hơn 10 phút sẽ được làm mới nền rồi đẩy `meta:update`.
pub fn codex_sandbox_models() -> Vec<SandboxCliModels> {
    read_cli_sandbox_models(
        crate::cli_sandbox::CliKind::Codex,
        sandbox_codex_models_cache(),
        reload_sandbox_codex_models,
    )
}

#[cfg(test)]
mod cli_sandbox_models_tests {
    use super::*;
    use crate::cli_sandbox::CliKind;

    #[test]
    fn persisted_keys_separate_claude_and_codex_accounts() {
        assert_eq!(
            persisted_cli_sandbox_models_key(CliKind::Claude, "sb-000000000001"),
            "claude_sandbox_models:sb-000000000001"
        );
        assert_eq!(
            persisted_cli_sandbox_models_key(CliKind::Codex, "sb-000000000001"),
            "codex_sandbox_models:sb-000000000001"
        );
    }

    #[test]
    fn cache_ttl_retry_and_logout_clear_behave_properly() {
        let mut map: HashMap<String, CliModelsCacheEntry> = HashMap::new();
        let t0 = Instant::now();
        let sample = vec![SandboxCliModel {
            id: "claude-cli:claude-sonnet-5-5-high".into(),
            label: "Claude Sonnet 5.5".into(),
        }];

        // Thành công -> lưu model, không retry, trong 10 phút không refresh lại
        let saved =
            apply_cli_model_fetch_result(&mut map, CliKind::Claude, "sb-1", Ok(sample.clone()), t0);
        assert_eq!(saved, Some(sample.clone()));
        assert!(!needs_cli_model_refresh(
            &map["sb-1"],
            t0 + Duration::from_secs(599)
        ));
        assert!(needs_cli_model_refresh(
            &map["sb-1"],
            t0 + CLI_SANDBOX_MODELS_TTL
        ));

        // Lỗi tạm thời -> giữ model cũ, chờ 60s mới thử lại
        let saved_err = apply_cli_model_fetch_result(
            &mut map,
            CliKind::Claude,
            "sb-1",
            Err("timeout".into()),
            t0 + CLI_SANDBOX_MODELS_TTL,
        );
        assert!(saved_err.is_none());
        assert_eq!(map["sb-1"].models, sample);
        assert!(!needs_cli_model_refresh(
            &map["sb-1"],
            t0 + CLI_SANDBOX_MODELS_TTL + Duration::from_secs(59)
        ));
        assert!(needs_cli_model_refresh(
            &map["sb-1"],
            t0 + CLI_SANDBOX_MODELS_TTL + CLI_SANDBOX_MODELS_RETRY
        ));

        // Chưa đăng nhập (Ok(vec![])) -> xóa model để không hiện model tài khoản đã đăng xuất
        let cleared = apply_cli_model_fetch_result(
            &mut map,
            CliKind::Claude,
            "sb-1",
            Ok(Vec::new()),
            t0 + Duration::from_secs(700),
        );
        assert_eq!(cleared, Some(Vec::new()));
        assert!(map["sb-1"].models.is_empty());
    }
}

// Lưu riêng nhãn và giới hạn, không giữ settings (có thể chứa API key).
type OpenCodeCatalog = std::collections::BTreeMap<String, String>;
static OPENCODE_MODELS: Mutex<Option<(Instant, OpenCodeCatalog)>> = Mutex::new(None);
static OPENCODE_REFRESH: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

fn opencode_catalog() -> OpenCodeCatalog {
    OPENCODE_MODELS
        .lock()
        .ok()
        .and_then(|v| v.as_ref().map(|(_, m)| m.clone()))
        .unwrap_or_default()
}

fn parse_opencode_models(rows: &[Value]) -> (OpenCodeCatalog, Vec<(String, u64)>) {
    let mut names = OpenCodeCatalog::new();
    let mut limits = Vec::new();
    for row in rows {
        let (Some(pid), Some(mid)) = (
            row["providerID"].as_str(),
            row["id"].as_str().or_else(|| row["modelID"].as_str()),
        ) else {
            continue;
        };
        if row["enabled"] == false
            || row["hidden"] == true
            || row["type"].as_str().is_some_and(|t| t != "chat")
        {
            continue;
        }
        let base = format!("opencode:{pid}/{mid}");
        let name = row["name"].as_str().unwrap_or(mid);
        let variants = row["variants"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|v| v["id"].as_str().or_else(|| v.as_str()));
        for suffix in std::iter::once(String::new()).chain(variants.map(|v| format!("#{v}"))) {
            let id = format!("{base}{suffix}");
            if crate::chat::opencode_model(&id).is_err() {
                continue;
            }
            names.insert(id.clone(), format!("{name}{suffix}"));
            if let Some(n) = row["limit"]["context"].as_u64().filter(|n| *n > 0) {
                limits.push((id, n));
            }
        }
    }
    (names, limits)
}

pub async fn refresh_opencode_catalog() {
    let _guard = OPENCODE_REFRESH.lock().await;
    if OPENCODE_MODELS.lock().is_ok_and(|c| {
        c.as_ref().is_some_and(|(at, m)| {
            at.elapsed()
                < if m.is_empty() {
                    CODEX_RETRY
                } else {
                    CODEX_MODELS_TTL
                }
        })
    }) {
        return;
    }
    let mut names = OpenCodeCatalog::new();
    let mut limits = Vec::new();
    if let Ok(client) = crate::opencode::process::shared().await {
        for ms in [0, 250, 500, 750, 1000, 1000, 1000, 1000] {
            tokio::time::sleep(Duration::from_millis(ms)).await;
            let Ok(rows) = client.list_models().await else {
                continue;
            };
            let (next, windows) = parse_opencode_models(&rows);
            limits = windows;
            if !names.is_empty() && next == names {
                break;
            }
            names = next;
        }
    }
    let _ = tokio::task::spawn_blocking(move || {
        for (id, n) in limits {
            crate::infra::store::upsert_context_limit(&id, n, "opencode_model_list");
        }
    })
    .await;
    if let Ok(mut c) = OPENCODE_MODELS.lock() {
        *c = Some((Instant::now(), names));
    }
}

#[test]
fn opencode_variants_have_limits() {
    let (names, limits) = parse_opencode_models(&[
        serde_json::json!({"providerID":"p","id":"alias-id","modelID":"upstream/a/b","name":"Alias","variants":[{"id":"low"}],"limit":{"context":123}}),
        serde_json::json!({"providerID":"p","id":"disabled","enabled":false,"limit":{"context":99}}),
        serde_json::json!({"providerID":"p","id":"hidden","hidden":true,"limit":{"context":99}}),
        serde_json::json!({"providerID":"p","id":"embed","type":"embedding","limit":{"context":99}}),
    ]);
    assert_eq!(names.len(), 2);
    assert!(names.contains_key("opencode:p/alias-id"));
    assert!(names.contains_key("opencode:p/alias-id#low"));
    assert_eq!(limits[1], ("opencode:p/alias-id#low".into(), 123));
}
