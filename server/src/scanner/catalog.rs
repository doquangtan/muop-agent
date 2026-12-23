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
    models
}

/// TTL cache danh sách model Codex; sau mốc này lần đọc kế tiếp làm mới nền
const CODEX_MODELS_TTL: Duration = Duration::from_secs(600);
/// Thời gian chờ tối đa cho lần lấy đầu tiên (đồng bộ) và cho một lần làm mới
const CODEX_FETCH_TIMEOUT: Duration = Duration::from_secs(15);
/// Sau khi lấy lỗi, chỉ thử lại sau mốc này
const CODEX_RETRY: Duration = Duration::from_secs(60);

/// Một model Codex: id đầy đủ `codex:<model>-<mức suy luận>` và nhãn hiển thị
#[derive(Debug, Clone, PartialEq)]
pub(super) struct CodexModel {
    pub(super) id: String,
    pub(super) label: String,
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
        let efforts: Vec<&str> = m["supportedReasoningEfforts"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(|e| e["reasoningEffort"].as_str())
            .collect();
        if efforts.is_empty() {
            out.push(CodexModel {
                id: format!("codex:{slug}"),
                label,
            });
        } else {
            for effort in efforts {
                out.push(CodexModel {
                    id: format!("codex:{slug}-{effort}"),
                    label: label.clone(),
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
    let account = crate::codex_auth::read_account().await?;
    if !account.logged_in {
        return Ok(Vec::new());
    }
    let v = crate::codex::shared().model_list().await?;
    Ok(parse_codex_models(&v))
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
pub fn model_labels() -> HashMap<String, String> {
    let mut labels: HashMap<String, String> =
        agy_models().into_iter().map(|m| (m.id, m.label)).collect();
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
}
